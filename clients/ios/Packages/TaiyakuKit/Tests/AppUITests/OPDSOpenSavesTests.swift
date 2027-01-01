import CoreModels
import Foundation
import OPDSClient
import Storage
import Testing
@testable import AppUI

/// What the library has of an OPDS book after a person opened it from a feed.
@MainActor
struct OPDSOpenSavesTests {
    @Test("An opened book and its series are in the library, and in Continue Reading once it has a place", arguments: [
        false, true,
    ], ["Moon Tide", nil])
    func openedBookIsSaved(isEPUB: Bool, series: String?) async throws {
        let library = try await MovingLibrary()
        let book = Book(1, "Volume 1", series: series, author: "Aoki", isEPUB: isEPUB)
        library.server.serve([book])
        try await library.open(book, from: library.server)

        let session = try #require(library.environment.activeReaderSession)
        let saved = try library.volume(book.name)
        #expect(saved.id == session.volume.id)
        #expect(saved.seriesID == session.volume.seriesID)
        #expect(saved.mediaKind == (isEPUB ? .epub : .comic))
        #expect(saved.author == "Aoki")
        #expect(saved.editions.first?.remoteURL?.path == "/files/1.\(isEPUB ? "epub" : "cbz")")
        #expect(library.environment.series.map(\.title) == [series ?? "Volume 1"])
        #expect(library.environment.series.map(\.itemKind) == [series == nil ? .book : .series])
        #expect(library.environment.series.map(\.unreadCount) == [1])

        library.read(session.volume, page: 3)
        #expect(library.environment.continueReading.map(\.id) == [session.volume.id])
        #expect(library.environment.lastErrorMessage == nil)
    }

    @Test("A book of a series page that does not name its series goes under the one that a refresh gives it", arguments: [
        false, true,
    ])
    func bookOfASeriesPageGoesUnderThatSeries(isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        library.serveSeriesPage()
        let link = try #require(try await library.feed(at: "/opds").navigation.first)
        let context = try #require(OPDSSeriesContext(link: link))
        let publications = try await library.feed(at: "/series/s-1").publications
        #expect(publications.map(\.series) == [nil, nil])
        let list = OPDSSeriesList(series: context, books: publications, nextPage: nil)
        for publication in publications {
            if isDownload {
                try library.environment.enqueueOPDSPublicationDownload(publication, source: library.source, from: list)
            } else {
                try await library.environment.openOPDSPublication(publication, source: library.source, from: list)
            }
        }

        let seriesID = OPDSAdapter.seriesID(sourceID: library.source.id, contextID: link.identifier, contextTitle: link.title)
        for _ in 1...2 {
            #expect(Set(try library.volumes().keys) == ["Moon Tide/Volume 1", "Moon Tide/Volume 2"])
            #expect(library.environment.series.map(\.id) == [seriesID])
            #expect(library.environment.series.map(\.volumeCount) == [2])
            #expect(library.environment.series.first?.coverURL?.path == "/covers/s-1")
            try await library.refresh()
        }
    }

    @Test("The series that a book names counts before that of its page, and what only its manifest names does not", arguments: [
        (feed: "Night Ferry", page: "Moon Tide", expected: "Night Ferry/Volume 1"),
        (feed: nil, page: "Moon Tide", expected: "Moon Tide/Volume 1"),
        (feed: nil, page: nil, expected: "Volume 1"),
    ] as [(feed: String?, page: String?, expected: String)])
    func whatNamesTheSeries(feed: String?, page: String?, expected: String) async throws {
        let library = try await MovingLibrary()
        library.serveBookWithManifest(on: page, seriesInFeed: feed, seriesInManifest: "Paper Boats")
        try await library.environment.openOPDSPublication(
            try #require(try await library.feed(at: page == nil ? "/opds" : "/list").publications.first),
            source: library.source, from: page.map {
                OPDSSeriesList(series: OPDSSeriesContext(id: nil, title: $0, coverURL: nil), books: [], nextPage: nil)
            }
        )
        let opened = try #require(library.environment.activeReaderSession).volume
        // The manifest gives another number as well.
        #expect(opened.volumeNumber == 1)
        for _ in 1...2 {
            #expect(Array(try library.volumes().keys) == [expected])
            #expect(try library.allVolumes().map(\.seriesID) == [opened.seriesID])
            #expect(try library.allVolumes().map(\.volumeNumber) == [1])
            try await library.refresh()
            #expect(library.environment.refreshNotices(for: .all).isEmpty)
        }
    }

    @Test("A book that is numbered in its title alone gets the number that a refresh gives it", arguments: [false, true])
    func numberInTheTitle(isDownload: Bool) async throws {
        let library = try await MovingLibrary()
        library.serveSeriesPage(numbers: [10, 2])
        let context = OPDSSeriesContext(id: "s-1", title: "Moon Tide", coverURL: nil)
        // A comic and an EPUB.
        let publications = try await library.feed(at: "/series/s-1").publications
        let list = OPDSSeriesList(series: context, books: publications, nextPage: nil)
        for (publication, number) in zip(publications, [10.0, 2]) {
            if isDownload {
                try library.environment.enqueueOPDSPublicationDownload(publication, source: library.source, from: list)
            } else {
                try await library.environment.openOPDSPublication(publication, source: library.source, from: list)
                #expect(library.environment.activeReaderSession?.volume.volumeNumber == number)
            }
        }
        for _ in 1...2 {
            #expect(try library.allVolumes().map(\.volumeNumber) == [2, 10])
            #expect(try library.allVolumes().map(\.title) == ["Volume 2", "Volume 10"])
            try await library.refresh()
        }
    }

    @Test("Opening a saved book changes nothing of it, whatever the feed and the page say of it", arguments: [
        false, true,
    ], [nil, "Night Ferry"])
    func openingChangesNoSavedBook(isListedElsewhere: Bool, seriesOfTheSingleBook: String?) async throws {
        let library = try await MovingLibrary()
        let books = [Book(1, "Volume 1", series: "Moon Tide", author: "Aoki"), Book(2, "Single", author: "Baba")]
        library.server.serve(books)
        try await library.refresh()
        try await library.put(.completed(localPath: "", byteSize: 1), on: try library.volume("Moon Tide/Volume 1"))
        try await library.put(.paused, on: try library.volume("Single"))
        var server = library.server
        if isListedElsewhere {
            // The volumes keep the IDs that they got at the first address.
            server = try await library.moveServer()
            server.serve(books)
            try await library.refresh()
        }
        try library.read("Moon Tide/Volume 1", page: 9, isCompleted: true)
        let volumes = try library.volumes()
        let series = library.environment.series
        let rows = try library.rows()

        let changed = [
            Book(1, "First", series: "Night Ferry", author: "Chiba"),
            Book(2, "Second", series: seriesOfTheSingleBook, author: "Chiba"),
        ]
        server.serve(changed)
        let context = OPDSSeriesContext(id: "s-9", title: "Paper Boats", coverURL: nil)
        for (book, name) in zip(changed, ["Moon Tide/Volume 1", "Single"]) {
            try await library.environment.openOPDSPublication(
                try await library.publication(of: book, from: server), source: library.source,
                from: OPDSSeriesList(series: context, books: [], nextPage: nil)
            )
            #expect(library.environment.activeReaderSession?.volume.id == volumes[name]?.id)
            #expect(library.environment.activeReaderSession?.volume.seriesID == volumes[name]?.seriesID)
        }
        library.environment.reloadFromStore()
        #expect(try library.volumes() == volumes)
        #expect(library.environment.series == series)
        #expect(try library.rows() == rows)
    }

    @Test("A new book of a saved series is a hit of its own until the library has it, and joins the series", arguments: [
        nil, "s-1",
    ], [false, true])
    func newBookOfASavedSeriesJoinsIt(seriesIdentifier: String?, isOpened: Bool) async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        let books = (1...12).map {
            Book($0, "Volume \($0)", series: "Moon Tide", seriesIdentifier: seriesIdentifier, author: "Aoki")
        }
        library.server.serve(Array(books.dropLast()))
        try await library.refresh()
        try library.read("Moon Tide/Volume 1", page: 9, isCompleted: true)
        let volumes = try library.volumes()
        let series = try #require(environment.series.first)
        library.server.serve(books)
        let publication = try await library.publication(of: books[11], from: library.server)
        func placed() async throws -> (savedIDs: [String], unsaved: [ServerHit]) {
            let store = environment.catalogStore
            let lookup = try LibrarySearchLookup(scope: .all, sources: environment.sources, libraries: [], catalog: store)
            let answer = try await OPDSSearchAnswer(hits: [.book(publication)], sourceID: library.source.id, catalog: store)
            return try #require(lookup).place(answer, sourceID: library.source.id)
        }
        let hit = try await placed()
        #expect(hit.savedIDs.isEmpty)
        #expect(hit.unsaved.map(\.title) == ["Volume 12"])

        if isOpened {
            try await environment.openOPDSPublication(publication, source: library.source)
            #expect(environment.activeReaderSession?.volume.seriesID == series.id)
        }
        for _ in 1...2 {
            if !isOpened { try await library.refresh() }
            let saved = try await placed()
            #expect(saved.savedIDs == [series.id])
            #expect(saved.unsaved.isEmpty)
            let joined = try #require(environment.series.first)
            #expect(environment.series.count == 1)
            #expect(joined.volumeCount == 12)
            #expect(joined.unreadCount == 11)
            #expect(joined.title == series.title)
            #expect(joined.author == series.author)
            #expect(joined.coverURL == series.coverURL)
            var others = try library.volumes()
            #expect(others.removeValue(forKey: "Moon Tide/Volume 12")?.volumeNumber == 12)
            #expect(others == volumes)
            if isOpened { try await library.refresh() }
        }
    }

    @Test("The page that a book is downloaded from does not move one that is saved by itself")
    func downloadMovesNoBookToTheSeriesOfItsPage() async throws {
        let library = try await MovingLibrary()
        let book = Book(1, "Single")
        library.server.serve([book])
        try await library.open(book, from: library.server)
        let series = library.environment.series
        try library.environment.enqueueOPDSPublicationDownload(
            try await library.publication(of: book, from: library.server), source: library.source,
            from: OPDSSeriesList(
                series: OPDSSeriesContext(id: "s-9", title: "Paper Boats", coverURL: nil), books: [], nextPage: nil
            )
        )
        #expect(Array(try library.volumes().keys) == ["Single"])
        #expect(library.environment.series.map(\.id) == series.map(\.id))
    }

    @Test("What a search shows stands when a book is opened from the server and when the reader closes")
    func openingAndClosingKeepTheResults() async throws {
        let library = try await MovingLibrary()
        let book = Book(1, "Volume 1", series: "Moon Tide")
        library.server.serve([book])
        let environment = library.environment
        environment.librarySearchText = "moon"
        var shown = environment.librarySearchRequest
        func expectNewSearch(_ comment: Comment, sourceLocation: SourceLocation = #_sourceLocation) {
            let next = environment.librarySearchRequest
            #expect(next != shown, comment, sourceLocation: sourceLocation)
            #expect(next.canHoldResults(of: shown), comment, sourceLocation: sourceLocation)
            shown = next
        }

        try await library.open(book, from: library.server)
        expectNewSearch("The book opened")
        environment.finishReaderSession(seriesID: environment.activeReaderSession?.volume.seriesID)
        expectNewSearch("The reader closed")
    }

    /// What happens while the manifest of a book that is being opened is on its way.
    enum Interruption: CaseIterable {
        case cancelled, anotherBookOpens
    }

    @Test("A book whose opening was given up is not saved", arguments: Interruption.allCases)
    func cancelledOpenSavesNothing(interruption: Interruption) async throws {
        let library = try await MovingLibrary()
        library.serveBookWithManifest()
        let publication = try #require(try await library.feed(at: "/list").publications.first)
        let gate = library.server.hold("/books/1/manifest")
        let opening = Task {
            try await library.environment.openOPDSPublication(publication, source: library.source)
        }
        await gate.reached()
        switch interruption {
        case .cancelled:
            opening.cancel()
        case .anotherBookOpens:
            library.environment.openReader(volume: Volume(
                id: "other", sourceID: library.source.id, seriesID: "other", title: "Other", editions: []
            ))
        }
        gate.open()
        _ = await opening.result

        #expect(library.environment.activeReaderSession?.volume.id == (interruption == .cancelled ? nil : "other"))
        #expect(try library.rows() == [])
    }

    @Test("A book is not saved when its source was edited or deleted while it was being opened", arguments: [
        false, true,
    ])
    func aSourceThatChangedMeanwhileGetsNoBook(isDeleted: Bool) async throws {
        let library = try await MovingLibrary()
        library.serveBookWithManifest()
        let publication = try #require(try await library.feed(at: "/list").publications.first)
        let gate = library.server.hold("/books/1/manifest")
        let opening = Task {
            try await library.environment.openOPDSPublication(publication, source: library.source)
        }
        await gate.reached()
        if isDeleted {
            try library.environment.deleteSource(library.source)
        } else {
            try await library.moveServer()
        }
        gate.open()
        _ = await opening.result

        #expect(try library.rows() == [])
        #expect(library.environment.lastErrorMessage == nil)
    }

    @Test("A book that cannot be saved opens all the same, and the failure is shown", arguments: [false, true])
    func failedSaveStillOpens(isEPUB: Bool) async throws {
        let library = try await MovingLibrary()
        let book = Book(1, "Volume 1", isEPUB: isEPUB)
        library.server.serve([book])
        try library.execute("CREATE TRIGGER no BEFORE INSERT ON volumes BEGIN SELECT RAISE(ABORT, 'no'); END")
        try await library.open(book, from: library.server)

        #expect(library.environment.activeReaderSession?.volume.title == "Volume 1")
        #expect(library.environment.lastErrorMessage?.isEmpty == false)
        #expect(try library.rows() == [])
    }

    @Test("A failure to save leaves an alert that is up as it is, and its own comes when the book is closed")
    func failedSaveWaitsForTheOpenAlert() async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        let book = Book(1, "Volume 1")
        library.server.serve([book])
        try library.execute("CREATE TRIGGER no BEFORE INSERT ON volumes BEGIN SELECT RAISE(ABORT, 'no'); END")
        let other = "The refresh failed."
        environment.lastErrorMessage = other
        try await library.open(book, from: library.server)
        #expect(environment.activeReaderSession?.volume.title == "Volume 1")
        #expect(environment.lastErrorMessage == other)

        environment.lastErrorMessage = nil
        environment.finishReaderSession(seriesID: nil)
        environment.didDismissReaderSession()
        let message = try #require(environment.lastErrorMessage)
        #expect(message != other)
    }

    @Test("After the next refresh an opened book is there once, with its place, also when its manifest has another ID", arguments: [
        nil, "manifest-1",
    ])
    func nextRefreshKeepsOneCopy(identifierInManifest: String?) async throws {
        let library = try await MovingLibrary()
        library.serveBookWithManifest(identifierInManifest: identifierInManifest)
        let publication = try #require(try await library.feed(at: "/list").publications.first)
        try await library.environment.openOPDSPublication(publication, source: library.source)
        let opened = try #require(library.environment.activeReaderSession).volume
        // The feed does not say where the file is.
        #expect(try library.allVolumes().first?.editions.first?.remoteURL?.path == "/files/1.cbz")
        library.read(opened, page: 3)

        for _ in 1...3 {
            try await library.refresh()
            #expect(library.environment.refreshNotices(for: .all).isEmpty)
            #expect(try library.allVolumes().map(\.id) == [opened.id])
            #expect(library.environment.series.count == 1)
            #expect(library.environment.continueReading.map(\.id) == [opened.id])
        }
    }

    @Test("What was kept under the ID in a book's manifest is there when the book is opened", arguments: [
        false, true,
    ], [false, true])
    func stateUnderTheManifestIsTakenOver(isSavedBefore: Bool, isCompleted: Bool) async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        library.serveBookWithManifest(identifierInManifest: "manifest-1")
        if isSavedBefore { try await library.refresh() }
        let formerID = library.volumeID("manifest-1")
        library.keep(page: 6, isCompleted: isCompleted, breakpoints: [3], landscapePages: [4], under: formerID)

        for _ in 1...2 {
            try await library.openFirstOfList()
            let session = try #require(environment.activeReaderSession)
            #expect(session.volume.id != formerID)
            #expect(session.initialPage == (isCompleted ? 0 : 6))
            #expect(session.initialRegroupBreakpointsByEdition == ["default": [3]])
            #expect(session.initialLandscapePagesByEdition == ["default": [4]])
            #expect(try library.allVolumes().map(\.progress?.pageIndex) == [6])
            #expect(environment.series.map(\.unreadCount) == [isCompleted ? 0 : 1])
            #expect(environment.continueReading.map(\.id) == (isCompleted ? [] : [session.volume.id]))
            #expect(try library.keepsNothing(under: formerID))
        }
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("What a book has under its own ID stays, and only what it lacks comes from the ID in its manifest", arguments: [
        -1000.0, 1000,
    ])
    func stateOfTheBookItselfStays(ageOfTheOther: Double) async throws {
        let library = try await MovingLibrary()
        let environment = library.environment
        library.serveBookWithManifest(identifierInManifest: "manifest-1")
        try await library.refresh()
        let id = try #require(try library.allVolumes().first).id
        let formerID = library.volumeID("manifest-1")
        library.keep(page: 2, landscapePages: [1], under: id)
        library.keep(
            page: 6, breakpoints: [3], landscapePages: [4], under: formerID, at: Date(timeIntervalSinceNow: -ageOfTheOther)
        )

        try await library.openFirstOfList()
        let session = try #require(environment.activeReaderSession)
        #expect(session.volume.id == id)
        #expect(session.initialPage == 2)
        #expect(session.initialRegroupBreakpointsByEdition == ["default": [3]])
        #expect(session.initialLandscapePagesByEdition == ["default": [1]])
        #expect(try library.keepsNothing(under: formerID))
    }

    /// What else can have the ID that is in the manifest of a book.
    enum OtherOwner: CaseIterable {
        case volume, listedVolume, download
    }

    @Test("What belongs to another book or a download stays there", arguments: OtherOwner.allCases)
    func stateOfAnotherBookStays(owner: OtherOwner) async throws {
        let library = try await MovingLibrary()
        library.serveBookWithManifest(identifierInManifest: "manifest-1")
        let formerID = library.volumeID("manifest-1")
        let otherID = owner == .listedVolume ? library.volumeID("other") : formerID
        if owner == .download {
            try library.execute("""
            INSERT INTO downloads (sourceID, volumeID, editionKey, stateKind, updatedAt)
            VALUES ('\(library.source.id)', '\(formerID)', 'default', 'completed', 0)
            """)
        }
        library.keep(page: 6, breakpoints: [3], landscapePages: [4], under: formerID)
        if owner != .download {
            // A book that was moved on its server keeps its ID and is listed under another.
            let listing = owner == .volume ? library.volumeID("other") : formerID
            let edition = Edition(
                id: "\(listing):default", key: "default", label: "CBZ", pageCount: 10, isDefault: true, volumeID: otherID
            )
            let seriesID = "\(library.source.id):series:other"
            try library.environment.catalogStore.upsertCatalog(
                sourceID: library.source.id,
                series: [Series(id: seriesID, sourceID: library.source.id, title: "Other")],
                volumes: [Volume(
                    id: otherID, sourceID: library.source.id, seriesID: seriesID, title: "Other", editions: [edition]
                )],
                pruneMissing: false
            )
        }

        try await library.openFirstOfList()
        let session = try #require(library.environment.activeReaderSession)
        #expect(session.volume.id != formerID)
        #expect(session.initialPage == 0)
        #expect(session.initialRegroupBreakpointsByEdition.isEmpty)
        #expect(session.initialLandscapePagesByEdition.isEmpty)
        #expect(try library.placeStored(under: formerID) == 6)
    }

    @Test("A book that cannot be saved keeps its place when its manifest has the ID of the feed")
    func placeStaysWithEqualIDs() async throws {
        let library = try await MovingLibrary()
        library.serveBookWithManifest()
        try library.execute("CREATE TRIGGER no BEFORE INSERT ON volumes BEGIN SELECT RAISE(ABORT, 'no'); END")
        try await library.openFirstOfList()
        let id = try #require(library.environment.activeReaderSession).volume.id
        library.keep(page: 6, under: id)

        try await library.openFirstOfList()
        #expect(library.environment.activeReaderSession?.volume.id == id)
        #expect(library.environment.activeReaderSession?.initialPage == 6)
        #expect(try library.placeStored(under: id) == 6)
    }

    @Test("Nothing is taken over when the address of the source changed while the book was being opened")
    func aSourceThatChangedMeanwhileKeepsTheState() async throws {
        let library = try await MovingLibrary()
        library.serveBookWithManifest(identifierInManifest: "manifest-1")
        let formerID = library.volumeID("manifest-1")
        library.keep(page: 6, under: formerID)
        let publication = try #require(try await library.feed(at: "/list").publications.first)
        let gate = library.server.hold("/books/1/manifest")
        let opening = Task {
            try await library.environment.openOPDSPublication(publication, source: library.source)
        }
        await gate.reached()
        try await library.moveServer()
        gate.open()
        try await opening.value

        #expect(library.environment.activeReaderSession?.initialPage == 0)
        #expect(try library.placeStored(under: formerID) == 6)
    }

    @Test("Only a link to one series gives the books behind it a series")
    func seriesOfALink() throws {
        func context(_ path: String, title: String?) throws -> OPDSSeriesContext? {
            let address = try #require(URL(string: "https://catalog.local/opds/v1.2\(path)"))
            let cover = URL(string: "https://catalog.local/cover")
            return OPDSSeriesContext(link: OPDSLink(href: address, title: title, coverURL: cover, identifier: "s-1"))
        }
        let expected = OPDSSeriesContext(id: "s-1", title: "Moon Tide", coverURL: URL(string: "https://catalog.local/cover"))
        #expect(try context("/series/s-1", title: " Moon Tide ") == expected)
        #expect(try context("/series/s-1", title: " ") == nil)
        #expect(try context("/series/s-1", title: nil) == nil)
        #expect(try context("/series/latest", title: "Latest") == nil)
        #expect(try context("/libraries/l-1", title: "Manga") == nil)
        #expect(try context("/collections/c-1", title: "Favorites") == nil)
    }
}

extension MovingLibrary {
    fileprivate func feed(at path: String) async throws -> OPDSFeed {
        let address = try #require(URL(string: "http://\(server.host):25600\(path)"))
        return try await environment.makeOPDSAdapter()
            .detectAndFetchFeed(url: address, authHeader: environment.authHeader(for: source)).feed
    }

    fileprivate func volumeID(_ identifier: String) -> String {
        "\(source.id):vol:\(identifier)"
    }

    fileprivate func openFirstOfList() async throws {
        let publication = try #require(try await feed(at: "/list").publications.first)
        try await environment.openOPDSPublication(publication, source: source)
    }

    /// Stores what a person left in a book, under an ID that the library need not have.
    fileprivate func keep(
        page: Int, isCompleted: Bool = false, breakpoints: Set<Int>? = nil, landscapePages: Set<Int>? = nil,
        under id: String, at date: Date = Date()
    ) {
        #expect(throws: Never.self) {
            try environment.progressStore.saveProgress(ReadingProgress(
                volumeID: id, editionKey: "default", pageIndex: page, totalPages: 10, isCompleted: isCompleted,
                updatedAt: date
            ))
            let layouts = ReaderLayoutStore(database: environment.database)
            if let breakpoints {
                try layouts.saveBreakpoints(breakpoints, volumeID: id, editionKey: "default", updatedAt: date)
            }
            if let landscapePages {
                try layouts.saveLandscapePages(landscapePages, volumeID: id, editionKey: "default", updatedAt: date)
            }
        }
    }

    fileprivate func placeStored(under id: String) throws -> Int? {
        try environment.progressStore.fetchProgress(volumeID: id, editionKey: "default")?.pageIndex
    }

    fileprivate func keepsNothing(under id: String) throws -> Bool {
        try placeStored(under: id) == nil && environment.regroupBreakpoints(forVolumeID: id).isEmpty
            && environment.landscapePages(forVolumeID: id).isEmpty
    }

    /// An OPDS 1.2 catalog with one series, whose books do not say what they are part of.
    fileprivate func serveSeriesPage(numbers: [Int] = [1, 2]) {
        func book(_ number: Int, type: String) -> String {
            """
            <entry><title>Volume \(number)</title><id>b-\(number)</id>
             <link rel="http://opds-spec.org/acquisition" type="\(type)" href="/files/\(number)"/>
             <link rel="http://vaemendis.net/opds-pse/stream" type="image/jpeg" href="/pages/\(number)/{pageNumber}"
              pse:count="10" xmlns:pse="http://vaemendis.net/opds-pse/ns"/></entry>
            """
        }
        server["/opds"] = CatalogServer.atom(["""
            <entry><title>Moon Tide</title><id>s-1</id>
             <link rel="subsection" type="application/atom+xml;profile=opds-catalog" href="/series/s-1"/>
             <link rel="http://opds-spec.org/image" type="image/jpeg" href="/covers/s-1"/></entry>
            """])
        let types = ["application/vnd.comicbook+zip", "application/epub+zip"]
        server["/series/s-1"] = CatalogServer.atom(zip(numbers, types).map(book))
    }

    /// One book, whose pages only its manifest has, in a list with this title or else in the first feed itself.
    fileprivate func serveBookWithManifest(
        on list: String? = "List", seriesInFeed: String? = nil, seriesInManifest: String? = nil,
        identifierInManifest: String? = nil
    ) {
        let series = seriesInFeed.map { #","belongsTo":{"series":{"name":"\#($0)"}}"# } ?? ""
        let entry = """
        {"metadata":{"title":"Volume 1","numberOfPages":10\(series)},
         "links":[{"rel":"self","href":"/books/1/manifest","type":"application/webpub+json"}]}
        """
        let manifest = Book(
            1, "Volume 1", series: seriesInManifest, position: 7, identifier: identifierInManifest
        ).entry(below: "")
        if let list {
            server["/opds"] = .feed(CatalogServer.feed(volumes: [], links: [(list, "/list")]))
        }
        server[list == nil ? "/opds" : "/list"] = .feed(CatalogServer.feed(volumes: [entry]))
        server["/books/1/manifest"] = .page(manifest, type: "application/webpub+json")
    }
}
