import CoreModels
import Foundation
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
        let books = try await library.listOfSeries().books
        for cover in ["old", "new"].map({ library.server.url("/covers/\($0)") }) {
            let list = OPDSSeriesList(
                series: OPDSSeriesContext(id: "moon", title: "Moon Tide", coverURL: cover), books: books, nextPage: nil
            )
            try await library.take(Self.books[0], from: list)
            library.environment.reloadFromStore()
            #expect(library.environment.series.map(\.coverURL) == [cover])
        }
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

    @Test("A download that waits is fetched from the address that the list has")
    func addressOfAWaitingDownload() async throws {
        let library = try await MovingLibrary()
        try await library.browseLive()
        library.serveList(Self.books)
        try await library.take(Self.books[0], from: try await library.listOfSeries())
        let volume = try library.volume("Moon Tide/Volume 2")
        try await library.put(.paused, on: volume)
        try await library.edit(baseURL: library.newServer.url("/opds"))
        library.serveList(Self.books, on: library.newServer)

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

    /// The page at "/list", or one whose books are of no series.
    fileprivate func pageOfSeries(_ series: OPDSSeriesContext = moonTide, isOfSeries: Bool = true) throws -> OPDSFeedPage {
        let url = try #require(URL(string: "/list", relativeTo: source.baseURL)).absoluteURL
        return OPDSFeedPage(
            environment: environment, source: source, url: url, series: isOfSeries ? series : nil, isRoot: false
        )
    }

    fileprivate func listOfSeries() async throws -> OPDSSeriesList {
        let page = try pageOfSeries()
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
