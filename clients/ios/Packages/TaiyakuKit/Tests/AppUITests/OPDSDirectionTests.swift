import CoreModels
import Foundation
import GRDB
import Testing
@testable import AppUI
@testable import DownloadEngine
import Storage

/// What becomes of the reading directions that a person chose in an OPDS library while its catalog is refreshed and
/// its server moves.
@MainActor
struct OPDSDirectionTests {
    /// What a feed gives to tell a series by.
    enum SeriesKey: CaseIterable {
        case title, identifier, address, path

        /// Two series of three, the last two of which have the same title when the feed tells them apart otherwise.
        func books(at address: String, below path: String) -> [Book] {
            (0..<3).flatMap { series in
                (1...2).map { number in
                    Book(
                        series * 2 + number, "Volume \(number)",
                        series: self == .title ? ["Alpha", "Beta", "Gamma"][series] : ["Alpha", "Same", "Same"][series],
                        seriesIdentifier: identifier(of: series, at: address, below: path), position: number
                    )
                }
            } + [Book(7, "Single"), Book(8, "Same"), Book(9, "Same")]
        }

        private func identifier(of series: Int, at address: String, below path: String) -> String? {
            switch self {
            case .title: nil
            case .identifier: "series-\(series)"
            case .address: "\(address)/series/\(series)"
            case .path: "\(path)/series/\(series)"
            }
        }
    }

    /// By the numbers of the books. The default is right to left.
    private static let chosen: [Int: ReadingDirection] = [1: .ltr, 2: .ltr, 3: .rtl, 4: .rtl, 7: .ltr, 8: .rtl]

    private static func address(of library: MovingLibrary) throws -> String {
        String(try #require(library.source.baseURL).absoluteString.dropLast("/opds".count))
    }

    private static func choose(_ directions: [Int: ReadingDirection?], in library: MovingLibrary) throws {
        for (number, direction) in directions {
            try library.choose(direction, for: library.book(number))
        }
    }

    // MARK: - A server that moved

    @Test("Each choice stays with its series or title when the server moves, and when it moves back", arguments: Move.allCases, SeriesKey.allCases)
    func serverMoves(move: Move, key: SeriesKey) async throws {
        let library = try await MovingLibrary(move)
        let oldAddress = library.source.baseURL
        library.server.serve(key.books(at: try Self.address(of: library), below: move.oldPath), below: move.oldPath)
        try await library.refresh()
        for number in [1, 3, 7, 8] {
            try library.choose(Self.chosen[number], for: library.book(number))
        }
        try library.environment.directionCoordinator.set(.ltr, for: .localSource, source: library.source)
        #expect(try library.choices() == Self.chosen)

        let server = try await library.moveServer()
        server.serve(key.books(at: try Self.address(of: library), below: move.newPath), below: move.newPath)
        for byItself in [false, false, true] {
            if byItself {
                await library.environment.refreshOnForegroundIfNeeded(now: Date().addingTimeInterval(86_400))
            } else {
                try await library.refresh()
            }
            #expect(try library.choices() == Self.chosen)
            #expect(library.environment.series.count == 6)
        }
        try library.relaunch()
        #expect(try library.choices() == Self.chosen)
        #expect(try library.environment.directionStore.choices(in: .local(sourceID: library.source.id)).count == 5)
        #expect(library.environment.resolveDirection(for: try library.book(9), source: library.source).choice.effective == .ltr)

        // The server keeps the choices of its last place when it moves back.
        try Self.choose([1: nil, 3: .ltr, 5: .rtl, 7: .rtl], in: library)
        try await library.edit(baseURL: oldAddress)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.choices() == [3: .ltr, 4: .ltr, 5: .rtl, 6: .rtl, 7: .rtl, 8: .rtl])
        }
    }

    @Test("After a move no choice is lost or goes astray while lists fail", arguments: SeriesKey.allCases)
    func partialAfterTheMove(key: SeriesKey) async throws {
        let library = try await MovingLibrary(.toALowerPath)
        library.server.serve(key.books(at: try Self.address(of: library), below: ""))
        try await library.refresh()
        try Self.choose([1: .ltr, 3: .rtl, 7: .ltr, 8: .rtl], in: library)

        let server = try await library.moveServer()
        var books = key.books(at: try Self.address(of: library), below: "/komga")
        // A new volume of the first series.
        books.insert(Book(10, "Volume 3", series: "Alpha", seriesIdentifier: books[0].seriesIdentifier), at: 0)
        let chosen = Self.chosen.merging([10: .ltr]) { $1 }
        for count in [2, 4, 6, 9] {
            server.serve(Array(books.prefix(count)), below: "/komga", links: [("More", "/komga/more")])
            try await library.refresh()
            #expect(library.environment.refreshNotices(for: .all).count == 1)
            #expect(try library.choices() == chosen)
        }
        server.serve(books, below: "/komga")
        try await library.refresh()
        #expect(try library.choices() == chosen)
        #expect(library.environment.series.count == 6)
    }

    @Test("A series keeps its choice when its server moves and has only a new book in it", arguments: [
        SeriesKey.address, .path,
    ], [false, true])
    func onlyANewBook(key: SeriesKey, booksHaveIdentifiers: Bool) async throws {
        let library = try await MovingLibrary(.toALowerPath)
        func book(_ number: Int, _ title: String, series: Int? = nil, below path: String) throws -> Book {
            let start = key == .address ? try Self.address(of: library) : path
            return Book(
                number, title, series: series.map { "Series \($0)" }, seriesIdentifier: series.map { "\(start)/series/\($0)" },
                identifier: booksHaveIdentifiers ? "id:/books/\(number)/manifest" : nil
            )
        }
        // How the addresses of series change is told by those of the books, or else by those of other series.
        func other(below path: String) throws -> Book {
            try book(3, "Other", series: booksHaveIdentifiers ? 2 : nil, below: path)
        }
        library.server.serve([try book(1, "Volume 1", series: 1, below: ""), try other(below: "")])
        try await library.refresh()
        try Self.choose([1: .ltr], in: library)
        library.read(try library.book(1), page: 3)

        let server = try await library.moveServer()
        server.serve([try book(2, "Volume 2", series: 1, below: "/komga"), try other(below: "/komga")], below: "/komga")
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.choices() == [1: .ltr, 2: .ltr])
            #expect(library.environment.series.count == 2)
        }
    }

    @Test("A linked server that has some of the books does not keep the series from following the source's own")
    func linkedServerWithTheSameBooks() async throws {
        let library = try await MovingLibrary()
        let linked = CatalogServer()
        func book(_ number: Int, on address: String) -> Book {
            Book(
                number, "Volume 1", series: "Series \(number)", seriesIdentifier: "\(address)/series/\(number)",
                identifier: "id:/books/\(number)/manifest"
            )
        }
        let oldAddress = try Self.address(of: library)
        library.server.serve([book(1, on: oldAddress), book(2, on: oldAddress)])
        try await library.refresh()
        try Self.choose([1: .ltr], in: library)
        let server = try await library.moveServer()
        server.serve([book(1, on: try Self.address(of: library))], links: [("Partner", "http://\(linked.host)/opds")])
        linked.serve([book(2, on: "http://\(linked.host)")])
        try await library.refresh()
        #expect(try library.allVolumes().count == 2)
        #expect(try library.choices() == [1: .ltr])
    }

    @Test("A series whose choice cannot follow it stays as it was, with its books, until the next refresh")
    func choiceCannotBeStored() async throws {
        let library = try await MovingLibrary()
        library.server.serve(SeriesKey.address.books(at: try Self.address(of: library), below: ""))
        try await library.refresh()
        try Self.choose([1: .ltr, 3: .rtl, 7: .ltr, 8: .rtl], in: library)
        let server = try await library.moveServer()
        server.serve(SeriesKey.address.books(at: try Self.address(of: library), below: ""))
        for event in ["INSERT", "UPDATE"] {
            try library.execute(
                "CREATE TRIGGER no\(event) BEFORE \(event) ON direction_clean_choices BEGIN SELECT RAISE(ABORT, 'no'); END"
            )
        }
        await #expect(throws: (any Error).self) { try await library.refresh() }
        #expect(try library.choices() == Self.chosen)
        try library.execute("DROP TRIGGER noINSERT; DROP TRIGGER noUPDATE")
        try await library.refresh()
        #expect(try library.choices() == Self.chosen)
    }

    @Test("When books cannot be stored after the move, the app still finds each series with its choice")
    func booksCannotBeStored() async throws {
        let library = try await MovingLibrary()
        library.server.serve(SeriesKey.address.books(at: try Self.address(of: library), below: ""))
        try await library.refresh()
        try Self.choose([1: .ltr, 3: .rtl, 7: .ltr, 8: .rtl], in: library)
        let server = try await library.moveServer()
        server.serve(SeriesKey.address.books(at: try Self.address(of: library), below: ""))
        try library.execute("CREATE TRIGGER no BEFORE INSERT ON editions BEGIN SELECT RAISE(ABORT, 'no'); END")
        await #expect(throws: (any Error).self) { try await library.refresh() }
        #expect(try library.choices() == Self.chosen)
        #expect(try library.allVolumes().count == 9)
    }

    @Test("The catalog browser opens and downloads a book in its direction after the move", arguments: SeriesKey.allCases)
    func catalogBrowser(key: SeriesKey) async throws {
        let library = try await MovingLibrary(.toALowerPath)
        library.server.serve(key.books(at: try Self.address(of: library), below: ""))
        try await library.refresh()
        try Self.choose([1: .ltr, 7: .ltr], in: library)
        let server = try await library.moveServer()
        let books = key.books(at: try Self.address(of: library), below: "/komga")
        server.serve(books, below: "/komga")
        try await library.refresh()

        for book in [books[0], books[6], books[7]] {
            let expected: ReadingDirection? = book.title == "Same" ? nil : .ltr
            try await library.open(book, from: server)
            let session = try #require(library.environment.activeReaderSession)
            #expect(session.directionChoice.override == expected)
            library.environment.activeReaderSession = nil
            let publication = try await library.publication(of: book, from: server)
            try library.environment.enqueueOPDSPublicationDownload(publication, source: library.source)
            let id = DownloadManager.downloadID(
                sourceID: library.source.id, volumeID: try library.book(book.number).id, editionKey: "default"
            )
            let record = try #require(library.environment.downloadManager.record(for: id))
            #expect(record.directionContext == session.directionContext)
        }
        #expect(try library.allVolumes().count == 9)
        #expect(library.environment.series.count == 6)

        // A list that does not say which series a book is in.
        let alone = Book(1, "Volume 1")
        server.serve([alone], below: "/komga")
        try await library.open(alone, from: server)
        #expect(library.environment.activeReaderSession?.directionChoice.override == .ltr)
        library.environment.activeReaderSession = nil
        let publication = try await library.publication(of: alone, from: server)
        try library.environment.enqueueOPDSPublicationDownload(publication, source: library.source)
        #expect(library.environment.series.count == 6)
        #expect(try library.choices() == [1: .ltr, 2: .ltr, 7: .ltr])
    }

    @Test("The catalog browser finds the series of a moved book whose manifest has an identifier of its own")
    func manifestWithAnIdentifier() async throws {
        let library = try await MovingLibrary()
        let feed = CatalogServer.feed(volumes: ["""
            {"metadata":{"title":"Volume 1","numberOfPages":10},
             "links":[{"rel":"self","href":"/books/1/manifest","type":"application/webpub+json"}]}
            """])
        let manifest = Book(1, "Volume 1", identifier: "manifest-1").entry(below: "")
        for server in [library.server, library.newServer] {
            server["/opds"] = .feed(CatalogServer.feed(volumes: [], links: [("Alpha", "/alpha")]))
            server["/alpha"] = .feed(feed)
            server["/books/1/manifest"] = .page(manifest, type: "application/webpub+json")
        }
        try await library.refresh()
        try Self.choose([1: .ltr], in: library)
        try await library.moveServer()
        try await library.refresh()

        // Only the feed of the source says that this list is a series.
        let list = try #require(URL(string: "http://\(library.newServer.host):25600/alpha"))
        let publications = try await library.environment.makeOPDSAdapter().detectAndFetchFeed(url: list, authHeader: nil).feed
        try await library.environment.openOPDSPublication(
            try #require(publications.publications.first), source: library.source
        )
        #expect(library.environment.activeReaderSession?.directionChoice.override == .ltr)
    }

    @Test("A choice made in a reader that was open during the move is for the series as the library has it now")
    func openReader() async throws {
        let library = try await MovingLibrary()
        library.server.serve(SeriesKey.address.books(at: try Self.address(of: library), below: ""))
        try await library.refresh()
        library.environment.openReader(volume: try library.book(1))
        let session = try #require(library.environment.activeReaderSession)
        let server = try await library.moveServer()
        server.serve(SeriesKey.address.books(at: try Self.address(of: library), below: ""))
        try await library.refresh()

        #expect(library.environment.applyReaderSessionDirection(.ltr, for: session))
        #expect(try library.choices() == [1: .ltr, 2: .ltr])
    }

    @Test("A download opens in the direction of its series after the move", arguments: [
        DownloadState.completed(localPath: "", byteSize: 1), .paused, .failed(reason: "No"),
    ], SeriesKey.allCases)
    func downloads(state: DownloadState, key: SeriesKey) async throws {
        let library = try await MovingLibrary(.toALowerPath)
        library.server.serve(key.books(at: try Self.address(of: library), below: ""))
        try await library.refresh()
        try Self.choose([1: .ltr, 7: .ltr], in: library)
        let ids = try [1, 7].map { number in
            DownloadManager.downloadID(sourceID: library.source.id, volumeID: try library.book(number).id, editionKey: "default")
        }
        for number in [1, 7] {
            try await library.put(state, on: try library.book(number))
        }
        let server = try await library.moveServer()
        server.serve(key.books(at: try Self.address(of: library), below: "/komga"), below: "/komga")
        try await library.refresh()

        for isRelaunched in [false, true] {
            if isRelaunched { try library.relaunch() }
            for (number, id) in zip([1, 7], ids) {
                let record = try #require(library.environment.downloadManager.record(for: id))
                let book = library.environment.resolveDirection(for: try library.book(number), source: library.source)
                #expect(record.directionContext == book.context)
                #expect(book.choice.override == .ltr)
                if case .completed = state {
                    library.environment.openDownloadedRecord(record)
                    #expect(library.environment.activeReaderSession?.directionChoice.override == .ltr)
                    library.environment.activeReaderSession = nil
                }
            }
        }
    }

    @Test("Another server starts without the choices for series that have the same title or identifier", arguments: [
        SeriesKey.title, .identifier,
    ], [false, true])
    func anotherServer(key: SeriesKey, isPartial: Bool) async throws {
        let library = try await MovingLibrary()
        library.server.serve(key.books(at: "", below: ""))
        try await library.refresh()
        try Self.choose([1: .ltr, 3: .rtl, 7: .ltr], in: library)
        // The person has read in this one, so it stays in the library.
        let (kept, left) = (try library.book(7), try library.book(1))
        library.read(kept, page: 3)
        try library.environment.directionCoordinator.set(.ltr, for: .localSource, source: library.source)

        let server = try await library.moveServer()
        let books = (1...2).map { number in
            Book(
                number, "Volume \(number)", series: "Alpha",
                seriesIdentifier: key == .title ? nil : "series-0", author: "Someone else", pageCount: 77
            )
        }
        server.serve(books, links: isPartial ? [("More", "/more")] : [])
        if isPartial {
            // Until a complete refresh finishes, a stranger sharing a title or identifier keeps the old choice.
            for _ in 1...2 {
                try await library.refresh()
                #expect(try library.choice(for: library.book(1)) == .ltr)
                #expect(try library.book(1).id != left.id)
                #expect(library.choice(for: kept) == .ltr)
            }
            server.serve(books)
        }
        for _ in 1...3 {
            try await library.refresh()
            #expect(try library.choice(for: library.book(1)) == nil)
            #expect(try library.book(1).id != left.id)
            #expect(library.choice(for: kept) == .ltr)
        }
        // The source counts as one library, whatever is in it.
        let directions = try library.environment.directionStore.choices(in: .local(sourceID: library.source.id))
        #expect(directions[.localSource] == .ltr)
    }

    // MARK: - Books that go and come back

    @Test("A series and a title that are gone for one refresh have their choices when they come back", arguments: SeriesKey.allCases)
    func goneForOneRefresh(key: SeriesKey) async throws {
        let library = try await MovingLibrary()
        let books = key.books(at: try Self.address(of: library), below: "")
        library.server.serve(books)
        try await library.refresh()
        try Self.choose([1: .ltr, 3: .rtl, 7: .ltr, 8: .rtl], in: library)
        library.server.serve([books[4], books[8]])
        try await library.refresh()
        library.server.serve(books)
        try await library.refresh()
        #expect(try library.choices() == Self.chosen)
    }

    @Test("A series whose books are in another one for one refresh has its choice when they come back")
    func booksInAnotherSeriesForOneRefresh() async throws {
        let library = try await MovingLibrary()
        func serve(series: String) {
            library.server.serve([Book(1, "Volume 1", series: series), Book(2, "Volume 2", series: series)])
        }
        serve(series: "Alpha")
        try await library.refresh()
        try Self.choose([1: .ltr], in: library)
        serve(series: "Omega")
        try await library.refresh()
        #expect(try library.choices().isEmpty)
        serve(series: "Alpha")
        try await library.refresh()
        #expect(try library.choices() == [1: .ltr, 2: .ltr])
    }

    @Test("The choice for a series or title goes with it once the library lets it go", arguments: SeriesKey.allCases)
    func goneForGood(key: SeriesKey) async throws {
        let library = try await MovingLibrary()
        let books = key.books(at: try Self.address(of: library), below: "")
        library.server.serve(books)
        try await library.refresh()
        try Self.choose([1: .ltr, 3: .rtl, 7: .ltr, 8: .rtl], in: library)
        // These stay, because the person has read in them.
        for number in [3, 8] {
            library.read(try library.book(number), page: 2)
        }
        library.server.serve([books[4], books[8]])
        for _ in 1...2 { try await library.refresh() }
        #expect(try library.allVolumes().count == 4)
        library.server.serve(books)
        try await library.refresh()
        #expect(try library.choices() == [3: .rtl, 4: .rtl, 8: .rtl])
    }

    @Test("A series that only a download without a volume is left of keeps its choice", arguments: [false, true])
    func downloadWithoutAVolume(serverMoves: Bool) async throws {
        let library = try await MovingLibrary()
        library.server.serve(SeriesKey.address.books(at: try Self.address(of: library), below: ""))
        try await library.refresh()
        try Self.choose([1: .ltr], in: library)
        let downloaded = try library.book(1)
        try await library.put(.completed(localPath: "", byteSize: 1), on: downloaded)
        try library.execute("DELETE FROM volumes WHERE id = '\(downloaded.id)'")

        let server = serverMoves ? try await library.moveServer() : library.server
        let books = SeriesKey.address.books(at: try Self.address(of: library), below: "")
        server.serve(serverMoves ? Array(books.dropFirst()) : Array(books.dropFirst(2)))
        for _ in 1...2 { try await library.refresh() }
        #expect(try library.allVolumes().count == (serverMoves ? 8 : 7))
        let id = DownloadManager.downloadID(sourceID: library.source.id, volumeID: downloaded.id, editionKey: "default")
        library.environment.openDownloadedRecord(try #require(library.environment.downloadManager.record(for: id)))
        #expect(library.environment.activeReaderSession?.directionChoice.override == .ltr)
    }

    @Test("A book at the first address of one that moved away and is gone does not get its choice", arguments: [false, true])
    func bookAtTheFirstAddressOfAnother(isGone: Bool) async throws {
        let library = try await MovingLibrary()
        let oldAddress = library.source.baseURL
        library.server.serve([Book(1, "Single"), Book(2, "Other")])
        try await library.refresh()
        try Self.choose([1: .ltr], in: library)
        let server = try await library.moveServer()
        server.serve([Book(1, "Single"), Book(2, "Other")])
        try await library.refresh()
        let single = try library.book(1)
        #expect(library.choice(for: single) == .ltr)
        if isGone {
            server.serve([Book(2, "Other")])
            for _ in 1...2 { try await library.refresh() }
            #expect(try library.allVolumes().count == 1)
        } else {
            library.read(single, page: 3)
        }

        // In a series too, which retires the choice for a title.
        for series in [nil, "Alpha"] {
            let stranger = Book(1, "Stranger", series: series, author: "Someone else")
            library.server.serve([stranger, Book(2, "Other")])
            try await library.edit(baseURL: oldAddress)
            try await library.open(stranger, from: library.server)
            #expect(library.environment.activeReaderSession?.directionChoice.override == nil)
            library.environment.activeReaderSession = nil
            try await library.refresh()
            let volumes = try library.allVolumes()
            #expect(library.choice(for: try #require(volumes.first { $0.title == "Stranger" })) == nil)
            #expect(volumes.first { $0.title == "Single" }.map { library.choice(for: $0) } == (isGone ? nil : .ltr))
        }
    }

    // MARK: - Titles and series

    @Test("A title that comes into a series loses its choice only when the library puts it there")
    func titleInASeries() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1"), Book(2, "Volume 2", series: "Alpha")])
        try await library.refresh()
        try Self.choose([1: .ltr], in: library)

        let grouped = [Book(1, "Volume 1", series: "Alpha"), Book(2, "Volume 2", series: "Alpha")]
        library.server.serve(grouped, links: [("More", "/more")])
        try await library.refresh()
        #expect(try library.choices() == [1: .ltr])

        library.server.serve(grouped)
        try await library.refresh()
        #expect(try library.choices().isEmpty)
        library.server.serve([Book(1, "Volume 1"), Book(2, "Volume 2", series: "Alpha")])
        try await library.refresh()
        #expect(try library.choices().isEmpty)
    }

    @Test("A title or series that is there under both addresses keeps the choice of either, and that of the listed one first", arguments: [
        (ReadingDirection.ltr, ReadingDirection?.none, ReadingDirection.ltr), (nil, .ltr, .ltr), (.ltr, .rtl, .rtl), (nil, nil, nil),
    ], [false, true])
    func bothAddresses(
        directions: (old: ReadingDirection?, new: ReadingDirection?, expected: ReadingDirection?), oldIsDownloaded: Bool
    ) async throws {
        for (series, hasOtherBooks) in [(nil, true), ("Alpha", true), ("Alpha", false)] {
            let library = try await MovingLibrary()
            func books(at address: String) -> [Book] {
                let all = [
                    Book(1, "Volume 1", series: series, seriesIdentifier: "\(address)/series/1"),
                    Book(2, "Volume 2", series: series, seriesIdentifier: "\(address)/series/1"), Book(3, "Other"),
                ]
                return hasOtherBooks ? all : [all[0]]
            }
            library.server.serve(books(at: try Self.address(of: library)))
            try await library.refresh()
            let old = try library.book(1)
            let server = try await library.moveServer()
            server.serve(books(at: try Self.address(of: library)))
            let new = try library.addTwin(of: old, on: server)
            for (volume, direction) in [(old, directions.old), (new, directions.new)] where direction != nil {
                try library.choose(direction, for: volume)
            }
            if oldIsDownloaded {
                try await library.put(.completed(localPath: "", byteSize: 1), on: old)
            }
            for _ in 1...2 {
                try await library.refresh()
                #expect(try library.allVolumes().count == (hasOtherBooks ? 3 : 1))
                #expect(try library.choice(for: library.book(1)) == directions.expected)
            }
            if hasOtherBooks {
                #expect(try library.choice(for: library.book(2)) == (series == nil ? nil : directions.expected))
                #expect(try library.choice(for: library.book(3)) == nil)
            }
        }
    }

    @Test("A partial refresh after a move that finds only a new book keeps the series choice", arguments: SeriesKey.allCases, [false, true])
    func partialWithOnlyANewBook(key: SeriesKey, booksHaveIdentifiers: Bool) async throws {
        let library = try await MovingLibrary()
        func books(_ numbers: [Int]) throws -> [Book] {
            let address = try Self.address(of: library)
            return numbers.map { number in
                let seriesID: String? = switch key {
                case .title: nil
                case .identifier: "series-1"
                case .address: "\(address)/series/1"
                case .path: "/series/1"
                }
                return Book(
                    number, "Volume \(number)", series: "Alpha", seriesIdentifier: seriesID,
                    identifier: booksHaveIdentifiers ? "uuid-\(number)" : nil
                )
            }
        }
        library.server.serve(try books([1, 2]))
        try await library.refresh()
        try library.choose(.ltr, for: try #require(try library.allVolumes().first { $0.title == "Volume 1" }))

        let server = try await library.moveServer()
        server.serve(try books([3]), links: [("More", "/more")])
        try await library.refresh()
        server.serve(try books([1, 2, 3]))
        try await library.refresh()
        let volumes = try library.allVolumes()
        #expect(volumes.count == 3)
        #expect(volumes.allSatisfy { library.choice(for: $0) == .ltr })
    }

    @Test("A series on another server does not get an old choice after a partial refresh or a download", arguments: SeriesKey.allCases, [false, true])
    func strangerAfterPartialRefresh(key: SeriesKey, hasRead: Bool) async throws {
        let library = try await MovingLibrary()
        func seriesID(_ number: Int) throws -> String? {
            switch key {
            case .title: nil
            case .identifier: "series-\(number)"
            case .address: "\(try Self.address(of: library))/series/\(number)"
            case .path: "/series/\(number)"
            }
        }
        library.server.serve([
            Book(1, "Volume 1", series: "Alpha", seriesIdentifier: try seriesID(1)),
            Book(2, "Volume 2", series: "Alpha", seriesIdentifier: try seriesID(1)),
        ])
        try await library.refresh()
        try library.choose(.ltr, for: try library.book(1))
        if hasRead {
            library.read(try library.book(1), page: 3)
        }

        let server = try await library.moveServer()
        let other = Book(
            8, "Other", series: "Omega", seriesIdentifier: try seriesID(9), author: "Someone else", pageCount: 77
        )
        let stranger = Book(
            1, "Stranger 1", series: key == .title ? "Alpha" : "Stranger", seriesIdentifier: try seriesID(1),
            author: "Someone else", pageCount: 77
        )
        server.serve([other], links: [("More", "/more")])
        try await library.refresh()
        server.serve([other, stranger])
        for _ in 1...3 {
            try await library.refresh()
            let loaded = try #require(try library.allVolumes().first { $0.title == "Stranger 1" })
            #expect(library.choice(for: loaded) == nil)
        }
    }

    @Test("Downloading a book from another server before the first refresh finishes does not keep old choices", arguments: [
        SeriesKey.title, .identifier,
    ])
    func downloadedFromAnotherServerBeforeRefresh(key: SeriesKey) async throws {
        let library = try await MovingLibrary()
        let alphaID: String? = key == .title ? nil : "series-1"
        library.server.serve([Book(1, "Volume 1", series: "Alpha", seriesIdentifier: alphaID)])
        try await library.refresh()
        try library.choose(.ltr, for: try library.book(1))

        let server = try await library.moveServer()
        let other = Book(
            6, "Other", series: "Omega", seriesIdentifier: key == .title ? nil : "series-9",
            author: "Someone else", pageCount: 77
        )
        let stranger = Book(
            5, "Stranger 5", series: key == .title ? "Alpha" : "Stranger", seriesIdentifier: alphaID,
            author: "Someone else", pageCount: 77
        )
        server.serve([other, stranger])
        let publication = try await library.publication(of: other, from: server)
        try library.environment.enqueueOPDSPublicationDownload(publication, source: library.source)
        for _ in 1...3 {
            try await library.refresh()
            let loaded = try #require(try library.allVolumes().first { $0.title == "Stranger 5" })
            #expect(library.choice(for: loaded) == nil)
        }
    }

    @Test("Downloading a moved book from its new address before the first refresh still recognises the library")
    func downloadedMovedBookBeforeRefresh() async throws {
        let library = try await MovingLibrary()
        library.server.serve([
            Book(1, "Volume 1", series: "Alpha"),
            Book(2, "Volume 2", series: "Beta"),
        ])
        try await library.refresh()
        try Self.choose([1: .ltr, 2: .ltr], in: library)

        let server = try await library.moveServer()
        let movedFirst = Book(1, "Volume 1", series: "Alpha")
        server.serve([movedFirst])
        let publication = try await library.publication(of: movedFirst, from: server)
        try library.environment.enqueueOPDSPublicationDownload(publication, source: library.source)
        try await library.refresh()
        #expect(try library.choice(for: library.book(1)) == .ltr)
    }

    @Test("A choice made at a new server for a series not in the library survives the first refresh", arguments: [
        SeriesKey.title, .identifier,
    ], [false, true])
    func chosenAtNewServer(key: SeriesKey, afterPartialRefresh: Bool) async throws {
        let library = try await MovingLibrary()
        let alphaID: String? = key == .title ? nil : "series-1"
        let omegaID: String? = key == .title ? nil : "series-5"
        library.server.serve([Book(1, "Volume 1", series: "Alpha", seriesIdentifier: alphaID)])
        try await library.refresh()
        try library.choose(.ltr, for: try library.book(1))

        let server = try await library.moveServer()
        let omega = Book(
            5, "Omega 1", series: "Omega", seriesIdentifier: omegaID, author: "Someone else", pageCount: 77
        )
        let strangerAlpha = Book(
            9, "Stranger 1", series: key == .title ? "Alpha" : "Stranger", seriesIdentifier: alphaID,
            author: "Someone else", pageCount: 77
        )
        if afterPartialRefresh {
            server.serve([omega], links: [("More", "/more")])
            try await library.refresh()
            try library.choose(.ltr, for: try library.book(5))
        } else {
            server.serve([omega, strangerAlpha])
            try await library.open(omega, from: server)
            let session = try #require(library.environment.activeReaderSession)
            #expect(library.environment.applyReaderSessionDirection(.ltr, for: session))
            library.environment.activeReaderSession = nil
        }

        server.serve([omega, strangerAlpha])
        try await library.refresh()
        let loadedOmega = try #require(try library.allVolumes().first { $0.title == "Omega 1" })
        let loadedAlpha = try #require(try library.allVolumes().first { $0.title == "Stranger 1" })
        #expect(library.choice(for: loadedOmega) == .ltr)
        #expect(library.choice(for: loadedAlpha) == nil)
    }

    @Test("A source whose files live on another host keeps its choices when the server renumbers books", arguments: [
        false, true,
    ])
    func filesOnAnotherHost(pathWasEdited: Bool) async throws {
        let library = try await MovingLibrary(.toAHigherPath)
        let host = library.server.host
        func feed(_ books: [Book]) -> String {
            CatalogServer.feed(volumes: books.map {
                $0.entry(below: "").replacingOccurrences(of: "\"href\":\"/files", with: "\"href\":\"http://files.local/files")
            })
        }
        library.server["/komga/opds"] = .feed(feed([Book(1, "Volume 1", series: "Alpha", identifier: "uuid-1")]))
        library.server["/new/opds"] = library.server["/komga/opds"]
        try await library.refresh()
        try library.choose(.ltr, for: try #require(try library.allVolumes().first))
        if pathWasEdited {
            try await library.edit(baseURL: URL(string: "http://\(host):25600/new/opds"))
            try await library.refresh()
        }
        for path in ["/komga/opds", "/new/opds"] {
            library.server[path] = .feed(feed([Book(1, "Volume 1", series: "Alpha", identifier: "uuid-100")]))
        }
        try await library.refresh()
        let volumes = try library.allVolumes()
        #expect(volumes.allSatisfy { library.choice(for: $0) == .ltr })
    }

    @Test("When a wrong address is corrected after a complete refresh, untouched series keep their choices")
    func wrongAddressCorrected() async throws {
        let library = try await MovingLibrary()
        let old = library.source.baseURL
        library.server.serve([Book(1, "Volume 1", series: "Alpha"), Book(2, "Volume 1", series: "Beta")])
        try await library.refresh()
        try Self.choose([1: .ltr, 2: .ltr], in: library)

        let server = try await library.moveServer()
        server.serve([Book(1, "Volume 9", series: "Alpha", author: "Someone else", pageCount: 77)])
        try await library.refresh()
        try await library.edit(baseURL: old)
        for _ in 1...2 {
            try await library.refresh()
        }
        #expect(try library.choice(for: library.book(1)) == nil)
        #expect(try library.choice(for: library.book(2)) == .ltr)
    }

    @Test("When a moved source links to a third host and its first refresh is partial, the first complete refresh joins its books", arguments: [
        false, true,
    ])
    func thirdHostAfterPartialRefresh(firstRefreshListsExistingBook: Bool) async throws {
        let library = try await MovingLibrary()
        let third = CatalogServer()
        let books = [
            Book(1, "Volume 1", series: "Alpha"),
            Book(2, "Volume 2", series: "Alpha"),
        ]
        library.server.serve(books)
        try await library.refresh()
        try library.choose(.ltr, for: try library.book(1))
        library.read(try library.book(1), page: 4)
        library.read(try library.book(2), page: 6)

        let moved = try await library.moveServer()
        let added = Book(3, "Volume 3", series: "Alpha")
        moved.serve([], links: [("Third", "http://\(third.host):25600/opds"), ("More", "/more")])
        third.serve(firstRefreshListsExistingBook ? [books[0], added] : [added])
        try await library.refresh()

        moved.serve([], links: [("Third", "http://\(third.host):25600/opds")])
        third.serve(books + [added])
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.allVolumes().count == 3)
            #expect(try library.choices() == [1: .ltr, 2: .ltr, 3: .ltr])
            #expect(try library.environment.progressStore.fetchProgress(volumeID: library.book(1).id, editionKey: "default")?.pageIndex == 4)
            #expect(try library.environment.progressStore.fetchProgress(volumeID: library.book(2).id, editionKey: "default")?.pageIndex == 6)
        }
    }

    @Test("A stray download does not restore an old series choice after moving away and back", arguments: [
        ReadingDirection?.none, .rtl,
    ])
    func strayDownloadMoveAndBack(later: ReadingDirection?) async throws {
        let library = try await MovingLibrary()
        func books() throws -> [Book] {
            let address = try Self.address(of: library)
            return (1...3).map { Book($0, "Volume \($0)", series: "Alpha", seriesIdentifier: "\(address)/series/1") }
        }
        let old = library.source.baseURL
        library.server.serve(try books())
        try await library.refresh()
        try library.choose(.ltr, for: try library.book(2))
        let stray = try library.book(1)
        try await library.put(.completed(localPath: "", byteSize: 1), on: stray)
        try library.execute("DELETE FROM volumes WHERE id = '\(stray.id)'")
        library.environment.reloadFromStore()
        library.server.serve(Array(try books().dropFirst()))

        let server = try await library.moveServer()
        server.serve(Array(try books().dropFirst()))
        try await library.refresh()
        #expect(try library.choice(for: library.book(2)) == .ltr)

        try library.choose(later, for: try library.book(2))
        try await library.refresh()
        try await library.edit(baseURL: old)
        try await library.refresh()
        #expect(try library.choice(for: library.book(2)) == later)
        #expect(try library.choice(for: library.book(3)) == later)
    }

    @Test("An open reader keeps its next and previous volumes after the series moves to a new ID", arguments: [
        SeriesKey.address, .path,
    ])
    func openReaderNeighboursAfterMove(key: SeriesKey) async throws {
        let library = try await MovingLibrary(.toALowerPath)
        func books(below path: String) throws -> [Book] {
            let prefix = key == .address ? try Self.address(of: library) : path
            return (1...3).map {
                Book($0, "Volume \($0)", series: "Alpha", seriesIdentifier: "\(prefix)/series/1", position: $0)
            }
        }
        library.server.serve(try books(below: ""))
        try await library.refresh()
        library.environment.openReader(volume: try library.book(2))
        let session = try #require(library.environment.activeReaderSession)

        let server = try await library.moveServer()
        server.serve(try books(below: "/komga"), below: "/komga")
        try await library.refresh()

        let next = library.environment.nextVolumeResolution(
            after: session.volume, activeEditionKey: "default", activeMediaKind: .comic
        )
        let previous = library.environment.previousVolumeResolution(
            before: session.volume, activeEditionKey: "default", activeMediaKind: .comic
        )
        #expect(next?.nextVolume.title == "Volume 3")
        #expect(previous?.nextVolume.title == "Volume 1")
    }

    @Test("An open series page and its direction menu follow a series that moved to a new ID", arguments: [
        SeriesKey.address, .path,
    ])
    func openSeriesPageAfterMove(key: SeriesKey) async throws {
        let library = try await MovingLibrary(.toALowerPath)
        func books(below path: String) throws -> [Book] {
            let prefix = key == .address ? try Self.address(of: library) : path
            return (1...3).map {
                Book($0, "Volume \($0)", series: "Alpha", seriesIdentifier: "\(prefix)/series/1", position: $0)
            }
        }
        library.server.serve(try books(below: ""))
        try await library.refresh()
        let oldSeries = try #require(library.environment.series.first)
        let oldSource = library.source
        let oldVolumes = try library.environment.catalogStore.fetchVolumes(seriesID: oldSeries.id, includeEPUB: true)
        let oldContext = DirectionIdentity(catalogStore: library.environment.catalogStore).context(
            for: oldSeries, source: oldSource
        )
        let oldTarget = try #require(oldContext.target)

        let server = try await library.moveServer()
        server.serve(try books(below: "/komga"), below: "/komga")
        try await library.refresh()

        let resolvedSeriesID = library.environment.currentSeriesID(for: oldSeries, knownVolumes: oldVolumes)
        #expect(resolvedSeriesID != oldSeries.id)
        let reloaded = try library.environment.catalogStore.fetchVolumes(seriesID: resolvedSeriesID, includeEPUB: true)
        #expect(reloaded.count == 3)

        // A direction chosen from a menu that was opened before the move writes to the moved series ID.
        #expect(library.environment.applySeriesDirection(
            .ltr, target: oldTarget, source: oldSource, knownVolumes: oldVolumes
        ))
        #expect(try library.choices() == [1: .ltr, 2: .ltr, 3: .ltr])
        #expect(library.environment.applySeriesDirection(
            nil, target: oldTarget, source: oldSource, knownVolumes: oldVolumes
        ))
        #expect(try library.choices().isEmpty)
    }

    @Test("A choice made in an open reader after the source address changed updates the active cache", arguments: [
        false, true,
    ])
    func chosenInOpenReaderAfterAddressChange(isRefreshed: Bool) async throws {
        let library = try await MovingLibrary()
        func books() -> [Book] {
            (1...3).map { Book($0, "Volume \($0)", series: "Alpha", position: $0, author: "Aoki", identifier: "uuid-\($0)") }
        }
        library.server.serve(books())
        try await library.refresh()
        let first = try #require(try library.allVolumes().first { $0.title == "Volume 1" })
        library.environment.openReader(volume: first)
        let session = try #require(library.environment.activeReaderSession)

        let server = try await library.moveServer()
        server.serve(books())
        if isRefreshed {
            try await library.refresh()
        }
        // Populate the direction cache for the updated source before saving the reader choice.
        _ = library.environment.resolveDirection(for: first)
        #expect(library.environment.applyReaderSessionDirection(.ltr, for: session))
        let next = try #require(library.environment.nextVolumeResolution(
            after: session.volume, activeEditionKey: "default", activeMediaKind: .comic
        ))
        let handoff = library.environment.makeHandoffReaderSession(for: next, preferredMediaKind: .comic)
        #expect(handoff.directionChoice.effective == .ltr)
    }

    @Test("A choice made in an open standalone book that moved into a series does not apply to its siblings")
    func openTitleIntoSeries() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", author: "Aoki"), Book(2, "Volume 2", series: "Alpha")])
        try await library.refresh()
        library.environment.openReader(volume: try library.book(1))
        let session = try #require(library.environment.activeReaderSession)

        library.server.serve([
            Book(1, "Volume 1", series: "Alpha", author: "Aoki"),
            Book(2, "Volume 2", series: "Alpha"),
        ])
        try await library.refresh()
        #expect(library.environment.applyReaderSessionDirection(.ltr, for: session))
        #expect(try library.choice(for: library.book(2)) == nil)
    }

    @Test("A choice made in an open standalone book whose two entries were joined stays with the book")
    func openTitleIsJoined() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", author: "Aoki"), Book(3, "Other", author: "Aoki")])
        try await library.refresh()
        let old = try library.book(1)
        let server = try await library.moveServer()
        server.serve([Book(1, "Volume 1", author: "Aoki"), Book(3, "Other", author: "Aoki")])
        try library.addTwin(of: old, on: server)
        library.environment.openReader(volume: old)
        let session = try #require(library.environment.activeReaderSession)
        try await library.refresh()

        #expect(library.environment.applyReaderSessionDirection(.ltr, for: session))
        #expect(try library.allVolumes().count == 2)
        #expect(library.choice(for: old) == .ltr)
        library.environment.activeReaderSession = nil
    }

    @Test("Joining a standalone twin into a series removes the standalone direction row")
    func titleTwinJoinedIntoSeries() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", author: "Aoki")])
        try await library.refresh()
        let old = try library.book(1)
        try library.choose(.ltr, for: old)

        let server = try await library.moveServer()
        let grouped = Book(1, "Volume 1", series: "Alpha", author: "Aoki")
        server.serve([grouped])
        let publication = try await library.publication(of: grouped, from: server)
        try library.environment.enqueueOPDSPublicationDownload(publication, source: library.source)
        try await library.refresh()
        let stored = try library.environment.directionStore.choices(in: .local(sourceID: library.source.id))
        #expect(stored.isEmpty)
    }

    @Test("A download's saved direction context updates after a partial refresh moves its series")
    func downloadContextUpdatesAfterPartialRefresh() async throws {
        let library = try await MovingLibrary(.toALowerPath)
        library.server.serve(SeriesKey.address.books(at: try Self.address(of: library), below: ""))
        try await library.refresh()
        try Self.choose([1: .ltr], in: library)
        let first = try library.book(1)
        try await library.put(.completed(localPath: "", byteSize: 1), on: first)
        let downloadID = DownloadManager.downloadID(
            sourceID: library.source.id, volumeID: first.id, editionKey: "default"
        )

        let server = try await library.moveServer()
        let movedBooks = SeriesKey.address.books(at: try Self.address(of: library), below: "/komga")
        server.serve(Array(movedBooks.prefix(2)), below: "/komga", links: [("More", "/komga/more")])
        try await library.refresh()

        let record = try #require(library.environment.downloadManager.record(for: downloadID))
        let resolved = library.environment.resolveDirection(for: try library.book(1), source: library.source)
        #expect(record.directionContext == resolved.context)
    }

    @Test("Applying a series direction keeps the viewed series when one of its volumes moved elsewhere")
    func applySeriesDirectionKeepsExistingSeriesWhenOneVolumeMoved() async throws {
        let library = try await MovingLibrary()
        library.server.serve([
            Book(1, "Volume 1", series: "Alpha", position: 1),
            Book(2, "Volume 2", series: "Alpha", position: 2),
            Book(3, "Volume 3", series: "Beta", position: 1),
        ])
        try await library.refresh()
        let alpha = try #require(library.environment.series.first { $0.title == "Alpha" })
        let alphaVolumes = try library.environment.catalogStore.fetchVolumes(seriesID: alpha.id, includeEPUB: true)
        let alphaTarget = try #require(
            DirectionIdentity(catalogStore: library.environment.catalogStore).context(
                for: alpha, source: library.source
            ).target
        )

        // Volume 1 moves to Beta while Alpha still exists with Volume 2.
        library.server.serve([
            Book(1, "Volume 1", series: "Beta", position: 2),
            Book(2, "Volume 2", series: "Alpha", position: 1),
            Book(3, "Volume 3", series: "Beta", position: 1),
        ])
        try await library.refresh()

        #expect(library.environment.applySeriesDirection(
            .ltr, target: alphaTarget, source: library.source, knownVolumes: alphaVolumes
        ))
        #expect(try library.choice(for: library.book(2)) == .ltr)
        #expect(try library.choice(for: library.book(3)) == nil)
    }

    @Test("A fileless URN publication stored during a partial refresh on another server does not count as recognised")
    func filelessURNPublicationDoesNotRecogniseAnotherServer() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", series: "Alpha")])
        try await library.refresh()
        try library.choose(.ltr, for: try library.book(1))

        let other = try await library.moveServer()
        let fileless = #"{"metadata":{"identifier":"urn:uuid:stranger-preview","title":"Preview"},"links":[{"rel":"self","href":"/manifests/preview","type":"application/opds-publication+json"}]}"#
        let stranger = Book(9, "Stranger 1", series: "Alpha", author: "Someone else", pageCount: 77).entry(below: "")
        other["/opds"] = .feed(CatalogServer.feed(volumes: [fileless], links: [("More", "/more")]))
        try await library.refresh()

        other["/opds"] = .feed(CatalogServer.feed(volumes: [fileless, stranger]))
        try await library.refresh()
        let loaded = try #require(try library.allVolumes().first { $0.title == "Stranger 1" })
        #expect(library.choice(for: loaded) == nil)
    }

    @Test("A third-host partial refresh that recognises a pre-move linked or UUID book still joins own books on the first complete refresh", arguments: [
        false, true,
    ])
    func thirdHostPartialRefreshWithRecognisedPreMoveBook(usesUUIDBook: Bool) async throws {
        let library = try await MovingLibrary()
        let linked = CatalogServer()
        let third = CatalogServer()
        let ownBooks = [
            Book(1, "Volume 1", series: "Alpha"),
            Book(2, "Volume 2", series: "Alpha"),
        ]
        if usesUUIDBook {
            let uuidBook = Book(9, "UUID 1", series: "Gamma", identifier: "urn:uuid:known-9")
            library.server.serve(ownBooks + [uuidBook])
            try await library.refresh()
            try library.choose(.ltr, for: try library.book(1))
            library.read(try library.book(1), page: 4)
            library.read(try library.book(2), page: 6)

            let moved = try await library.moveServer()
            let added = Book(3, "Volume 3", series: "Alpha")
            moved.serve([], links: [("Third", "http://\(third.host):25600/opds"), ("More", "/more")])
            third.serve([ownBooks[0], added, uuidBook])
            try await library.refresh()

            moved.serve([], links: [("Third", "http://\(third.host):25600/opds")])
            third.serve(ownBooks + [added, uuidBook])
            try await library.refresh()
        } else {
            let linkedBook = Book(9, "Linked 1", series: "Gamma")
            linked.serve([linkedBook])
            library.server.serve(ownBooks, links: [("Linked", "http://\(linked.host):25600/opds")])
            try await library.refresh()
            try library.choose(.ltr, for: try library.book(1))
            library.read(try library.book(1), page: 4)
            library.read(try library.book(2), page: 6)

            let moved = try await library.moveServer()
            let added = Book(3, "Volume 3", series: "Alpha")
            moved.serve([], links: [
                ("Third", "http://\(third.host):25600/opds"),
                ("Linked", "http://\(linked.host):25600/opds"),
                ("More", "/more"),
            ])
            third.serve([ownBooks[0], added])
            try await library.refresh()

            moved.serve([], links: [
                ("Third", "http://\(third.host):25600/opds"),
                ("Linked", "http://\(linked.host):25600/opds"),
            ])
            third.serve(ownBooks + [added])
            try await library.refresh()
        }
        let alphaVolumes = try library.allVolumes().filter { $0.title.hasPrefix("Volume ") }
        #expect(alphaVolumes.count == 3)
        #expect(alphaVolumes.allSatisfy { library.choice(for: $0) == .ltr })
        #expect(try library.environment.progressStore.fetchProgress(volumeID: library.book(1).id, editionKey: "default")?.pageIndex == 4)
        #expect(try library.environment.progressStore.fetchProgress(volumeID: library.book(2).id, editionKey: "default")?.pageIndex == 6)
    }

    @Test("A refresh whose source is deleted right as addCrawled finishes does not write a pending server move behind it")
    func deletedBeforeUpdatingPendingServerMove() async throws {
        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func fire() -> Bool {
                lock.withLock {
                    guard !fired else { return false }
                    fired = true
                    return true
                }
            }
        }
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", series: "Alpha")])
        try await library.refresh()

        // Partial refresh at B recognises Volume 1, so after addCrawled it would mark the move confirmed.
        let serverB = try await library.moveServer()
        serverB.serve([Book(1, "Volume 1", series: "Alpha")], links: [("More", "/more")])

        let environment = library.environment
        let sourceID = library.source.id
        let enteredWrite = AsyncStream<Void>.makeStream()
        let resumeWrite = DispatchSemaphore(value: 0)
        let once = OnceFlag()
        try await environment.database.dbQueue.write { db in
            db.trace { event in
                guard "\(event)".contains("INSERT INTO editions"), once.fire() else { return }
                enteredWrite.continuation.yield()
                _ = resumeWrite.wait(timeout: .now() + 10)
            }
        }
        let refreshB = Task { try? await environment.refreshSource(library.source) }
        for await _ in enteredWrite.stream { break }

        // deleteSource blocks MainActor on the database write before cancelling refreshB, so refreshB's
        // post-addCrawled continuation resumes only after deleteSource has cleared pendingServerMoves.
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(50)) {
            resumeWrite.signal()
        }
        try environment.deleteSource(library.source)
        await refreshB.value

        let pending = library.defaults.dictionary(forKey: "dev.taiyaku.opdsPendingServerMove.v1") ?? [:]
        #expect(pending[sourceID] == nil)
    }

    @Test("A plain-array pending server move stored by an older build is decoded and cleared on a complete refresh")
    func legacyPlainArrayPendingServerMoveDecodesCleanly() async throws {
        let library = try await MovingLibrary()
        let oldOrigin = try #require(library.source.baseURL.flatMap(WebOrigin.init)).description
        library.server.serve([Book(1, "Volume 1", series: "Alpha")])
        try await library.refresh()
        try library.choose(.ltr, for: try library.book(1))

        let other = try await library.moveServer()
        library.defaults.set([library.source.id: [oldOrigin]], forKey: "dev.taiyaku.opdsPendingServerMove.v1")
        other.serve([Book(9, "Stranger 1", series: "Alpha", author: "Someone else", pageCount: 77)])
        try await library.refresh()

        let stranger = try #require(try library.allVolumes().first { $0.title == "Stranger 1" })
        #expect(library.choice(for: stranger) == nil)
        let pending = library.defaults.dictionary(forKey: "dev.taiyaku.opdsPendingServerMove.v1") ?? [:]
        #expect(pending[library.source.id] == nil)
    }
}

extension MovingLibrary {
    /// The volume that the catalog lists, or listed last, as the book with this number.
    func book(_ number: Int) throws -> Volume {
        let volumes = try allVolumes().filter { $0.editions.first?.id.hasSuffix("/books/\(number)/manifest:default") == true }
        let present = volumes.filter { volume in
            volume.editions.first?.remoteURL.flatMap(WebOrigin.init) == source.baseURL.flatMap(WebOrigin.init)
        }
        return try #require(present.first ?? volumes.first)
    }

    /// What the person chose for the series or title of a book, as a reader finds it that opens the book.
    func choice(for volume: Volume) -> ReadingDirection? {
        environment.makeReaderSession(volume: volume).directionChoice.override
    }

    /// Chooses as a reader does that has the book open.
    func choose(_ direction: ReadingDirection?, for volume: Volume) throws {
        #expect(environment.applyReaderSessionDirection(direction, for: environment.makeReaderSession(volume: volume)))
    }

    /// The choices by the numbers of the books. Fails when two entries of one book do not agree.
    func choices() throws -> [Int: ReadingDirection] {
        var choices: [Int: Set<ReadingDirection?>] = [:]
        for volume in try allVolumes() {
            let listing = try #require(volume.editions.first?.id.split(separator: "/").dropLast().last)
            choices[try #require(Int(listing)), default: []].insert(choice(for: volume))
        }
        #expect(choices.values.allSatisfy { $0.count == 1 })
        return choices.compactMapValues { $0.first ?? nil }
    }
}
