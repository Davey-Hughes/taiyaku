import CoreModels
import Foundation
import GRDB
import OPDSClient
import Storage
import Testing
@testable import AppUI

/// An OPDS source that is there already and is switched between a copy and live browsing, and the start of the app with
/// a live one.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LiveSwitchTests {
    enum Page: CaseIterable {
        case library, source, all
    }

    /// Another window can switch a source while its sheet is open.
    @Test("A save of the name alone leaves the source as it was switched meanwhile", arguments: [false, true], [false, true])
    func nameAlone(isLiveAtFirst: Bool, isSwitchedMeanwhile: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        try await library.refresh()
        try library.read("a-1", page: 4)
        if isLiveAtFirst { try await library.edit(browsesLive: true) }
        let isLiveNow = isLiveAtFirst != isSwitchedMeanwhile
        if isSwitchedMeanwhile {
            if isLiveNow { try await library.edit(browsesLive: true) } else { try await library.switchBack() }
        }
        let stored = try #require(environment.source(id: library.source.id))
        let choice = LiveBrowsingChoice(kind: .opds, existing: stored, isOn: isLiveAtFirst, isOnAtFirst: isLiveAtFirst)

        #expect(!choice.turnsLive)
        let edited = try await environment.saveSource(
            existingID: stored.id, kind: .opds, name: "Another", baseURL: stored.baseURL, sourceCredentials: nil,
            replaceCredentials: false, browsesLive: choice.valueToSave
        )

        #expect(edited.name == "Another")
        #expect(edited.browsesLive == isLiveNow)
        #expect(environment.unfinishedFirstReads.isEmpty)
        #expect(library.seriesTitles == ["a"])
    }

    // MARK: - To live

    @Test("Live, a source keeps the series in use and asks its server for nothing")
    func toLive() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        try await library.refresh()
        try library.read("a-1", page: 4)
        let requests = library.server.requests.count
        #expect(library.environment.seriesLeaving(whenLive: library.source) == 2)
        #expect(library.environment.savedSeriesCount(ofSourceID: library.source.id) == 3)

        let source = try await library.edit(browsesLive: true)

        #expect(source.browsesLive)
        #expect(library.environment.source(id: source.id) == source)
        #expect(library.environment.savedSeriesCount(ofSourceID: source.id) == 1)
        #expect(library.seriesTitles == ["a"])
        #expect(try library.page(of: "a-1") == 4)
        #expect(library.environment.continueReading.map(\.id) == [library.volumeID("a-1")])
        #expect(library.server.requests.count == requests)
        #expect(!library.environment.isRefreshing)
        #expect(!library.environment.isRefreshing(source))
    }

    @Test("No series would leave a source that is live already")
    func leavingALiveSource() async throws {
        let library = try await OPDSLibrary()
        let source = try await library.edit(browsesLive: true)
        try library.addUnusedSeries("b")
        #expect(library.environment.seriesLeaving(whenLive: source) == 0)
    }

    @Test("A read that is under way at the switch stores nothing", arguments: [false, true])
    func readUnderWay(isFirst: Bool) async throws {
        let library = try await OPDSLibrary()
        if !isFirst {
            library.serveSeries(["a"])
            try await library.refresh()
            try library.read("a-1", page: 4)
        }
        library.serveSeries(["a", "b"])
        let gate = library.server.hold("/series/b")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()

        try await library.edit(browsesLive: true)
        gate.open()
        _ = try await refresh.end()

        #expect(library.seriesTitles == (isFirst ? [] : ["a"]))
        #expect(library.environment.opdsRefreshRecords.isEmpty)
        #expect(library.environment.unfinishedFirstReads.isEmpty)
        #expect(!library.environment.isRefreshing(library.source))
    }

    @Test("What is known of refreshes goes at the switch")
    func knowledgeOfRefreshes() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.server["/opds"] = .status(500)
        await #expect(throws: (any Error).self) { try await library.refresh() }
        try library.addUnusedSeries("a")
        try library.addLibrary("manga", with: ["a"])
        try library.addLibrary("comics", with: ["a"])
        try #require(environment.opdsRefreshRecords[library.source.id] != nil)
        try #require(environment.refreshNotices(for: .all).count == 1)
        try #require(environment.unfinishedFirstReads == [library.source.id])
        try #require(environment.sidebarLayout.opdsSections.first?.libraries.count == 2)

        try await library.edit(browsesLive: true)

        #expect(environment.opdsRefreshRecords.isEmpty)
        #expect(environment.refreshNotices(for: .all).isEmpty)
        #expect(environment.unfinishedFirstReads.isEmpty)
        #expect(environment.sidebarLayout.opdsSections.isEmpty)
        #expect(environment.opdsLibraries(for: library.source.id).isEmpty)
    }

    @Test("A switch that cannot be stored leaves the copy, with what any edit keeps of its refreshes")
    func switchThatFails() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.server["/opds"] = .status(500)
        await #expect(throws: (any Error).self) { try await library.refresh() }
        try library.addUnusedSeries("a")
        let record = try #require(environment.opdsRefreshRecords[library.source.id]?.afterEdit)
        try await environment.database.dbQueue.write { db in
            try db.execute(sql: "CREATE TRIGGER fail BEFORE DELETE ON series BEGIN SELECT RAISE(ABORT, 'no'); END")
        }

        await #expect(throws: DatabaseError.self) { try await library.edit(browsesLive: true) }

        #expect(environment.source(id: library.source.id)?.browsesLive == false)
        #expect(environment.opdsRefreshRecords == [library.source.id: record])
        #expect(environment.unfinishedFirstReads == [library.source.id])
        environment.reloadFromStore()
        #expect(library.seriesTitles == ["a"])
    }

    @Test("The page of a library becomes that of the source, and only there what was typed is gone", arguments: Page.allCases)
    func chosenPage(page: Page) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        try await library.refresh()
        try library.addLibrary("manga", with: ["a"])
        let source = LibraryScope.source(sourceID: library.source.id)
        environment.selectedLibraryScope = switch page {
        case .library: .opdsLibrary(
            sourceID: library.source.id,
            libraryID: CoreModels.OPDSLibrary.makeID(sourceID: library.source.id, remoteKey: "manga")
        )
        case .source: source
        case .all: .all
        }
        environment.librarySearchText = "moon"

        try await library.edit(browsesLive: true)

        #expect(environment.selectedLibraryScope == (page == .all ? .all : source))
        #expect(environment.librarySearchText == (page == .all ? "moon" : ""))
    }

    @Test("A kept series reads in the direction that its library had, and after a switch back too", arguments: [false, true])
    func directionOfALibrary(moves: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let names = ["a", "both", "own"]
        library.serveSeries(names)
        try await library.refresh()
        for name in names { try library.read("\(name)-1", page: 1) }
        try library.addLibrary("manga", with: names)
        try library.addLibrary("comics", with: ["both"])
        func set(_ direction: ReadingDirection, for target: DirectionTarget) throws {
            try environment.directionCoordinator.set(direction, for: target, source: library.source)
        }
        try set(.ltr, for: .localLibrary("manga"))
        try set(.rtl, for: .localLibrary("comics"))
        let own = try #require(library.series("own"))
        try set(.rtl, for: #require(DirectionTarget(opdsSeriesID: own.id, sourceID: library.source.id)))
        try environment.downloadStore.enqueue(
            sourceID: library.source.id, volumeID: library.volumeID("a-1"), editionKey: "default",
            directionContext: try library.direction(of: "a-1").context
        )
        func choices() throws -> [DirectionChoice] {
            try names.map { try library.direction(of: "\($0)-1").choice }
        }
        let inherited = ReadingDirection.rtl
        #expect(try choices() == [
            DirectionChoice(override: nil, inherited: .ltr), DirectionChoice(override: nil, inherited: inherited),
            DirectionChoice(override: .rtl, inherited: .ltr),
        ])

        let server = moves ? CatalogServer() : library.server
        server.listOPDSSeries(names)
        try await library.edit(address: server.url("/opds"), browsesLive: true)

        // Libraries that disagree gave the series no direction, so it goes on following the default.
        let expected = [
            DirectionChoice(override: .ltr, inherited: inherited), DirectionChoice(override: nil, inherited: inherited),
            DirectionChoice(override: .rtl, inherited: inherited),
        ]
        #expect(try choices() == expected)
        let download = try #require(try environment.downloadStore.fetchAll().first)
        #expect(download.directionContext == (try library.direction(of: "a-1").context))
        #expect(download.directionContext?.libraries == [.localSource])

        try await library.switchBack(address: server.url("/opds"))
        #expect(library.seriesTitles == names)
        #expect(try choices() == expected)
    }

    /// How the first read after the switch back goes.
    enum FirstRead: CaseIterable {
        case complete, cancelled, failed, missesAList
    }

    @Test("Back to a copy, a library has its direction again, and its series read in it", arguments: FirstRead.allCases)
    func directionsOfLibraries(firstRead: FirstRead) async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, library.server)
        server.listLibraries([("manga", ["kept", "left"]), ("zines", ["zine"])])
        try await library.refresh()
        try library.read("kept-1", page: 1)
        for key in ["manga", "zines"] {
            try environment.directionCoordinator.set(.ltr, for: .localLibrary(key), source: library.source)
        }
        let both: [DirectionTarget: ReadingDirection] = [.localLibrary("manga"): .ltr, .localLibrary("zines"): .ltr]
        #expect(try library.libraryDirections() == both)
        #expect(DirectionSettingsSnapshot.settingsSummary(environment: environment) == "Custom")

        try await library.edit(browsesLive: true)

        #expect(try library.libraryDirections() == both)
        let item = try #require(DirectionSettingsSnapshot.build(environment: environment).localSources.first)
        #expect(item.libraries.isEmpty)
        #expect(item.override == nil)
        #expect(DirectionPresentation.localSourceSummary(item) == "Right-to-left")
        #expect(DirectionSettingsSnapshot.settingsSummary(environment: environment) == "Right-to-left")

        server.listLibraries([("manga", ["kept", "left"])])
        switch firstRead {
        case .complete:
            try await library.switchBack()
        case .cancelled:
            let gate = server.hold("/series/left")
            try await library.edit(browsesLive: false)
            await gate.reached()
            environment.cancelRefresh(of: library.source)
            gate.open()
        case .failed:
            let root = server["/opds"]
            server["/opds"] = .status(500)
            try await library.edit(browsesLive: false)
            try await library.waitForTheEndOfTheRead()
            server["/opds"] = root
        case .missesAList:
            let list = server["/series/left"]
            server["/series/left"] = .status(500)
            try await library.edit(browsesLive: false)
            try await library.waitForTheEndOfTheRead()
            server["/series/left"] = list
        }
        if firstRead != .complete {
            try await library.waitForTheEndOfTheRead()
            #expect(try library.libraryDirections() == both)
            try await library.refresh()
        }

        #expect(library.seriesTitles == ["kept", "left"])
        #expect(try library.libraryDirections() == [.localLibrary("manga"): .ltr])
        #expect(try library.direction(of: "left-1").choice == DirectionChoice(override: nil, inherited: .ltr))
        #expect(try library.direction(of: "kept-1").choice == DirectionChoice(override: .ltr, inherited: .ltr))
    }

    /// Such a read counts as complete in a source without series.
    @Test("A read after the switch back that finds nothing leaves the directions of the libraries")
    func directionsAfterAnEmptyRead() async throws {
        let library = try await OPDSLibrary()
        library.server.listLibraries([("manga", ["a"])])
        try await library.refresh()
        try library.environment.directionCoordinator.set(.ltr, for: .localLibrary("manga"), source: library.source)
        try await library.edit(browsesLive: true)
        let root = library.server["/opds"]
        library.server["/opds"] = .feed(CatalogServer.navigation([]))

        try await library.switchBack()
        #expect(library.seriesTitles.isEmpty)
        #expect(try library.libraryDirections() == [.localLibrary("manga"): .ltr])

        library.server["/opds"] = root
        try await library.refresh()
        #expect(try library.direction(of: "a-1").choice == DirectionChoice(override: nil, inherited: .ltr))
    }

    /// The book that is opened there is not one from before the move, so the read after the switch back recognises none.
    @Test("The directions of libraries stay when the source moves while it is live, and no book uses them until then")
    func directionsAfterAMove() async throws {
        let library = try await MovingLibrary()
        let books = [Book(1, "First"), Book(2, "Second")]
        for server in [library.server, library.newServer] { server.listLibrary("manga", of: books) }
        try await library.refresh()
        try library.environment.directionCoordinator.set(.ltr, for: .localLibrary("manga"), source: library.source)
        func choice(_ name: String) throws -> DirectionChoice {
            library.environment.resolveDirection(for: try library.volume(name)).choice
        }
        let (ofTheLibrary, ofTheDevice) = (
            DirectionChoice(override: nil, inherited: .ltr), DirectionChoice(override: nil, inherited: .rtl)
        )
        #expect(try choice("First") == ofTheLibrary)

        try await library.edit(baseURL: library.newServer.url("/opds"), browsesLive: true)
        #expect(library.environment.series.isEmpty)
        try await library.open(books[1], from: library.newServer)
        #expect(library.environment.activeReaderSession?.directionChoice == ofTheDevice)
        library.environment.activeReaderSession = nil
        library.environment.reloadFromStore()
        try library.read("Second", page: 6)
        try await library.edit(baseURL: library.source.baseURL, browsesLive: false)
        try await library.refresh()

        #expect(try library.contents() == ["First": Content(), "Second": Content(page: 6)])
        #expect(try choice("First") == ofTheLibrary)
        #expect(try choice("Second") == ofTheLibrary)
    }

    /// Nothing tells such a server from another one, so this is the rule for any source that moves.
    @Test("The directions of libraries go if the source moved while it was live and the server lacks the book that was kept")
    func directionsAfterAMoveWithoutTheOldBook() async throws {
        let library = try await MovingLibrary()
        let books = [Book(1, "First"), Book(2, "Second")]
        library.server.listLibrary("manga", of: books)
        library.newServer.listLibrary("manga", of: [books[1]])
        try await library.refresh()
        try library.read("First", page: 5)
        try library.environment.directionCoordinator.set(.ltr, for: .localLibrary("manga"), source: library.source)
        func directions() throws -> [DirectionTarget: ReadingDirection] {
            try library.environment.directionStore.choices(in: .local(sourceID: library.source.id))
        }

        try await library.edit(baseURL: library.newServer.url("/opds"), browsesLive: true)
        #expect(try library.contents() == ["First": Content(page: 5)])
        #expect(try directions()[.localLibrary("manga")] == .ltr)
        try await library.edit(baseURL: library.source.baseURL, browsesLive: false)
        try await library.refresh()

        #expect(try library.contents() == ["First": Content(page: 5), "Second": Content()])
        #expect(library.environment.opdsLibraries(for: library.source.id).map(\.remoteKey) == ["manga"])
        #expect(try directions()[.localLibrary("manga")] == nil)
        // The book that was kept had the direction as its own since the switch.
        #expect(try directions().count == 1)
    }

    @Test("Edits of a live source and the start of the app leave the directions of its libraries, and its removal takes them")
    func directionsOfALiveSource() async throws {
        let library = try await OPDSLibrary()
        library.server.listLibraries([("manga", ["a"])])
        try await library.refresh()
        try library.environment.directionCoordinator.set(.ltr, for: .localLibrary("manga"), source: library.source)
        let expected: [DirectionTarget: ReadingDirection] = [.localLibrary("manga"): .ltr]

        try await library.edit(browsesLive: true)
        try await library.edit(browsesLive: true)
        #expect(try library.libraryDirections() == expected)
        try await library.edit(address: CatalogServer().url("/opds"), browsesLive: true)
        #expect(try library.libraryDirections() == expected)
        let environment = AppEnvironment(
            database: library.environment.database, userDefaults: library.defaults, urlSession: CatalogServer.session()
        )
        #expect(try library.libraryDirections() == expected)

        try environment.deleteSource(#require(environment.source(id: library.source.id)))
        #expect(try library.libraryDirections().isEmpty)
    }

    @Test("A download that begins after the question keeps its series")
    func downloadAfterTheQuestion() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        try await library.refresh()
        try library.read("a-1", page: 4)
        #expect(library.environment.seriesLeaving(whenLive: library.source) == 2)
        try library.environment.downloadStore.enqueue(
            sourceID: library.source.id, volumeID: library.volumeID("b-1"), editionKey: "default"
        )

        try await library.edit(browsesLive: true)

        #expect(library.seriesTitles == ["a", "b"])
    }

    @Test("A book that is opened while the edit waits for downloads to stop keeps its series")
    func openedWhileTheEditWaits() async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        library.server.serve([Book(1, "First"), Book(2, "Second"), Book(3, "Third")])
        try await library.refresh()
        _ = try library.startDownload("First")
        library.transport.holdsResumeData = true
        #expect(environment.seriesLeaving(whenLive: library.source) == 2)
        let address = library.newServer.url("/opds")
        let edit = RefreshUnderWay { try await library.edit(baseURL: address, browsesLive: true) }
        try await eventually("The edit does not wait") { library.transport.isHoldingResumeData }

        environment.openReader(volume: try library.volume("Second"))
        #expect(environment.seriesLeaving(whenLive: library.source) == 1)
        library.transport.holdsResumeData = false
        try await edit.end().get()

        #expect(environment.series.map(\.title).sorted() == ["First", "Second"])
        #expect(environment.source(id: library.source.id)?.baseURL == address)
    }

    // MARK: - Back to a copy

    @Test("Back to a copy, the source is read in full, and the saved books are there once, with their places")
    func backToACopy() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b", "c"])
        try await library.refresh()
        try library.read("a-1", page: 4)
        try await library.edit(browsesLive: true)
        #expect(library.seriesTitles == ["a"])
        let requests = library.server.requests.count

        try await library.switchBack()

        #expect(library.environment.source(id: library.source.id)?.browsesLive == false)
        #expect(library.server.requests.count > requests)
        #expect(library.seriesTitles == ["a", "b", "c"])
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1"])
        #expect(try library.page(of: "a-1") == 4)
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
    }

    /// Where the source goes while it is live. The first host has its books under no path, the second under one, and only
    /// an address that was noted tells that.
    @Test(
        "The saved books are found too after the source went to two other hosts while it was live",
        arguments: [false, true], [false, true]
    )
    func twoOtherHosts(booksHaveIdentifiers: Bool, switchesWithTheAddress: Bool) async throws {
        let library = try await MovingLibrary()
        let (second, third) = (library.newServer, CatalogServer())
        let books = (1...5).map {
            Book($0, "Book \($0)", identifier: booksHaveIdentifiers ? "book-\($0)" : nil)
        }
        library.server.serve(books)
        try await library.refresh()
        try library.read("Book 1", page: 5)
        func open(_ number: Int, on server: CatalogServer, page: Int) async throws {
            try await library.open(books[number - 1], from: server)
            library.environment.activeReaderSession = nil
            library.environment.reloadFromStore()
            try library.read("Book \(number)", page: page)
        }

        if !switchesWithTheAddress { try await library.edit(baseURL: library.source.baseURL, browsesLive: true) }
        second.serve(books, below: "/b")
        try await library.edit(baseURL: second.url("/b/opds"), browsesLive: true)
        #expect(library.environment.series.map(\.title) == ["Book 1"])
        try await open(2, on: second, page: 6)
        third.serve(books)
        if !switchesWithTheAddress {
            try await library.edit(baseURL: third.url("/opds"))
            try await open(3, on: third, page: 7)
        }
        try await library.edit(baseURL: third.url("/opds"), browsesLive: false)
        #expect(library.environment.unfinishedFirstReads == [library.source.id])

        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contents() == [
                "Book 1": Content(page: 5), "Book 2": Content(page: 6),
                "Book 3": Content(page: switchesWithTheAddress ? nil : 7), "Book 4": Content(), "Book 5": Content(),
            ])
        }
        #expect(library.environment.unfinishedFirstReads.isEmpty)
    }

    /// The books at the second address are under a path that the third does not have, and only an address that was noted
    /// tells that.
    @Test("A book keeps its place when the address changes again before the read after the switch has ended")
    func editBeforeTheReadEnds() async throws {
        let library = try await MovingLibrary()
        let (second, third) = (library.newServer, CatalogServer())
        let books = (1...3).map { Book($0, "Book \($0)") }
        library.server.serve(books)
        try await library.refresh()
        try library.read("Book 1", page: 5)
        try await library.edit(baseURL: library.source.baseURL, browsesLive: true)
        second.serve(books, below: "/b")
        try await library.edit(baseURL: second.url("/b/opds"))
        try await library.open(books[1], from: second)
        library.environment.activeReaderSession = nil
        library.environment.reloadFromStore()
        try library.read("Book 2", page: 6)

        let gate = second.hold("/b/opds")
        defer { gate.open() }
        try await library.edit(baseURL: library.source.baseURL, browsesLive: false)
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        third.serve(books)
        try await library.edit(baseURL: third.url("/opds"))
        gate.open()
        _ = try await refresh.end()

        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.allVolumes().count == 3)
            #expect(try library.contents() == [
                "Book 1": Content(page: 5), "Book 2": Content(page: 6), "Book 3": Content(),
            ])
        }
    }

    /// An address other than the present one would keep the read from having batches.
    @Test("Back to a copy at the address where its books were saved, a source that was live from the start is read in batches")
    func batchesWithASavedSeries() async throws {
        let library = try await OPDSLibrary()
        library.environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
        try await library.edit(browsesLive: true)
        try library.addUnusedSeries("a")
        library.server.countOPDSSeries(["a", "b", "last"])
        let gate = library.server.hold("/series/last")
        defer { gate.open() }

        try await library.edit(browsesLive: false)
        await gate.reached()
        try await eventually("No series is shown before the end") { library.seriesTitles == ["a", "b"] }

        gate.open()
        try await eventually("The source is not read") { library.environment.unfinishedFirstReads.isEmpty }
        #expect(library.seriesTitles == ["a", "b", "last"])
    }

    /// Both of the addresses it goes to are names of one server, whose links have a third. Books that were opened under
    /// that while the source was live do not make it another server than the one left.
    @Test("A book keeps its place when the source moved twice while it was live, to a server whose links name another host")
    func linksWithAnotherHost() async throws {
        let library = try await MovingLibrary()
        let (second, third) = (library.newServer, CatalogServer())
        let books = [Book(1, "First"), Book(2, "Second")]
        library.server.serve([books[0]])
        try await library.refresh()
        try library.read("First", page: 5)
        try await library.edit(baseURL: library.source.baseURL, browsesLive: true)
        let links = "http://\(CatalogServer().host):25600"
        let feed = CatalogServer.feed(volumes: books.map { $0.entry(below: links) })
        for server in [second, third] { server["/opds"] = .feed(feed) }

        try await library.edit(baseURL: second.url("/opds"))
        try await library.open(books[1], from: second)
        library.environment.activeReaderSession = nil
        library.environment.reloadFromStore()
        try library.read("Second", page: 6)
        try await library.edit(baseURL: third.url("/opds"))
        try await library.edit(baseURL: third.url("/opds"), browsesLive: false)

        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.allVolumes().count == 2)
            #expect(try library.contents() == ["First": Content(page: 5), "Second": Content(page: 6)])
        }
    }

    /// Where the source was before, when no series is left of it.
    enum EarlierAddress: CaseIterable {
        /// Only the address noted then tells.
        case beforeTheSwitch
        /// Only the pending server move tells.
        case anotherServerAndBack
    }

    @Test("Back to a copy without a series, the source is read in batches wherever it was before", arguments: EarlierAddress.allCases)
    func backWithoutASeries(earlier: EarlierAddress) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
        library.serveSeries(["a"])
        try await library.refresh()
        let other = CatalogServer()
        other.listOPDSSeries(["a"])
        let address: URL
        switch earlier {
        case .beforeTheSwitch:
            address = other.url("/opds")
            _ = try await environment.saveSource(
                existingID: library.source.id, kind: .opds, name: "Komga", baseURL: address, sourceCredentials: nil,
                replaceCredentials: false
            )
            try await library.refresh()
            try await library.edit(address: address, browsesLive: true)
        case .anotherServerAndBack:
            address = library.server.url("/opds")
            try await library.edit(address: other.url("/opds"), browsesLive: true)
            try await library.edit(address: address, browsesLive: true)
        }
        #expect(library.seriesTitles.isEmpty)

        let server = earlier == .beforeTheSwitch ? other : library.server
        server.countOPDSSeries(["a", "last"])
        let gate = server.hold("/series/last")
        try await library.edit(address: address, browsesLive: false)
        await gate.reached()
        try await eventually("The first series is not shown") { library.seriesTitles == ["a"] }
        #expect(environment.unfinishedFirstReads == [library.source.id])
        gate.open()
        try await eventually("The source is not read") { environment.unfinishedFirstReads.isEmpty }
        #expect(library.seriesTitles == ["a", "last"])
    }

    // MARK: - Without a switch

    @Test("An edit of the name alone switches nothing", arguments: [false, true], [false, true])
    func editOfTheNameAlone(isLive: Bool, isGiven: Bool) async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a"])
        try await library.refresh()
        if isLive { try await library.edit(browsesLive: true) }
        // A live source lets such a series go at the start of the app, not at every edit.
        try library.addUnusedSeries("b")
        let requests = library.server.requests.count

        let source = try await library.environment.saveSource(
            existingID: library.source.id, kind: .opds, name: "Shelf", baseURL: library.source.baseURL,
            sourceCredentials: nil, replaceCredentials: false, browsesLive: isGiven ? isLive : nil
        )

        #expect(source.name == "Shelf")
        #expect(source.browsesLive == isLive)
        #expect(library.seriesTitles == (isLive ? ["b"] : ["a", "b"]))
        #expect(library.environment.unfinishedFirstReads.isEmpty)
        #expect(library.server.requests.count == requests)
    }

    // MARK: - The start of the app

    @Test("The start of the app lets unused series of a live source go, and those of no other")
    func start() async throws {
        let library = try await OPDSLibrary()
        library.serveSeries(["a", "b"])
        try await library.refresh()
        try library.read("a-1", page: 4)
        try await library.edit(browsesLive: true)
        try library.addUnusedSeries("c")
        let copy = Source(id: "copy", kind: .opds, name: "Copy", baseURL: CatalogServer().url("/opds"))
        try library.environment.catalogStore.upsertSources([copy])
        try library.addUnusedSeries("d", in: copy.id)
        #expect(library.seriesTitles == ["a", "c", "d"])

        let environment = AppEnvironment(
            database: library.environment.database, userDefaults: library.defaults, urlSession: CatalogServer.session()
        )

        #expect(environment.series.map(\.title).sorted() == ["a", "d"])
    }
}

/// What the sheet of a source decides about its switch and asks before series leave Library.
struct LiveSwitchSheetTests {
    private static func source(_ kind: SourceKind, isLive: Bool = false) -> Source {
        Source(id: "s", kind: kind, name: "Shelf", baseURL: URL(string: "https://books.example"), browsesLive: isLive)
    }

    @Test("The switch is there for every OPDS source and no other", arguments: [SourceKind.taiyaku, .opds, .local])
    func switchShown(kind: SourceKind) {
        for existing in [nil, Self.source(kind)] {
            let choice = LiveBrowsingChoice(kind: kind, existing: existing, isOn: false, isOnAtFirst: false)
            #expect(choice.showsSwitch == (kind == .opds))
        }
    }

    /// The stored source can have been switched elsewhere since the sheet was opened.
    @Test("An edit saves what the switch says only when the person has changed it", arguments: [false, true], [false, true])
    func savedValue(isOnAtFirst: Bool, isOn: Bool) {
        func choice(_ kind: SourceKind, _ existing: Source?) -> LiveBrowsingChoice {
            LiveBrowsingChoice(kind: kind, existing: existing, isOn: isOn, isOnAtFirst: isOnAtFirst)
        }
        for isLiveNow in [false, true] {
            let edit = choice(.opds, Self.source(.opds, isLive: isLiveNow))
            #expect(edit.valueToSave == (isOn == isOnAtFirst ? nil : isOn))
            #expect(edit.turnsLive == (isOn && !isOnAtFirst && !isLiveNow))
        }
        // A draft of a new source can have the switch on from the start.
        #expect(choice(.opds, nil).valueToSave == isOn)
        #expect(choice(.taiyaku, nil).valueToSave == nil)
    }

    @Test("Only a source that is not live yet can turn live")
    func turningLive() {
        func turnsLive(_ kind: SourceKind, _ existing: Source?, isOn: Bool = true) -> Bool {
            LiveBrowsingChoice(kind: kind, existing: existing, isOn: isOn, isOnAtFirst: false).turnsLive
        }
        #expect(turnsLive(.opds, Self.source(.opds)))
        #expect(!turnsLive(.opds, Self.source(.opds), isOn: false))
        #expect(!turnsLive(.opds, Self.source(.opds, isLive: true)))
        #expect(!turnsLive(.opds, nil))
        #expect(!turnsLive(.taiyaku, Self.source(.taiyaku)))
    }

    @Test("The question counts the series")
    func question() {
        func question(_ count: Int) -> LiveSwitchQuestion? {
            LiveSwitchQuestion(typedName: "Shelf", storedName: "Shelf", seriesLeaving: count)
        }
        #expect(question(0) == nil)
        let one = question(1)
        #expect(one?.title == "Browse “Shelf” live?")
        #expect(
            one?.message
                == "1 series that you haven't read or downloaded leaves Library. Your places and downloads stay."
        )
        let many = question(412)
        #expect(many?.title == "Browse “Shelf” live?")
        #expect(
            many?.message
                == "412 series that you haven't read or downloaded leave Library. Your places and downloads stay."
        )
    }

    @Test("The question has the name in the field, and the stored one when the field is empty", arguments: [
        ("Attic", "Attic"), ("  Attic ", "Attic"), ("", "Shelf"), (" \n", "Shelf"),
    ])
    func nameInTheQuestion(typed: String, asked: String) {
        let question = LiveSwitchQuestion(typedName: typed, storedName: "Shelf", seriesLeaving: 1)
        #expect(question?.title == "Browse “\(asked)” live?")
    }
}

private extension CatalogServer {
    /// Answers with a catalog of one library, which has these books.
    func listLibrary(_ name: String, of books: [Book]) {
        let entries = books.map { $0.entry(below: "") }
        self["/opds"] = .feed(Self.feed(volumes: entries, links: [("Libraries", "/libraries")]))
        self["/libraries"] = .feed(Self.navigation([], links: [(name, "/libraries/\(name)")]))
        self["/libraries/\(name)"] = .feed(Self.feed(volumes: entries))
    }

    /// Answers with a catalog of these libraries, whose series have one volume each.
    func listLibraries(_ libraries: [(name: String, series: [String])]) {
        self["/opds"] = .feed(Self.navigation([], links: [("Libraries", "/libraries")]))
        self["/libraries"] = .feed(Self.navigation([], links: libraries.map { ($0.name, "/libraries/\($0.name)") }))
        for (name, series) in libraries {
            self["/libraries/\(name)"] = .feed(Self.navigation([], links: [("Series", "/libraries/\(name)/series")]))
            self["/libraries/\(name)/series"] = .feed(Self.navigation(series))
            for one in series { self["/series/\(one)"] = .feed(Self.volumes(["\(one)-1"])) }
        }
    }
}

private extension OPDSLibrary {
    /// Saves the source as the sheet does.
    @discardableResult
    func edit(address: URL? = nil, browsesLive: Bool) async throws -> Source {
        try await environment.saveAndRefresh {
            try await environment.saveSource(
                existingID: source.id, kind: .opds, name: source.name, baseURL: address ?? source.baseURL,
                sourceCredentials: nil, replaceCredentials: false, browsesLive: browsesLive
            )
        }
    }

    /// Makes the source a copy again, and returns when it has been read.
    func switchBack(address: URL? = nil) async throws {
        try await edit(address: address, browsesLive: false)
        #expect(environment.unfinishedFirstReads == [source.id])
        #expect(environment.isRefreshing(source))
        try await eventually("The source is not read") {
            environment.unfinishedFirstReads.isEmpty && !environment.isRefreshing(source)
        }
    }

    func waitForTheEndOfTheRead() async throws {
        try await eventually("The read does not end") { !environment.isRefreshing(source) }
    }

    /// Those stored for the libraries of the source, whether the library has these or not.
    func libraryDirections() throws -> [DirectionTarget: ReadingDirection] {
        try environment.directionStore.choices(in: .local(sourceID: source.id)).filter {
            if case .localLibrary = $0.key { true } else { false }
        }
    }

    func read(_ name: String, page: Int) throws {
        try environment.progressStore.saveProgress(ReadingProgress(
            volumeID: volumeID(name), editionKey: "default", pageIndex: page, totalPages: 10, isCompleted: false
        ))
        environment.reloadFromStore()
    }

    func page(of name: String) throws -> Int? {
        try environment.catalogStore.fetchVolume(id: volumeID(name))?.progress?.pageIndex
    }

    func direction(of name: String) throws -> (context: DirectionContext, choice: DirectionChoice) {
        environment.resolveDirection(for: try #require(try environment.catalogStore.fetchVolume(id: volumeID(name))))
    }

    /// Adds a series with one volume, as one is left of a book that was opened and closed at its first page.
    func addUnusedSeries(_ name: String, in sourceID: String? = nil) throws {
        let sourceID = sourceID ?? source.id
        let series = Series(id: "\(sourceID):series:\(name)", sourceID: sourceID, title: name)
        try environment.catalogStore.upsertCatalog(
            sourceID: sourceID, series: [series],
            volumes: [Volume(id: "\(sourceID):vol:\(name)-1", sourceID: sourceID, seriesID: series.id, title: name)],
            pruneMissing: false
        )
        environment.reloadFromStore()
    }

    func addLibrary(_ key: String, with titles: [String]) throws {
        let id = CoreModels.OPDSLibrary.makeID(sourceID: source.id, remoteKey: key)
        let seriesIDs = try titles.map { try #require(series($0)).id }
        try environment.database.dbQueue.write { db in
            try db.execute(
                sql: "INSERT INTO opds_libraries (id, sourceID, remoteKey, name) VALUES (?, ?, ?, ?)",
                arguments: [id, source.id, key, key]
            )
            for seriesID in seriesIDs {
                try db.execute(
                    sql: "INSERT INTO opds_library_series (libraryID, seriesID, sourceID) VALUES (?, ?, ?)",
                    arguments: [id, seriesID, source.id]
                )
            }
        }
        environment.reloadFromStore()
    }
}
