import CoreModels
import Foundation
import GRDB
import OPDSClient
import Storage
import Testing
@testable import AppUI

/// What a book that is opened from the list of its series brings with it.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct OPDSSeriesListTests {
    private static let books = (1...3).map { Book($0, "Volume \($0)", identifier: "book-\($0)") }

    @Test("A page tells the list of its series as far as it is loaded")
    func listOfAPage() async throws {
        let library = try await MovingLibrary()
        library.server["/list"] = .feed(CatalogServer.feed(volumes: [Self.books[0].entry(below: "")], next: "/list/2"))
        library.server["/list/2"] = .feed("""
        {"metadata":{"title":"Feed"},"links":[{"rel":"next","href":"/list/3","type":"application/opds+json"}],
         "publications":[\(Self.books[1].entry(below: ""))],
         "groups":[{"metadata":{"title":"More"},"publications":[\(Self.books[2].entry(below: ""))]}]}
        """)
        let page = try library.pageOfSeries()
        #expect(page.seriesList == nil)
        await page.loadIfNeeded()
        #expect(page.seriesList?.books.map(\.title) == ["Volume 1"])
        #expect(page.seriesList?.nextPage?.path == "/list/2")
        await page.loadMore()
        let list = try #require(page.seriesList)
        #expect(list.series == MovingLibrary.moonTide)
        #expect(list.books.map(\.title) == ["Volume 1", "Volume 2", "Volume 3"])
        #expect(list.nextPage?.path == "/list/3")
        #expect(list.addressesRead.compactMap { URL(string: $0)?.path }.sorted() == ["/list", "/list/2"])
        #expect(try library.pageOfSeries(MovingLibrary.moonTide, isOfSeries: false).seriesList == nil)
    }

    @Test("A book opened from its series' list brings the others, and the next volume is offered", arguments: [
        false, true,
    ], [false, true])
    func bringsTheOthers(isLive: Bool, isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        if isLive { try await library.browseLive() }
        // It can be neither read nor downloaded.
        let unopenable = #"{"metadata":{"identifier":"none","title":"Volume 4"},"links":[]}"#
        library.server["/list"] = .feed(CatalogServer.feed(volumes: Self.books.map { $0.entry(below: "") } + [unopenable]))
        let list = try await library.listOfSeries()

        try await library.take(Self.books[0], from: list, isDownload: isDownload)

        #expect(try library.volumes().keys.sorted() == (1...3).map { "Moon Tide/Volume \($0)" })
        #expect(library.environment.series.map(\.volumeCount) == [3])
        #expect(library.environment.series.map(\.unreadCount) == [3])
        #expect(try library.allVolumes().map { $0.editions.first?.remoteURL?.path } == (1...3).map { "/files/\($0).cbz" })
        let volume = if isDownload {
            try library.volume("Moon Tide/Volume 1")
        } else {
            try #require(library.environment.activeReaderSession).volume
        }
        #expect(library.next(after: volume) == "Volume 2")
        #expect(library.transport.started.count == (isDownload ? 1 : 0))
        #expect(library.environment.lastErrorMessage == nil)
    }

    @Test("From a mixed list it comes alone, and no next volume is offered", arguments: [false, true], [false, true])
    func mixedList(isLive: Bool, isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        if isLive { try await library.browseLive() }
        library.server.serve(Self.books)

        try await library.take(Self.books[0], from: nil, isDownload: isDownload)

        let volume = try library.volume("Volume 1")
        #expect(try library.allVolumes().count == 1)
        #expect(library.environment.series.map(\.itemKind) == [.book])
        #expect(library.next(after: volume) == nil)
    }

    @Test("Books of the list that name another series are left out", arguments: [false, true], [1, 3])
    func otherSeriesInTheList(isLive: Bool, opened: Int) async throws {
        let library = try await MovingLibrary()
        if isLive { try await library.browseLive() }
        let books = Array(Self.books.prefix(2)) + (3...4).map {
            Book($0, "Volume \($0)", series: "Night Ferry", identifier: "book-\($0)")
        }
        library.serveList(books)

        try await library.take(books[opened - 1], from: try await library.listOfSeries())

        #expect(try library.volumes().keys.sorted() == (opened == 1
            ? ["Moon Tide/Volume 1", "Moon Tide/Volume 2"] : ["Night Ferry/Volume 3", "Night Ferry/Volume 4"]))
    }

    @Test("A book that the list does not have is saved with the list", arguments: [false, true])
    func bookThatIsNotInTheList(isLive: Bool) async throws {
        let library = try await MovingLibrary()
        if isLive { try await library.browseLive() }
        library.serveList(Self.books)
        let list = try await library.listOfSeries()
        try await library.take(
            Self.books[0], from: OPDSSeriesList(series: list.series, books: Array(list.books.dropFirst()), nextPage: nil),
            in: list
        )
        #expect(try library.allVolumes().count == 3)
    }

    @Test(
        "A book saved alone moves into its series with its place, layout, download and direction, and leaves nothing empty",
        arguments: [false, true], [false, true]
    )
    func bookSavedAlone(isLive: Bool, isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        if isLive { try await library.browseLive() }
        library.server.serve(Self.books)
        library.serveList(Self.books)
        try await library.take(Self.books[0], from: nil)
        let alone = try library.volume("Volume 1")
        try library.read("Volume 1", page: 4)
        environment.saveRegroupBreakpoints([3], volumeID: alone.id, editionKey: "default")
        environment.saveLandscapePages([5], volumeID: alone.id, editionKey: "default")
        try await library.download("Volume 1")
        let target = try #require(environment.resolveDirection(for: alone).context.target)
        try environment.directionCoordinator.set(.ltr, for: target, source: library.source)
        #expect(environment.resolveDirection(for: alone).choice.override == .ltr)
        environment.activeReaderSession = nil

        try await library.take(Self.books[0], from: try await library.listOfSeries(), isDownload: isDownload)

        // In a copy the next refresh moves it, and only the others are in the series until then.
        let name = isLive ? "Moon Tide/Volume 1" : "Volume 1"
        #expect(try library.volumes().keys.sorted() == ["Moon Tide/Volume 2", "Moon Tide/Volume 3", name].sorted())
        let volume = try library.volume(name)
        #expect(volume.id == alone.id)
        #expect(volume.seriesID == alone.seriesID || isLive)
        #expect(library.content(of: volume) == Content(page: 4, breakpoints: [3], hasFile: true))
        #expect(environment.landscapePages(forVolumeID: volume.id, editionKey: "default") == [5])
        #expect(environment.resolveDirection(for: volume).choice.override == .ltr)
        #expect(environment.series.count == (isLive ? 1 : 2))
        #expect(environment.series.allSatisfy { $0.volumeCount == (isLive ? 3 : $0.id == volume.seriesID ? 1 : 2) })
        #expect(library.next(after: volume) == (isLive ? "Volume 2" : nil))
        let record = try #require(try environment.downloadStore.fetchAll().first)
        #expect(record.directionContext?.target == DirectionTarget(opdsSeriesID: volume.seriesID, sourceID: library.source.id))
        if !isDownload {
            let session = try #require(environment.activeReaderSession)
            #expect(session.volume.seriesID == volume.seriesID)
            #expect(session.initialPage == 4)
            #expect(session.directionChoice.override == .ltr)
        }
    }

    @Test("Of two books that were saved alone, the one that is opened gives the series its direction")
    func directionOfTheOpenedBook() async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        try await library.browseLive()
        library.server.serve(Self.books)
        library.serveList(Self.books)
        for (book, direction) in zip(Self.books, [ReadingDirection.rtl, .ltr]) {
            try await library.take(book, from: nil)
            let context = environment.resolveDirection(for: try library.volume(book.name)).context
            try environment.directionCoordinator.set(direction, for: try #require(context.target), source: library.source)
        }

        try await library.take(Self.books[1], from: try await library.listOfSeries())

        #expect(environment.activeReaderSession?.directionChoice.override == .ltr)
        #expect(environment.series.count == 1)
    }

    /// `openOPDSPublication` has the source as it was when the person chose the book.
    @Test("A source that was switched while its book was on the way is saved to as it is now", arguments: [false, true])
    func switchedMeanwhile(isLive: Bool) async throws {
        let library = try await MovingLibrary()
        if !isLive { try await library.browseLive() }
        library.server.serve([Self.books[0]])
        library.serveList(Self.books)
        try await library.take(Self.books[0], from: nil)
        let (list, before) = (try await library.listOfSeries(), library.source)
        library.read(try library.volume("Volume 1"), page: 2)
        library.environment.activeReaderSession = nil
        var switched = before
        switched.browsesLive = isLive
        try library.environment.catalogStore.upsertSources([switched])
        library.environment.reloadFromStore()

        try await library.environment.openOPDSPublication(list.books[0], source: before, from: list)

        #expect(try library.volumes().keys.contains("Moon Tide/Volume 1") == isLive)
    }

    @Test("The series of a live source takes over the cover that leads to its list")
    func coverOfTheSeries() async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.serveList(Self.books)
        for cover in ["old", "new"].map({ library.server.url("/covers/\($0)") }) {
            try await library.take(Self.books[0], from: try await library.listOfSeries(cover: cover))
            #expect(library.environment.series.map(\.coverURL) == [cover])
        }
    }

    /// The link to the list can have an ID that the books do not give.
    @Test("So does one that its books name by its title alone, or by its ID with another title", arguments: [
        ("moon tide", nil), ("Tide", "moon"),
    ] as [(String, String?)])
    func coverOfASeriesThatItsBooksName(title: String, id: String?) async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        let book = Book(1, "Volume 1", series: title, seriesIdentifier: id, identifier: "book-1")
        library.serveList([book])
        for cover in ["old", "new"].map({ library.server.url("/covers/\($0)") }) {
            try await library.take(book, from: try await library.listOfSeries(cover: cover))
            #expect(library.environment.series.map(\.coverURL) == [cover])
        }
    }

    @Test("A series keeps its own cover when its book is opened from the list of another", arguments: [false, true])
    func coverOfAnotherSeriesInTheList(isSavedBefore: Bool) async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        let books = [Self.books[0], Book(3, "Volume 3", series: "Night Ferry", identifier: "book-3")]
        library.server.serve(books)
        library.serveList(books)
        if isSavedBefore { try await library.take(books[1], from: nil) }

        try await library.take(books[1], from: try await library.listOfSeries(cover: library.server.url("/covers/moon")))

        library.environment.reloadFromStore()
        #expect(library.environment.series.map(\.title) == ["Night Ferry"])
        #expect(library.environment.series.map(\.coverURL?.path) == ["/covers/3.png"])
    }

    @Test("So does the series that the library has a book in, when the book names none")
    func coverOfTheSeriesThatHasTheBook() async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.serveList([Self.books[0]])
        let (ferry, moon) = (library.server.url("/covers/ferry"), library.server.url("/covers/moon"))
        try await library.take(
            Self.books[0], from: try await library.listOfSeries(id: "ferry", title: "Night Ferry", cover: ferry)
        )

        try await library.take(Self.books[0], from: try await library.listOfSeries(cover: moon))

        library.environment.reloadFromStore()
        #expect(library.environment.series.map(\.title) == ["Night Ferry"])
        #expect(library.environment.series.map(\.coverURL) == [ferry])
    }

    /// The server has the book in another series than before, under the same ID.
    @Test("The list of another series brings nothing into the one that has the book", arguments: [false, true], [
        false, true,
    ])
    func listOfAnotherSeries(isLive: Bool, isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        if isLive { try await library.browseLive() }
        library.serveList([Self.books[0]])
        try await library.take(Self.books[0], from: try await library.listOfSeries(id: "ferry", title: "Night Ferry"))
        library.server.serve(Self.books)
        try await library.take(Self.books[1], from: nil)
        library.environment.activeReaderSession = nil
        try await library.edit(baseURL: library.newServer.url("/opds"))
        let moved = Book(1, "Chapter 9", identifier: "book-1")
        library.servePages([[moved, Self.books[1], Self.books[2]], [Book(4, "Volume 4", identifier: "book-4")]].map {
            $0.map { $0.entry(below: "") }
        }, on: library.newServer)

        let list = try await library.listOfSeries(cover: library.newServer.url("/covers/moon"))
        try await library.take(moved, from: list, isDownload: isDownload)
        await library.environment.seriesListsAreRead()

        #expect(try library.volumes().keys.sorted() == ["Night Ferry/Volume 1", "Volume 2"])
        let (ferry, alone) = (try library.volume("Night Ferry/Volume 1"), try library.volume("Volume 2"))
        #expect(ferry.volumeNumber == 1)
        let host = (isLive ? library.newServer : library.server).host
        #expect(ferry.editions.first?.remoteURL?.host == host)
        #expect(ferry.coverURL?.host == host)
        #expect(alone.editions.first?.remoteURL?.host == library.server.host)
        #expect(library.environment.series.first { $0.title == "Night Ferry" }?.coverURL == ferry.coverURL)
        #expect(library.newServer.requests.compactMap { $0.url?.path }.filter { $0.hasPrefix("/list") } == ["/list"])
        #expect(library.transport.started.count == (isDownload ? 1 : 0))
        #expect(library.environment.activeReaderSession?.volume.seriesID == (isDownload ? nil : ferry.seriesID))
        #expect(library.environment.lastErrorMessage == nil)
    }

    /// The link to a list can have another ID than the books give, and a server can give a series a new one.
    @Test("A list with another ID for the series fills the one that has the book when the titles agree", arguments: [
        false, true,
    ], [false, true])
    func listWithAnotherIDForTheSeries(isLive: Bool, isNamedByItsBooks: Bool) async throws {
        let library = try await MovingLibrary()
        if isLive { try await library.browseLive() }
        library.serveList([Self.books[0]])
        try await library.take(Self.books[0], from: try await library.listOfSeries(id: "first", title: "Moon Tide"))
        let seriesID = try library.volume("Moon Tide/Volume 1").seriesID
        let books = (1...3).map {
            Book(
                $0, "Volume \($0)", series: isNamedByItsBooks ? " moon TIDE " : nil, seriesIdentifier: "second",
                identifier: "book-\($0)"
            )
        }
        library.servePages([[books[0], books[1]], [books[2]]].map { $0.map { $0.entry(below: "") } })

        let title = isNamedByItsBooks ? "Night Ferry" : " moon TIDE "
        try await library.take(books[0], from: try await library.listOfSeries(id: "second", title: title))
        await library.environment.seriesListsAreRead()

        #expect(try library.volumes().mapValues(\.seriesID)
            == Dictionary(uniqueKeysWithValues: (1...3).map { ("Moon Tide/Volume \($0)", seriesID) }))
        #expect(library.pagesAskedFor() == ["/list", "/list", "/list/2"])
    }

    /// The list names the series that has the book, and its books name theirs.
    @Test("What the books name goes before the title of their list")
    func booksOfAnotherSeriesInAListWithTheStoredTitle() async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.serveList([Self.books[0]])
        try await library.take(Self.books[0], from: try await library.listOfSeries(id: "first", title: "Moon Tide"))
        let books = (1...2).map {
            Book($0, "Volume \($0)", series: "Night Ferry", seriesIdentifier: "ferry", identifier: "book-\($0)")
        }
        library.serveList(books)

        try await library.take(books[0], from: try await library.listOfSeries(id: "second", title: "Moon Tide"))

        #expect(try library.volumes().keys.sorted() == ["Moon Tide/Volume 1"])
    }

    /// Reading them anew takes a few reads of the database for each download of the source, before the reader opens.
    @Test("What the downloads of a live source know of their series is read anew only when a book moves", arguments: [
        false, true,
    ])
    func contextsOfDownloads(moves: Bool) async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.server.serve(Self.books)
        library.serveList([Self.books[0]])
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        try await library.download("Moon Tide/Volume 1")
        if moves { try await library.take(Self.books[1], from: nil) }
        try library.execute("UPDATE downloads SET directionContext = NULL")
        library.serveList([Book(1, "First", identifier: "book-1")] + Self.books.dropFirst())

        try await library.take(Self.books[1], from: try await library.listOfSeries())

        #expect(try library.volumes().keys.sorted() == ["Moon Tide/First", "Moon Tide/Volume 2", "Moon Tide/Volume 3"])
        #expect(try library.environment.downloadStore.fetchAll().map { $0.directionContext != nil } == [moves])
    }

    @Test("A download from a list of the server's old address saves that book alone", arguments: [false, true])
    func downloadFromAnOutdatedList(isLive: Bool) async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        if isLive { try await library.browseLive() }
        library.serveList(Self.books + [Book(4, "Volume 4", identifier: "book-4")])
        let (source, list) = (library.source, try await library.listOfSeries())
        try await library.edit(baseURL: library.newServer.url("/opds"))
        library.serveList(Array(Self.books.prefix(2)), on: library.newServer)
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        let waiting = try library.volume("Moon Tide/Volume 2")
        try await library.put(.paused, on: waiting)

        let startedBefore = library.transport.started.count

        try environment.enqueueOPDSPublicationDownload(list.books[2], source: source, from: list)
        await environment.downloadManager.waitForPendingCommits()

        #expect(library.transport.started.count == startedBefore + 1)
        #expect(try library.volumes().keys.sorted() == (1...3).map { "Moon Tide/Volume \($0)" })
        #expect(try library.volume("Moon Tide/Volume 2").editions.first?.remoteURL?.host == library.newServer.host)
        let record = try environment.downloadStore.fetchAll().first { $0.volumeID == waiting.id }
        #expect(record?.remoteURL?.host == library.newServer.host)
    }

    @Test("Such a download still gives a new series the title that its list has")
    func seriesOfADownloadFromAnOutdatedList() async throws {
        let library = try await MovingLibrary()
        library.serveList(Self.books)
        let (source, list) = (library.source, try await library.listOfSeries())
        try await library.edit(baseURL: library.newServer.url("/opds"))

        try library.environment.enqueueOPDSPublicationDownload(list.books[0], source: source, from: list)

        #expect(try library.volumes().keys.sorted() == ["Moon Tide/Volume 1"])
    }

    @Test("A full read takes away a book of the list that it does not find, unless it is in use")
    func fullReadOfACopy() async throws {
        let library = try await MovingLibrary()
        let books = (1...4).map { Book($0, "Volume \($0)", series: "Moon Tide", identifier: "book-\($0)") }
        library.server.serve([books[0]])
        library.serveList(books)
        try await library.take(books[0], from: try await library.listOfSeries())
        library.environment.activeReaderSession = nil
        #expect(try library.allVolumes().count == 4)
        try library.read("Moon Tide/Volume 3", page: 2)
        try await library.download("Moon Tide/Volume 4")

        // A book goes when it is missed twice.
        for _ in 1...2 { try await library.refresh() }

        #expect(try library.volumes().keys.sorted() == [1, 3, 4].map { "Moon Tide/Volume \($0)" })
        #expect(library.environment.series.map(\.volumeCount) == [3])
        #expect(try library.contents()["Moon Tide/Volume 4"] == Content(hasFile: true))
    }

    @Test("A search looks anew when the entry of a single book goes, and stands when books only come", arguments: [
        false, true,
    ])
    func resultsOfASearch(isSavedAlone: Bool) async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.server.serve([Self.books[0]])
        library.serveList(Self.books)
        if isSavedAlone { try await library.take(Self.books[0], from: nil) }
        library.environment.librarySearchText = "volume"
        let shown = library.environment.librarySearchRequest

        try await library.take(Self.books[0], from: try await library.listOfSeries())

        #expect(library.environment.librarySearchRequest != shown)
        #expect(library.environment.librarySearchRequest.canHoldResults(of: shown) == !isSavedAlone)
    }

    @Test("From a mixed list a live source's book stays where it is, whatever series it names there", arguments: [
        false, true,
    ])
    func mixedListMovesNothing(isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.server.serve([Self.books[0]])
        try await library.take(Self.books[0], from: nil)
        let seriesID = try library.volume("Volume 1").seriesID
        let renamed = Book(1, "First", series: "Night Ferry", identifier: "book-1")
        library.server.serve([renamed])
        try await library.take(renamed, from: nil, isDownload: isDownload)
        #expect(try library.volumes().mapValues(\.seriesID) == ["First": seriesID])
        #expect(library.environment.series.map(\.title) == ["First"])
    }

    /// Some servers write "{series} {number}: {title}" there.
    @Test("From a mixed list a live source's book keeps its title and its place in its series", arguments: [
        "Moon Tide 2: Chapter 2", "Moon Tide Vol. 9 - Chapter 2",
    ], [false, true])
    func mixedListKeepsTheOrder(title: String, isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        let books = (1...3).map { Book($0, "Chapter \($0)", identifier: "book-\($0)") }
        library.serveList(books)
        try await library.take(books[0], from: try await library.listOfSeries())
        let mixed = Book(2, title, identifier: "book-2")
        library.server.serve([mixed])

        try await library.take(mixed, from: nil, isDownload: isDownload)

        #expect(try library.volumes().keys.sorted() == (1...3).map { "Moon Tide/Chapter \($0)" })
        #expect(library.next(after: try library.volume("Moon Tide/Chapter 2")) == "Chapter 3")
        #expect(library.next(after: try library.volume("Moon Tide/Chapter 1")) == "Chapter 2")
    }

    @Test("A book that was saved alone has the title and number of its series' list once it is opened from there", arguments: [
        false, true,
    ])
    func numberFromAMixedList(isRenamedBefore: Bool) async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        let mixed = Book(5, "Tin Harbour Vol. 2 - Issue 5", identifier: "book-5")
        library.server.serve([mixed])
        try await library.take(mixed, from: nil)
        #expect(try library.volume("Tin Harbour Vol. 2 - Issue 5").volumeNumber == 2)
        let books = (4...6).map { Book($0, "Issue \($0)", identifier: "book-\($0)") }
        if isRenamedBefore {
            library.server.serve(books)
            try await library.take(books[1], from: nil)
            #expect(try library.volumes().keys.sorted() == ["Issue 5"])
        }
        library.serveList(books)

        try await library.take(books[1], from: try await library.listOfSeries())

        #expect(try library.volume("Moon Tide/Issue 5").volumeNumber == nil)
        #expect(library.next(after: try library.volume("Moon Tide/Issue 4")) == "Issue 5")
        #expect(library.next(after: try library.volume("Moon Tide/Issue 5")) == "Issue 6")
    }

    @Test("After a new address, a book of a series that is opened from a mixed list opens from Continue Reading too")
    func mixedListAfterANewAddress() async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        try await library.browseLive()
        library.serveList(Self.books)
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        environment.activeReaderSession = nil
        library.read(try library.volume("Moon Tide/Volume 1"), page: 5)
        try await library.edit(baseURL: library.newServer.url("/opds"))
        let mixed = Book(1, "Moon Tide 1: Volume 1", identifier: "book-1")
        library.newServer.serve([mixed])

        try await library.take(mixed, from: nil)
        environment.activeReaderSession = nil

        let volume = try #require(environment.continueReading.first)
        #expect(volume.title == "Volume 1")
        #expect(volume.progress?.pageIndex == 5)
        #expect(volume.coverURL?.host == library.newServer.host)
        environment.openReader(volume: volume)
        let edition = try #require(environment.activeReaderSession?.editions.first)
        #expect(edition.remoteURL?.host == library.newServer.host)
        #expect(edition.streamMetadata?.readingOrder.map(\.url.host) == [library.newServer.host])
    }

    @Test("A download that is under way goes on and ends in the series", arguments: [false, true])
    func downloadUnderWay(isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.server.serve(Self.books)
        library.serveList(Self.books)
        try await library.take(Self.books[0], from: nil, isDownload: true)
        let id = try #require(library.transport.started.first).id

        try await library.take(Self.books[0], from: try await library.listOfSeries(), isDownload: isDownload)
        #expect(library.transport.started.map(\.id) == [id])
        library.transport.finish(id, with: try library.makeCBZ())
        await library.environment.downloadManager.waitForPendingCommits()
        library.environment.reloadFromStore()

        #expect(library.environment.series.map(\.title) == ["Moon Tide"])
        #expect(try library.contents()["Moon Tide/Volume 1"] == Content(hasFile: true))
    }

    @Test(
        "After a new address, a book opened from the server opens from Continue Reading too",
        arguments: [false, true], [false, true]
    )
    func afterANewAddress(isFromItsSeries: Bool, isEPUB: Bool) async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        let books = (1...2).map { Book($0, "Volume \($0)", isEPUB: isEPUB, identifier: "book-\($0)") }
        try await library.browseLive()
        library.serveList(books)
        try await library.take(books[0], from: try await library.listOfSeries())
        environment.activeReaderSession = nil
        library.read(try library.volume("Moon Tide/Volume 1"), page: 5)
        let before = try library.volumes().mapValues(\.id)

        try await library.edit(baseURL: library.newServer.url("/opds"))
        library.newServer.serve(books)
        library.serveList(books, on: library.newServer)
        #expect(environment.continueReading.first?.editions.first?.remoteURL?.host == library.server.host)
        try await library.take(books[0], from: isFromItsSeries ? try await library.listOfSeries() : nil)
        #expect(environment.activeReaderSession?.volume.id == before["Moon Tide/Volume 1"])
        environment.activeReaderSession = nil

        #expect(try library.volumes().mapValues(\.id) == before)
        let volume = try #require(environment.continueReading.first)
        let edition = try #require(volume.editions.first)
        #expect(environment.continueReading.count == 1)
        #expect(volume.progress?.pageIndex == 5)
        #expect(edition.remoteURL?.host == library.newServer.host)
        #expect(edition.streamMetadata?.readingOrder.map(\.url.host) == [library.newServer.host])
        #expect(volume.coverURL?.host == library.newServer.host)
        #expect(environment.series.first?.coverURL?.host == library.newServer.host)
        // The other has its old address until it is in a list as well.
        #expect(try library.volume("Moon Tide/Volume 2").editions.first?.remoteURL?.host
            == (isFromItsSeries ? library.newServer : library.server).host)
    }

    @Test("A download that waits is fetched from the address that the list has, also on a later page", arguments: [
        false, true,
    ])
    func addressOfAWaitingDownload(isOnALaterPage: Bool) async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.serveList(Self.books)
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        let volume = try library.volume("Moon Tide/Volume 2")
        try await library.put(.paused, on: volume)
        try await library.edit(baseURL: library.newServer.url("/opds"))
        if isOnALaterPage {
            library.servePages(Self.books.map { [$0.entry(below: "")] }, on: library.newServer)
        } else {
            library.serveList(Self.books, on: library.newServer)
        }

        try await library.take(Self.books[0], from: try await library.listOfSeries())

        try await eventually("The download keeps its address") {
            try library.environment.downloadStore.fetchAll().map(\.remoteURL?.host) == [library.newServer.host]
        }
        #expect(try library.environment.downloadStore.fetchAll().map(\.volumeID) == [volume.id])
    }

    @Test("A list that cannot be saved leaves nothing behind, and its book opens all the same", arguments: [false, true])
    func failedSave(isLive: Bool) async throws {
        let library = try await MovingLibrary()
        if isLive { try await library.browseLive() }
        library.serveList(Self.books)
        try library.execute("""
        CREATE TRIGGER no BEFORE INSERT ON volumes WHEN NEW.title = 'Volume 3' BEGIN SELECT RAISE(ABORT, 'no'); END
        """)
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        #expect(library.environment.activeReaderSession?.volume.title == "Volume 1")
        #expect(library.environment.lastErrorMessage?.isEmpty == false)
        #expect(try library.rows() == [])
    }

    // MARK: The rest of the list

    @Test("The reader does not wait, and the next volume is offered when it is on a later page of the list", arguments: [
        false, true,
    ], [false, true])
    func laterPages(isLive: Bool, isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        if isLive { try await library.browseLive() }
        let unopenable = #"{"metadata":{"identifier":"none","title":"Volume 9"},"links":[]}"#
        let another = Book(8, "Volume 8", series: "Night Ferry", identifier: "book-8")
        library.servePages([
            [Self.books[0].entry(below: "")], [another.entry(below: ""), Self.books[1].entry(below: ""), unopenable],
            [],
        ])
        library.server["/list/3"] = .feed("""
        {"metadata":{"title":"Feed"},"links":[],
         "groups":[{"metadata":{"title":"More"},"publications":[\(Self.books[2].entry(below: ""))]}]}
        """)
        let gate = library.server.hold("/list/2")
        defer { gate.open() }

        try await library.take(Self.books[0], from: try await library.listOfSeries(), isDownload: isDownload)
        await gate.reached()

        let volume = if isDownload {
            try library.volume("Moon Tide/Volume 1")
        } else {
            try #require(environment.activeReaderSession).volume
        }
        #expect(library.transport.started.count == (isDownload ? 1 : 0))
        #expect(library.next(after: volume) == nil)
        // The reader looks for the next volume again when this changes.
        let version = environment.dataVersion
        gate.open()
        await environment.seriesListsAreRead()

        #expect(library.next(after: volume) == "Volume 2")
        #expect(environment.dataVersion == version + 2)
        #expect(try library.volumes().keys.sorted() == (1...3).map { "Moon Tide/Volume \($0)" })
        #expect(environment.series.map(\.volumeCount) == [3])
        let signIns = library.server.requests.filter { $0.url?.path.hasPrefix("/list") == true }
            .map { $0.value(forHTTPHeaderField: "Authorization") }
        #expect(signIns.count == 3)
        #expect(signIns.allSatisfy { $0 != nil && $0 == signIns.first })
        #expect(environment.lastErrorMessage == nil)
    }

    /// The first further page brings nothing new, so that it is the next one that Library is reloaded after.
    @Test("The next volume is offered as soon as its page is read, and a long list reloads Library twice")
    func reloadsOfALongList() async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        let books = (1...6).map { Book($0, "Volume \($0)", identifier: "book-\($0)") }
        library.servePages(([books[0]] + books).map { [$0.entry(below: "")] })
        let gate = library.server.hold("/list/4")
        defer { gate.open() }
        try await library.take(books[0], from: try await library.listOfSeries())
        let volume = try #require(environment.activeReaderSession).volume
        let version = environment.dataVersion

        await gate.reached()
        #expect(library.next(after: volume) == "Volume 2")
        #expect(environment.dataVersion == version + 1)
        #expect(environment.series.map(\.volumeCount) == [2])
        gate.open()
        await environment.seriesListsAreRead()

        #expect(library.pagesAskedFor().count == 7)
        #expect(environment.dataVersion == version + 2)
        #expect(environment.series.map(\.volumeCount) == [6])
    }

    @Test("Library is reloaded once when only one further page brings something, and not at all when none does", arguments: [
        false, true,
    ])
    func reloadsOfAListWithLittleNew(hasNewBook: Bool) async throws {
        let library = try await MovingLibrary()
        library.servePages([
            [Self.books[0].entry(below: "")], [(hasNewBook ? Self.books[1] : Self.books[0]).entry(below: "")],
            [Self.books[0].entry(below: "")],
        ])
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        let version = library.environment.dataVersion
        await library.environment.seriesListsAreRead()
        #expect(library.pagesAskedFor() == ["/list", "/list/2", "/list/3"])
        #expect(library.environment.dataVersion == version + (hasNewBook ? 1 : 0))
    }

    @Test("An EPUB's list is read on too")
    func laterPageOfAnEPUB() async throws {
        let library = try await MovingLibrary()
        let books = (1...2).map { Book($0, "Volume \($0)", isEPUB: true, identifier: "book-\($0)") }
        library.servePages(books.map { [$0.entry(below: "")] })
        try await library.take(books[0], from: try await library.listOfSeries())
        await library.environment.seriesListsAreRead()
        #expect(library.next(after: try #require(library.environment.activeReaderSession).volume) == "Volume 2")
    }

    @Test("It stops after 20 pages")
    func mostPages() async throws {
        let library = try await MovingLibrary()
        let books = (1...30).map { Book($0, "Volume \($0)", identifier: "book-\($0)") }
        library.servePages(books.map { [$0.entry(below: "")] })
        try await library.take(books[0], from: try await library.listOfSeries())
        await library.environment.seriesListsAreRead()
        #expect(library.pagesAskedFor() == ["/list"] + (2...21).map { "/list/\($0)" })
        #expect(try library.allVolumes().count == 21)
    }

    @Test("It stops where the pages lead back to an earlier one", arguments: ["/list/", "/list/2", "/list/3#top", "/list/4"])
    func pagesInACircle(next: String) async throws {
        let library = try await MovingLibrary()
        let books = (1...4).map { Book($0, "Volume \($0)", identifier: "book-\($0)") }
        library.servePages(books.map { [$0.entry(below: "")] }, next: next)
        // The second page is on screen too.
        let page = try library.pageOfSeries()
        await page.loadIfNeeded()
        await page.loadMore()
        let list = try #require(page.seriesList)
        try await library.take(books[0], from: list)
        await library.environment.seriesListsAreRead()
        #expect(library.pagesAskedFor() == ["/list", "/list/2", "/list/3", "/list/4"])
        #expect(try library.allVolumes().count == 4)
    }

    enum Failure: CaseIterable { case answer, connection, content, save }

    @Test("A page that fails ends it without a word, and the pages before it are saved", arguments: Failure.allCases, [
        false, true,
    ])
    func failingPage(_ failure: Failure, isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        let books = (1...4).map { Book($0, "Volume \($0)", identifier: "book-\($0)") }
        library.servePages(books.map { [$0.entry(below: "")] })
        switch failure {
        case .answer: library.server["/list/3"] = .status(500)
        case .connection: library.server["/list/3"] = .failure(.notConnectedToInternet)
        case .content: library.server["/list/3"] = .feed("no feed")
        case .save:
            try library.execute("""
            CREATE TRIGGER no BEFORE INSERT ON volumes WHEN NEW.title = 'Volume 3' BEGIN SELECT RAISE(ABORT, 'no'); END
            """)
        }
        try await library.take(books[0], from: try await library.listOfSeries(), isDownload: isDownload)
        await library.environment.seriesListsAreRead()
        // An open reader holds a message back, so only the download proves that there is none.
        #expect(library.environment.lastErrorMessage == nil)
        #expect(library.environment.activeReaderSession?.volume.title == (isDownload ? nil : "Volume 1"))
        #expect(try library.volumes().keys.sorted() == ["Moon Tide/Volume 1", "Moon Tide/Volume 2"])
        #expect(library.environment.series.map(\.volumeCount) == [2])
        #expect(library.pagesAskedFor() == ["/list", "/list/2", "/list/3"])
    }

    @Test("A waiting download that cannot be moved after a later page ends nothing, and nothing is said")
    func waitingDownloadThatCannotBeMoved() async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        try await library.browseLive()
        library.serveList(Self.books)
        try await library.take(Self.books[1], from: try await library.listOfSeries())
        environment.activeReaderSession = nil
        let waiting = try library.volume("Moon Tide/Volume 2")
        try await library.put(.paused, on: waiting)
        try await library.edit(baseURL: library.newServer.url("/opds"))
        library.servePages(Self.books.map { [$0.entry(below: "")] }, on: library.newServer)
        let isTried = AppUITestBox(false)
        try await environment.database.dbQueue.write { db in
            db.add(function: DatabaseFunction("refuse", argumentCount: 0) { _ in
                isTried.set(true)
                throw DatabaseError(message: "no")
            })
            try db.execute(sql: """
            CREATE TRIGGER no BEFORE UPDATE OF remoteURL ON downloads
            WHEN OLD.volumeID = '\(waiting.id)' BEGIN SELECT refuse(); END
            """)
        }

        let gate = library.newServer.hold("/list/3")
        defer { gate.open() }

        // An open reader would hold a message back.
        try await library.take(Self.books[0], from: try await library.listOfSeries(), isDownload: true)
        await gate.reached()
        try await eventually("The download is not moved") { isTried.get() }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        await environment.seriesListsAreRead()

        #expect(environment.lastErrorMessage == nil)
        #expect(library.newServer.requests.compactMap { $0.url?.path }.filter { $0.hasPrefix("/list") }
            == ["/list", "/list/2", "/list/3"])
        #expect(try library.volumes().values.allSatisfy {
            $0.editions.first?.remoteURL?.host == library.newServer.host
        })
    }

    @Test("The rest of the list of a book that could not be saved is not asked for")
    func bookThatCouldNotBeSaved() async throws {
        let library = try await MovingLibrary()
        library.servePages(Self.books.map { [$0.entry(below: "")] })
        try library.execute("""
        CREATE TRIGGER no BEFORE INSERT ON volumes WHEN NEW.title = 'Volume 1' BEGIN SELECT RAISE(ABORT, 'no'); END
        """)
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        await library.environment.seriesListsAreRead()
        #expect(library.pagesAskedFor() == ["/list"])
        #expect(try library.rows() == [])
    }

    enum Change: CaseIterable { case address, name, toLive, toCopy, deletion }

    @Test("After an edit, a switch or a deletion nothing more is asked or saved", arguments: Change.allCases, [
        false, true,
    ])
    func changeMeanwhile(_ change: Change, isBeforeTheFirstRequest: Bool) async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        if change == .toCopy { try await library.browseLive() }
        library.servePages(Self.books.map { [$0.entry(below: "")] })
        let list = try await library.listOfSeries()
        let gate = library.server.hold("/list/2")
        defer { gate.open() }
        try await library.take(Self.books[0], from: list)
        if !isBeforeTheFirstRequest { await gate.reached() }

        switch change {
        case .address: try await library.edit(baseURL: library.newServer.url("/opds"))
        case .name:
            _ = try await environment.saveSource(
                existingID: library.source.id, kind: .opds, name: "Another", baseURL: library.source.baseURL,
                sourceCredentials: nil, replaceCredentials: false
            )
        case .toLive: try await library.browseLive()
        case .toCopy: try await library.edit(baseURL: library.source.baseURL, browsesLive: false)
        case .deletion: try environment.deleteSource(library.source)
        }
        gate.open()
        await environment.seriesListsAreRead()

        #expect(!library.pagesAskedFor().contains("/list/3"))
        // Only the deletion comes at once. An edit lets the request begin before it.
        if isBeforeTheFirstRequest, change == .deletion { #expect(library.pagesAskedFor() == ["/list"]) }
        #expect(try library.volumes().keys.sorted() == (change == .deletion ? [] : ["Moon Tide/Volume 1"]))
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("An edit ends the request that is under way")
    func requestAtAnEdit() async throws {
        let library = try await MovingLibrary()
        library.servePages(Self.books.map { [$0.entry(below: "")] })
        let gate = library.server.hold("/list/2")
        defer { gate.open() }
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        await gate.reached()
        try await library.edit(baseURL: library.newServer.url("/opds"))
        try await eventually("The request goes on") {
            library.server.requestsEndedEarly.map(\.url?.path) == ["/list/2"]
        }
        await library.environment.seriesListsAreRead()
        #expect(try library.volumes().keys.sorted() == ["Moon Tide/Volume 1"])
    }

    @Test("A list of the server's old address is not read on", arguments: [false, true])
    func restOfAnOutdatedList(isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        library.servePages(Self.books.map { [$0.entry(below: "")] })
        let (source, list) = (library.source, try await library.listOfSeries())
        try await library.edit(baseURL: library.newServer.url("/opds"))
        if isDownload {
            try library.environment.enqueueOPDSPublicationDownload(list.books[0], source: source, from: list)
        } else {
            try await library.environment.openOPDSPublication(list.books[0], source: source, from: list)
        }
        await library.environment.seriesListsAreRead()
        #expect(library.pagesAskedFor() == ["/list"])
    }

    @Test("A source with a copy that has the book is asked for nothing, and a live one is", arguments: [false, true])
    func copyThatHasTheBook(isLive: Bool) async throws {
        let library = try await MovingLibrary()
        let book = Book(1, "Volume 1", series: "Moon Tide", identifier: "book-1")
        library.server.serve([book])
        try await library.refresh()
        // It stays at the switch, because it is in use.
        try library.read("Moon Tide/Volume 1", page: 2)
        if isLive { try await library.browseLive() }
        library.servePages([book, Self.books[1]].map { [$0.entry(below: "")] })
        try await library.take(book, from: try await library.listOfSeries())
        await library.environment.seriesListsAreRead()
        #expect(library.pagesAskedFor() == (isLive ? ["/list", "/list/2"] : ["/list"]))
    }

    @Test("It ends when a refresh of a copy finds the book meanwhile")
    func bookFoundMeanwhile() async throws {
        let library = try await MovingLibrary()
        let books = (1...3).map { Book($0, "Volume \($0)", series: "Moon Tide", identifier: "book-\($0)") }
        library.server.serve([books[0]])
        library.servePages(books.map { [$0.entry(below: "")] })
        let gate = library.server.hold("/list/2")
        defer { gate.open() }
        try await library.take(books[0], from: try await library.listOfSeries())
        await gate.reached()
        try await library.refresh()
        gate.open()
        await library.environment.seriesListsAreRead()
        #expect(library.pagesAskedFor() == ["/list", "/list/2"])
        #expect(try library.volumes().keys.sorted() == ["Moon Tide/Volume 1"])
    }

    /// Two books that are saved alone in a copy have entries of their own, and the others go into one series all the same.
    @Test("One at a time for each series, and a later opening reads the list again", arguments: [false, true])
    func oneAtATime(areSavedAlone: Bool) async throws {
        let library = try await MovingLibrary()
        if areSavedAlone {
            library.server.serve(Self.books)
            for book in Self.books.prefix(2) { try await library.take(book, from: nil) }
        }
        library.servePages([Array(Self.books.prefix(2)), [Self.books[2]]].map { $0.map { $0.entry(below: "") } })
        let list = try await library.listOfSeries()
        let gate = library.server.hold("/list/2")
        defer { gate.open() }
        try await library.take(Self.books[0], from: list)
        await gate.reached()
        try await library.take(Self.books[1], from: list)
        #expect(library.environment.seriesListReadings.count == 1)
        gate.open()
        await library.environment.seriesListsAreRead()
        #expect(library.pagesAskedFor() == ["/list", "/list/2"])
        #expect(try library.volumes().keys.contains("Moon Tide/Volume 3"))

        try await library.take(Self.books[0], from: list)
        await library.environment.seriesListsAreRead()
        #expect(library.pagesAskedFor() == ["/list", "/list/2", "/list/2"])
    }

    @Test("A live source's book of a later page that was saved alone moves into the series, and its entry goes")
    func bookSavedAloneOnALaterPage() async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.server.serve(Self.books)
        try await library.take(Self.books[1], from: nil)
        try library.read("Volume 2", page: 4)
        library.servePages(Self.books.map { [$0.entry(below: "")] })
        library.environment.librarySearchText = "volume"
        let shown = library.environment.librarySearchRequest
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        await library.environment.seriesListsAreRead()
        #expect(try library.contents()["Moon Tide/Volume 2"] == Content(page: 4))
        #expect(library.environment.series.map(\.title) == ["Moon Tide"])
        #expect(!library.environment.librarySearchRequest.canHoldResults(of: shown))
    }

    /// The reader goes on with the series that the book had when it was opened.
    @Test("A book that moves into its series while it is open is counted there when it has been read", arguments: [
        false, true,
    ])
    func bookThatMovesWhileItIsOpen(goesOnToTheNext: Bool) async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        try await library.browseLive()
        library.server.serve(Self.books)
        try await library.take(Self.books[1], from: nil)
        library.servePages(Self.books.map { [$0.entry(below: "")] })
        let gate = library.server.hold("/list/2")
        defer { gate.open() }
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        await gate.reached()
        try await library.take(Self.books[1], from: nil)
        let open = try #require(environment.activeReaderSession).volume
        gate.open()
        await environment.seriesListsAreRead()
        try #require(try library.volume("Moon Tide/Volume 2").id == open.id)
        #expect(open.seriesID != (try library.volume("Moon Tide/Volume 2").seriesID))
        #expect(environment.series.map(\.unreadCount) == [3])

        if goesOnToTheNext {
            environment.completeVolumeForHandoff(
                volume: open, editionKey: "default", mediaKind: .comic, totalPages: 10, finalChapterIndex: nil
            )
        } else {
            // As the reader saves a turn.
            environment.saveProgress(
                ReadingProgress(
                    volumeID: open.id, editionKey: "default", pageIndex: 9, totalPages: 10, isCompleted: true
                ),
                sourceID: open.sourceID, seriesID: open.seriesID, refreshUI: false
            )
            environment.finishReaderSession(of: open)
            #expect(environment.activeReaderSession == nil)
        }

        #expect(environment.series.map(\.title) == ["Moon Tide"])
        #expect(environment.series.map(\.unreadCount) == [2])
    }

    @Test("The series keeps the cover that an earlier page has given it")
    func coverFromALaterPage() async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.serveList(Array(Self.books.prefix(2)))
        try await library.take(Self.books[1], from: try await library.listOfSeries())
        #expect(library.environment.series.map(\.coverURL?.host) == [library.server.host])
        try await library.edit(baseURL: library.newServer.url("/opds"))
        // The series has the cover of the second book, which is at another address now. Library is reloaded after the
        // page before it.
        let order = [Self.books[0], Self.books[2], Self.books[1], Book(4, "Volume 4", identifier: "book-4")]
        library.servePages(order.map { [$0.entry(below: "")] }, on: library.newServer)
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        await library.environment.seriesListsAreRead()
        #expect(try library.allVolumes().count == 4)
        #expect(library.environment.series.map(\.coverURL?.host) == [library.newServer.host])
    }
}

extension MovingLibrary {
    fileprivate static let moonTide = OPDSSeriesContext(id: "moon", title: "Moon Tide", coverURL: nil)

    fileprivate func browseLive() async throws {
        try await edit(baseURL: source.baseURL, browsesLive: true)
    }

    /// The list of a series that its books do not name.
    fileprivate func serveList(_ books: [Book], on server: CatalogServer? = nil) {
        (server ?? self.server)["/list"] = .feed(CatalogServer.feed(volumes: books.map { $0.entry(below: "") }))
    }

    /// The list of a series in pages with these entries: "/list", "/list/2" and so on. The last leads to `next`.
    fileprivate func servePages(_ pages: [[String]], next: String? = nil, on server: CatalogServer? = nil) {
        for (index, entries) in pages.enumerated() {
            let isLast = index == pages.count - 1
            (server ?? self.server)[index == 0 ? "/list" : "/list/\(index + 1)"] = .feed(
                CatalogServer.feed(volumes: entries, next: isLast ? next : "/list/\(index + 2)")
            )
        }
    }

    /// The pages of that list that the first server was asked for.
    fileprivate func pagesAskedFor() -> [String] {
        server.requests.compactMap { $0.url?.path }.filter { $0.hasPrefix("/list") }
    }

    /// The page at "/list", or one whose books are of no series.
    fileprivate func pageOfSeries(_ series: OPDSSeriesContext = moonTide, isOfSeries: Bool = true) throws -> OPDSFeedPage {
        let url = try #require(URL(string: "/list", relativeTo: source.baseURL)).absoluteURL
        return OPDSFeedPage(
            environment: environment, source: source, url: url, series: isOfSeries ? series : nil, isRoot: false
        )
    }

    fileprivate func listOfSeries(
        id: String = "moon", title: String = "Moon Tide", cover: URL? = nil
    ) async throws -> OPDSSeriesList {
        let page = try pageOfSeries(OPDSSeriesContext(id: id, title: title, coverURL: cover))
        await page.loadIfNeeded()
        return try #require(page.seriesList)
    }

    /// Opens or downloads a book as the catalog browser does, from a list or else from the first feed. `origin` is the
    /// list that has the book, if `list` does not.
    fileprivate func take(
        _ book: Book, from list: OPDSSeriesList?, in origin: OPDSSeriesList? = nil, isDownload: Bool = false
    ) async throws {
        let publication = if let books = (origin ?? list)?.books {
            try #require(books.first { $0.title == book.title })
        } else {
            try await publication(of: book, from: server)
        }
        if isDownload {
            try environment.enqueueOPDSPublicationDownload(publication, source: source, from: list)
        } else {
            try await environment.openOPDSPublication(publication, source: source, from: list)
        }
    }

    fileprivate func next(after volume: Volume) -> String? {
        environment.nextVolumeResolution(after: volume, activeEditionKey: "default", activeMediaKind: volume.mediaKind)?
            .nextVolume.title
    }
}
