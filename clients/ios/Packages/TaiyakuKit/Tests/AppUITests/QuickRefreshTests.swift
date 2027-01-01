import CoreModels
import Foundation
import GRDB
import Observation
import Storage
import Testing
@testable import AppUI
@testable import OPDSClient

/// What the refreshes of an OPDS source learn of its server, and what they leave out by that.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct QuickRefreshTests {
    /// A server whose root leads to a list of all series in OPDS 1.2, each with a date and a count of its own.
    @MainActor
    private struct Shelf {
        struct Entry {
            var date = 1
            /// What the server writes for the date, or nothing if it is empty.
            var text: String?
            var books = 1
            var count: Int?
            var hasRightCount = false
            /// Another server that has the files. Its books have no identifier but their address.
            var fileHost: String?
        }

        let library: OPDSLibrary
        private(set) var series: [String: Entry]
        /// The pages of a list of newest books, each with the series that it names.
        private var newestPages: [[(book: String, series: String?)]] = []
        /// The series on the second page of the list of all series.
        private var secondPage: Set<String> = []
        private var hasFiles = false
        /// Books of one series that the list of another has as well, on a server of their own.
        private var copies: [String: (book: String, series: String, host: String)] = [:]
        /// Books at the end of a series that are not named after it, with files at an address that has the series.
        private var guests: [String: [String]] = [:]
        /// The series whose lists also have an entry that cannot be read.
        private var unreadable: Set<String> = []
        /// How many lists of books the root has beside the series, each with a book of its own.
        private var otherLists = 0
        /// Whether the root also leads to lists that go deeper than the app reads.
        private var isTooDeep = false

        init(_ names: [String], _ change: (inout Entry) -> Void = { _ in }) async throws {
            library = try await OPDSLibrary()
            series = Dictionary(uniqueKeysWithValues: names.map { ($0, Entry()) })
            for name in names { change(&series[name]!) }
            serve()
        }

        mutating func setNewest(_ pages: [[(book: String, series: String?)]]) {
            newestPages = pages
            serve()
        }

        mutating func setOtherLists(_ count: Int) {
            otherLists = count
            serve()
        }

        mutating func setTooDeep(_ isTooDeep: Bool) {
            self.isTooDeep = isTooDeep
            serve()
        }

        mutating func putOnSecondPage(_ names: Set<String>) {
            secondPage = names
            serve()
        }

        mutating func setFileHost(_ host: String, of names: [String]) {
            for name in names { series[name]?.fileHost = host }
            serve()
        }

        mutating func addCopy(of book: String, from name: String, on host: String, to other: String) {
            copies[other] = (book, name, host)
            series[other]?.date += 1
            serve()
        }

        mutating func setDate(_ text: String?, of name: String) {
            series[name]?.text = text
            serve()
        }

        /// Gives a series one more book, and its entry another date unless the server keeps quiet about it.
        mutating func addBook(to name: String, count: Int = 1, movesDate: Bool = true) {
            series[name]?.books += count
            if movesDate { series[name]?.date += 1 }
            serve()
        }

        /// Takes the last books out of the list of a series, but not their files off the server.
        mutating func removeBook(from name: String, count: Int = 1, movesDate: Bool = false) {
            series[name]?.books -= count
            if movesDate { series[name]?.date += 1 }
            serve()
        }

        /// Takes a series out of the list of all series, but neither its own list nor its files off the server.
        mutating func removeSeries(_ name: String) {
            series[name] = nil
            serve()
        }

        /// Lists one more series, of one book and without a date.
        mutating func addSeries(_ name: String) {
            series[name] = Entry(text: "")
            serve()
        }

        mutating func addGuest(_ book: String, to name: String) {
            guests[name, default: []].append(book)
            serve()
        }

        /// Moves the last book of a series to another one, where its file has another address. The entries say nothing of it.
        mutating func moveBook(from name: String, to other: String) {
            let book = "\(name)-\(series[name]?.books ?? 0)"
            series[name]?.books -= 1
            addGuest(book, to: other)
            setFiles([book])
        }

        mutating func setUnreadable(_ names: Set<String>) {
            unreadable = names
            for name in names { series[name]?.date += 1 }
            serve()
        }

        /// Has the server answer for the files of the books that it lists from now on. Without it they are all gone.
        mutating func serveFiles() {
            hasFiles = true
            serve()
        }

        func setFiles(_ books: [String], _ answer: CatalogServer.Answer = .status(404)) {
            for book in books { library.server["/get/\(book)"] = answer }
        }

        mutating func removeCount(of name: String) {
            series[name]?.hasRightCount = false
            serve()
        }

        mutating func setCount(_ count: Int, of name: String) {
            series[name]?.count = count
            serve()
        }

        /// With a list of newest books the root also has a book of its own, which is in no series.
        func serve(dateOfAll: String? = nil, newest: [String]? = nil) {
            func entry(of name: String, _ entry: Entry) -> String {
                let date = dateOfAll ?? entry.text ?? date(of: name)
                let count = entry.hasRightCount ? entry.books : entry.count
                return """
                <entry><title>\(name)</title><id>\(name)</id>\(date.isEmpty ? "" : "<updated>\(date)</updated>")
                 <content>\(count.map { "\($0) books" } ?? "")</content>
                 <link rel="subsection" type="application/atom+xml;profile=opds-catalog" href="/series/\(name)"/></entry>
                """
            }
            var root = [CatalogServer.atomList("All Series", "/opds/series")]
            if let newest {
                root += [CatalogServer.atomList("Recently added", "/opds/new"), CatalogServer.atomBook("loose")]
                library.server["/opds/new"] = CatalogServer.atom(newest.map { CatalogServer.atomBook($0) })
            }
            if !newestPages.isEmpty { root.append(CatalogServer.atomList("Latest Books", "/books/latest")) }
            for index in 0..<otherLists {
                root.append(CatalogServer.atomList("Shelf \(index)", "/shelves/\(index)"))
                library.server["/shelves/\(index)"] = CatalogServer.atom([CatalogServer.atomBook("loose-\(index)")])
            }
            if isTooDeep { root.append(CatalogServer.atomList("Level 0", "/levels/0")) }
            for level in 0..<20 where isTooDeep {
                library.server["/levels/\(level)"] = CatalogServer.atom([
                    CatalogServer.atomList("Level \(level + 1)", "/levels/\(level + 1)"),
                ])
            }
            for (index, page) in newestPages.enumerated() {
                let books = page.map { book, series in
                    """
                    {"metadata":{"identifier":"\(book)","title":"\(book)"\(series.map { #","belongsTo":{"series":"\#($0)"}"# } ?? "")},
                     "links":[{"rel":"http://opds-spec.org/acquisition","href":"/get/\(book)","type":"application/epub+zip"}]}
                    """
                }
                library.server["/books/latest" + (index > 0 ? "?page=\(index)" : "")] = .feed(CatalogServer.feed(
                    volumes: books, next: index + 1 < newestPages.count ? "/books/latest?page=\(index + 1)" : nil
                ))
            }
            library.server["/opds"] = CatalogServer.atom(root)
            let entries = series.sorted { $0.key < $1.key }.map { (name: $0, text: entry(of: $0, $1)) }
            let next = #"<link rel="next" type="application/atom+xml;profile=opds-catalog" href="/opds/series?page=2"/>"#
            library.server["/opds/series"] = CatalogServer.atom(
                entries.filter { !secondPage.contains($0.name) }.map(\.text) + (secondPage.isEmpty ? [] : [next])
            )
            library.server["/opds/series?page=2"] = CatalogServer.atom(
                entries.filter { secondPage.contains($0.name) }.map(\.text)
            )
            for (name, entry) in series {
                if let host = entry.fileHost {
                    var books = (1...entry.books).map { Self.file("\(name)-\($0)", series: name, host: host) }
                    if let copy = copies[name] { books.append(Self.file(copy.book, series: copy.series, host: copy.host)) }
                    library.server["/series/\(name)"] = .feed(CatalogServer.feed(volumes: books))
                    continue
                }
                let guests = guests[name, default: []].map { (name: $0, file: "\(name)/\($0)") }
                let books = (1...entry.books).map { (name: "\(name)-\($0)", file: "\(name)-\($0)") } + guests
                library.server["/series/\(name)"] = unreadable.contains(name)
                    ? .feed(CatalogServer.feed(volumes: books.map { Self.publication($0.name, file: $0.file) } + [
                        #"{"metadata":{"identifier":"unreadable","numberOfPages":"ten"}}"#,
                    ]))
                    : CatalogServer.atom(books.map { CatalogServer.atomBook($0.name, file: "/get/\($0.file)") })
                if hasFiles { setFiles(books.map(\.file), Self.epub) }
            }
        }

        static let epub = CatalogServer.Answer.page("", type: "application/epub+zip")

        private static func publication(_ book: String, file: String) -> String {
            """
            {"metadata":{"identifier":"\(book)","title":"\(book)"},
             "links":[{"rel":"http://opds-spec.org/acquisition","href":"/get/\(file)","type":"application/epub+zip"}]}
            """
        }

        private static func file(_ book: String, series: String, host: String) -> String {
            """
            {"metadata":{"title":"\(book)","numberOfPages":10,"belongsTo":{"series":"\(series)"}},
             "links":[{"rel":"http://opds-spec.org/acquisition","href":"\(address(of: book, on: host))","type":"application/x-cbz"}]}
            """
        }

        static func address(of book: String, on host: String) -> String {
            "https://\(host)/files/\(book).cbz"
        }

        /// The names or the first addresses of all volumes, by where the catalog lists them now.
        func idsByListing(_ listings: [String]) async throws -> [String: String] {
            let ids = try await library.environment.catalogStore.opdsVolumeIDs(listedAs: listings.map(library.volumeID))
            let prefix = library.volumeID("").count
            return Dictionary(uniqueKeysWithValues: ids.map { (String($0.dropFirst(prefix)), String($1.dropFirst(prefix))) })
        }

        func date(of name: String) -> String {
            "2026-12-0\(series[name]?.date ?? 0)T00:00:00Z"
        }

        var signals: OPDSRefreshSignals? {
            library.environment.opdsRefreshRecords[library.source.id]?.signals
        }

        func entries() async throws -> [String: StoredOPDSEntry] {
            let entries = try await library.environment.catalogStore.opdsEntries(sourceID: library.source.id)
            return Dictionary(uniqueKeysWithValues: entries.map { ($0.entry.title, $0) })
        }

        var record: OPDSRefreshRecord? {
            library.environment.opdsRefreshRecords[library.source.id]
        }

        func books(of name: String) throws -> [String] {
            try library.volumeIDs(inSeries: name)
        }

        /// What Info says of quick refresh so many hours from now, in this launch of the app or in `another`.
        func quickRefresh(inHours hours: Double = 0, in another: AppEnvironment? = nil) -> OPDSSourceInfo.Row? {
            (another ?? library.environment).opdsSourceInfo(of: library.source, now: Date() + hours * 3600)
                .sections.flatMap(\.rows).first { $0.title == "Quick refresh" }
        }

        /// The app after a new start, as iOS would leave it if it closed the app now.
        func relaunched() -> AppEnvironment {
            AppEnvironment(
                database: library.environment.database, userDefaults: library.defaults, urlSession: CatalogServer.session()
            )
        }

        /// Reads until the dates are proven.
        mutating func proveDates() async throws {
            try await library.refresh()
            for name in ["a", "b", "c"] {
                addBook(to: name)
                try await library.refresh()
            }
            try #require(signals?.date == .proven)
        }

        func refreshInFull() async throws {
            library.environment.noteFullReadIsDue(of: library.source)
            try await library.refresh()
        }

        /// Refreshes by itself, as the app does when it comes back.
        func refreshByItself(inHours hours: Double) async throws {
            try await library.comeBack(now: Date() + hours * 3600)
        }

        /// The paths that a refresh asks for, in alphabetical order.
        func paths(of refresh: () async throws -> Void) async throws -> [String] {
            let count = library.server.requests.count
            try await refresh()
            return library.server.requests.dropFirst(count).compactMap { $0.url?.path }.sorted()
        }

        /// Refreshes for a person, with the clock of the answers that say that a book is gone so many minutes on.
        func refresh(atMinute minute: Double) async throws {
            library.environment.clockOfGoneBooks = { Date(timeIntervalSince1970: 1_000_000 + minute * 60) }
            try await library.refresh()
        }

        /// The paths that a refresh asks for the headers of, in order.
        func lookups(of refresh: () async throws -> Void) async throws -> [String] {
            let count = library.server.requests.count
            try await refresh()
            return library.server.requests.dropFirst(count).filter { $0.httpMethod == "HEAD" }.compactMap { $0.url?.path }
        }

        func lookups(atMinute minute: Double) async throws -> [String] {
            try await lookups { try await refresh(atMinute: minute) }
        }

        func refreshInFull(atMinute minute: Double) async throws {
            library.environment.noteFullReadIsDue(of: library.source)
            try await refresh(atMinute: minute)
        }

        /// Opens a book that a feed names, as a person does with a hit of a search, and closes it again. An open book would
        /// stay whatever a refresh makes of it. `name` is the series on whose page it was found, if any.
        func open(_ book: String, from path: String, onPageOf name: String? = nil) async throws {
            let (environment, source) = (library.environment, library.source)
            let (_, feed) = try await environment.makeOPDSAdapter()
                .detectAndFetchFeed(url: library.server.url(path), authHeader: environment.authHeader(for: source))
            let publication = try #require(feed.publications.first { $0.title == book })
            try await environment.openOPDSPublication(
                publication, source: source, from: name.map {
                    OPDSSeriesList(series: OPDSSeriesContext(id: $0, title: $0, coverURL: nil), books: [], nextPage: nil)
                }
            )
            let opened = try #require(environment.activeReaderSession?.volume)
            try #require(opened.id == library.volumeID(book))
            environment.finishReaderSession(seriesID: opened.seriesID)
        }

        private func session(of book: String) throws -> ReaderSession {
            let volume = try #require(try library.environment.catalogStore.fetchVolume(id: library.volumeID(book)))
            return library.environment.makeReaderSession(volume: volume)
        }

        /// Chooses as a reader does that has the book open.
        func choose(_ direction: ReadingDirection, for book: String) throws {
            try #require(library.environment.applyReaderSessionDirection(direction, for: session(of: book)))
        }

        /// What a person has chosen that goes for this book, if anything.
        func direction(of book: String) throws -> ReadingDirection? {
            try session(of: book).directionChoice.override
        }

        /// Has the root name an address to search at as well.
        func serveSearch(at path: String) {
            library.server["/opds"] = CatalogServer.atom([
                CatalogServer.atomList("All Series", "/opds/series"),
                newestPages.isEmpty ? "" : CatalogServer.atomList("Latest Books", "/books/latest"),
                #"<link rel="search" type="application/atom+xml" href="\#(path)?q={searchTerms}"/>"#,
            ])
        }

        var searchPath: String? {
            guard case .template(let address) = library.environment.opdsSearchSupport[library.source.id] else { return nil }
            return URL(string: String(address.prefix { $0 != "?" }))?.path
        }

        func firstSeen(_ book: String) async throws -> Date? {
            try await library.environment.catalogStore
                .opdsVolumesFirstSeen(sourceID: library.source.id)[library.volumeID(book)]
        }

        func notedAsGone() async throws -> [String] {
            try await library.environment.catalogStore.opdsSightings(sourceID: library.source.id).filter(\.isNotedAsGone)
                .map { String($0.volumeID.dropFirst(library.volumeID("").count)) }
        }

        /// The paths that a full read asks for, but for the newest books. A list of series with dates is looked at twice.
        var allPaths: [String] {
            let hasDates = series.values.contains { $0.text != "" }
            return (["/opds", "/opds/series"] + (hasDates ? ["/opds/series"] : []) + series.keys.map { "/series/\($0)" })
                .sorted()
        }

        func cancel(_ refresh: RefreshUnderWay) async throws {
            library.environment.cancelRefresh(of: library.source)
            let result = try await refresh.end()
            #expect(throws: CancellationError.self) { try result.get() }
        }
    }

    @Test("Three refreshes, each with a book in another series, prove the dates of a server")
    func learnsFromRefreshes() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.library.refresh()
        #expect(shelf.signals?.fullReads == 1)
        for (count, name) in ["a", "b", "c"].enumerated() {
            #expect(shelf.signals?.seriesWithMovedDate.count == count)
            #expect(shelf.signals?.date == .unknown)
            shelf.addBook(to: name)
            try await shelf.library.refresh()
        }
        #expect(shelf.signals?.best == .date)
        #expect(shelf.signals?.fullReads == 4)

        let entries = try await shelf.entries()
        #expect(entries.count == 4)
        #expect(entries["a"]?.volumeIDs == [shelf.library.volumeID("a-1"), shelf.library.volumeID("a-2")])
        #expect(entries["a"]?.entry.updated == shelf.date(of: "a"))
        #expect(entries.values.allSatisfy { $0.booksReadAt == shelf.signals?.lastFullReadAt })
        // The next launch knows it as well.
        let relaunched = AppEnvironment(
            database: shelf.library.environment.database, userDefaults: shelf.library.defaults,
            urlSession: CatalogServer.session()
        )
        #expect(relaunched.opdsRefreshRecords[shelf.library.source.id]?.signals == shelf.signals)
    }

    @Test("The list of newest books is compared with the books since the last full read, also those in no series")
    func learnsFromNewestBooks() async throws {
        var shelf = try await Shelf(["a", "b"])
        shelf.serve(newest: ["b-1", "a-1", "loose"])
        try await shelf.library.refresh()
        #expect(shelf.signals?.newBooksListed == 0)
        shelf.addBook(to: "a")
        shelf.addBook(to: "a")
        shelf.serve(newest: ["a-3", "a-2", "b-1", "a-1", "loose"])
        try await shelf.library.refresh()
        #expect(shelf.signals?.newBooksListed == 2)
        try await shelf.library.refresh()
        #expect(shelf.signals?.newBooksListed == 2)
        shelf.addBook(to: "b")
        shelf.serve(newest: ["b-2", "a-3", "a-2", "b-1", "a-1", "loose"])
        try await shelf.library.refresh()
        #expect(shelf.signals?.newest == .proven)
        #expect(shelf.signals?.newestNamesSeries == false)

        shelf.addBook(to: "b")
        try await shelf.refreshInFull()
        #expect(shelf.signals?.newest == .proven)
        shelf.addBook(to: "b")
        shelf.serve(newest: ["b-2", "a-3", "a-2", "b-1", "a-1", "loose"])
        try await shelf.refreshInFull()
        #expect(shelf.signals?.newest == .lost)
    }

    @Test("Dates that are the time of the request are left out of what is stored")
    func datesOfTheRequest() async throws {
        let shelf = try await Shelf(["a", "b"])
        shelf.serve(dateOfAll: "2026-12-26T10:00:00Z")
        let list = shelf.library.server.hold("/opds/series")
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await list.reached()
        // The answer that is held back is the one from before. The second look gets this one.
        shelf.serve(dateOfAll: "2026-12-26T10:00:02Z")
        list.open()
        try await refresh.end().get()
        #expect(shelf.library.server.requestCount(for: "/opds/series") == 2)
        #expect(shelf.signals?.date == .lost)
        let entries = try await shelf.entries()
        #expect(entries.count == 2)
        #expect(entries.values.allSatisfy { $0.entry.updated == nil && $0.booksReadAt != nil })

        // The second look of the next refresh fails, which leaves the answer as it was.
        shelf.serve()
        let listAgain = shelf.library.server.hold("/opds/series")
        let next = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await listAgain.reached()
        shelf.library.server["/opds/series"] = .status(500)
        listAgain.open()
        try await next.end().get()
        #expect(shelf.signals?.fullReads == 2)
        #expect(shelf.signals?.datesAreOfTheRequest == true)
        #expect(shelf.signals?.date == .lost)
        #expect(try await shelf.entries().values.allSatisfy { $0.entry.updated == nil })
    }

    @Test("What a refresh has lost is saved before its books, and what it has gained after them", arguments: [false, true])
    func lossesAreSavedFirst(isLoss: Bool) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        let before = shelf.signals
        shelf.addBook(to: "d", movesDate: !isLoss)
        let save = try await shelf.library.environment.holdSaves(ofSeries: "d")
        let refresh = RefreshUnderWay { [shelf] in try await shelf.refreshInFull() }
        await save.reached()
        #expect(shelf.signals?.date == (isLoss ? .lost : .proven))
        #expect((shelf.signals == before) == !isLoss)
        try await shelf.cancel(refresh)
        #expect(shelf.signals?.date == (isLoss ? .lost : .proven))
        #expect(shelf.library.environment.opdsRefreshRecords[shelf.library.source.id]?.cancelledAt != nil)
    }

    @Test("A first read that loses a signal makes no record before its books are stored")
    func firstReadSavesNothingAhead() async throws {
        var shelf = try await Shelf(["a", "b"])
        shelf.setCount(7, of: "a")
        let (environment, source) = (shelf.library.environment, shelf.library.source)
        let save = try await environment.holdSaves(ofSeries: "b")
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await save.reached()
        #expect(environment.opdsRefreshRecords[source.id] == nil)
        save.open()
        try await refresh.end().get()
        #expect(shelf.signals?.count == .lost)
    }

    /// Serves one series with a date that never moves, so that a book of it that is taken for a new one loses the dates.
    private func serveAlpha(
        _ numbers: [Int], newest: [[Int]] = [], on server: CatalogServer, withBooksAt address: String = ""
    ) {
        func books(_ numbers: [Int], next: String? = nil) -> CatalogServer.Answer {
            .feed(CatalogServer.feed(
                volumes: numbers.map { Book($0, "Volume \($0)", series: "Alpha").entry(below: address) }, next: next
            ))
        }
        let links = [("All Series", "/opds/series")] + (newest.isEmpty ? [] : [("Recently added", "/opds/new")])
        server["/opds"] = .feed(CatalogServer.feed(volumes: [], links: links))
        server["/opds/series"] = CatalogServer.atom([
            """
            <entry><title>Alpha</title><id>Alpha</id><updated>2026-12-01T00:00:00Z</updated>
             <link rel="subsection" type="application/atom+xml;profile=opds-catalog" href="/series/Alpha"/></entry>
            """,
        ])
        for (page, numbers) in newest.enumerated() {
            let next = page + 1 < newest.count ? "/opds/new?page=\(page + 1)" : nil
            server["/opds/new" + (page > 0 ? "?page=\(page)" : "")] = books(numbers, next: next)
        }
        server["/series/Alpha"] = books(numbers)
    }

    @Test("Books that the library recognises at another address are not new")
    func movedBooksAreNotNew() async throws {
        let library = try await MovingLibrary()
        library.environment.opdsCrawlPatience = .withoutPauses
        var signals: OPDSRefreshSignals? { library.environment.opdsRefreshRecords[library.source.id]?.signals }
        let addresses = [library.server, library.newServer].map { "http://\($0.host):25600/files" }
        serveAlpha([1], on: library.server, withBooksAt: addresses[0])
        try await library.refresh()
        serveAlpha([1, 2, 3, 4], newest: [[4, 3, 2]], on: library.server, withBooksAt: addresses[0])
        try await library.refresh()
        #expect(signals?.date == .lost)
        #expect(signals?.best == .newestWithSeries)

        // Before the books are saved they look new, and the list lacks one of them.
        let before = try library.volumes().mapValues(\.id)
        serveAlpha([1, 2, 3, 4], newest: [[4, 3, 2]], on: library.server, withBooksAt: addresses[1])
        try await library.refresh()
        let after = try library.volumes()
        #expect(after.mapValues(\.id) == before)
        #expect(after.values.allSatisfy { $0.editions.first?.remoteURL?.host == library.newServer.host })
        #expect(signals?.fullReads == 3)
        #expect(signals?.date == .unknown)
        #expect(signals?.best == .newestWithSeries)
    }

    @Test("A loss that shows only once the library has the books is saved before the entries")
    func lossBehindMovedBooksIsSavedBeforeTheEntries() async throws {
        let library = try await MovingLibrary()
        library.environment.opdsCrawlPatience = .withoutPauses
        var signals: OPDSRefreshSignals? { library.environment.opdsRefreshRecords[library.source.id]?.signals }
        let addresses = [library.server, library.newServer].map { "http://\($0.host):25600/files" }
        serveAlpha([1], on: library.server, withBooksAt: addresses[0])
        try await library.refresh()
        serveAlpha([1, 2, 3, 4], newest: [[4, 3, 2]], on: library.server, withBooksAt: addresses[0])
        try await library.refresh()
        try #require(signals?.newest == .proven)

        // All look new before they are saved. Afterwards the first page has no new book, and the fifth is behind it.
        serveAlpha([1, 2, 3, 4, 5], newest: [[4, 3, 2], [5, 1]], on: library.server, withBooksAt: addresses[1])
        let books = try await library.environment.holdSaves(ofSeries: "Alpha")
        let entries = try await library.environment.holdEntries(of: "Alpha")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await books.reached()
        #expect(signals?.newest == .proven)
        books.open()
        await entries.reached()
        library.environment.cancelRefresh(of: library.source)
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(signals?.newest == .lost)
        #expect(signals?.fullReads == 2)
    }

    @Test("A book that becomes one with the volume it had before is not new")
    func joinedBookIsNotNew() async throws {
        let library = try await MovingLibrary()
        library.environment.opdsCrawlPatience = .withoutPauses
        serveAlpha([1, 2], on: library.server)
        try await library.refresh()
        let old = try library.volume("Alpha/Volume 1")
        let server = try await library.moveServer()
        serveAlpha([2], on: server)
        try await library.refresh()
        let new = try library.addTwin(of: old, on: server)
        serveAlpha([1, 2], on: server)
        try await library.refresh()
        #expect(try library.volume("Alpha/Volume 1").id == new.id)
        #expect(try library.allVolumes().count == 2)
        #expect(library.environment.opdsRefreshRecords[library.source.id]?.signals?.fullReads == 2)
        #expect(library.environment.opdsRefreshRecords[library.source.id]?.signals?.date == .unknown)
    }

    enum Cut: CaseIterable, Sendable {
        case books, entries
    }

    @Test("A save that is cancelled leaves no series that looks read without its new book", arguments: Cut.allCases)
    func cancelledSaveLosesNoSeries(cut: Cut) async throws {
        var shelf = try await Shelf(["a", "b", "c"])
        let environment = shelf.library.environment
        try await shelf.library.refresh()
        let before = try await shelf.entries()
        shelf.addBook(to: "a")
        shelf.addBook(to: "c")
        let save = switch cut {
        case .books: try await environment.holdSaves(ofSeries: "c")
        case .entries: try await environment.holdEntries(of: "c")
        }
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await save.reached()
        try await shelf.cancel(refresh)
        let after = try await shelf.entries()
        #expect(after.mapValues(\.entry) == before.mapValues(\.entry))
        #expect(after.mapValues(\.booksReadAt) == before.mapValues(\.booksReadAt))
        #expect(shelf.signals?.seriesWithMovedDate.isEmpty == true)

        save.open()
        try await shelf.library.refresh()
        #expect(try shelf.library.volumeIDs(inSeries: "a") == ["a-1", "a-2"])
        #expect(try shelf.library.volumeIDs(inSeries: "c") == ["c-1", "c-2"])
        #expect(try await shelf.entries()["c"]?.entry.updated == shelf.date(of: "c"))
        // The books that the cancelled save left in the library are still evidence.
        #expect(shelf.signals?.seriesWithMovedDate.count == 2)
    }

    enum Ending: CaseIterable, Sendable {
        case cancelled, failed
    }

    @Test("A book that a refresh found counts as found, also when that refresh ends before it is saved", arguments: Ending.allCases)
    func foundBookIsNoLongerMissed(ending: Ending) async throws {
        var shelf = try await Shelf(["a", "b"])
        let environment = shelf.library.environment
        shelf.addBook(to: "a")
        try await shelf.library.refresh()
        shelf.removeBook(from: "a")
        try await shelf.library.refresh()
        #expect(try shelf.library.volumeIDs(inSeries: "a") == ["a-1", "a-2"])

        shelf.addBook(to: "a")
        let signals = shelf.signals
        switch ending {
        case .cancelled:
            let save = try await environment.holdEntries(of: "b")
            let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
            await save.reached()
            try await shelf.cancel(refresh)
            save.open()
        case .failed:
            try await environment.failEntries(true)
            await #expect(throws: DatabaseError.self) { try await shelf.library.refresh() }
            try await environment.failEntries(false)
        }
        // The found book is all that is taken over from it.
        #expect(shelf.signals == signals)

        shelf.removeBook(from: "a")
        try await shelf.library.refresh()
        #expect(try shelf.library.volumeIDs(inSeries: "a") == ["a-1", "a-2"])
        try await shelf.library.refresh()
        #expect(try shelf.library.volumeIDs(inSeries: "a") == ["a-1"])
    }

    @Test("Entries that cannot be saved fail the refresh like its books")
    func entriesThatCannotBeSaved() async throws {
        let shelf = try await Shelf(["a"])
        let environment = shelf.library.environment
        try await environment.failEntries(true)
        await #expect(throws: DatabaseError.self) { try await shelf.library.refresh() }
        let record = environment.opdsRefreshRecords[shelf.library.source.id]
        #expect(record?.problem?.kind == .failed)
        #expect(record?.signals == nil)
    }

    enum Edit: CaseIterable, Sendable {
        case betweenRefreshes, duringAQuickRead, duringTheBooks, duringTheEntries
    }

    @Test("An edit of the source forgets what was proven, also when a refresh is under way", arguments: Edit.allCases)
    func editForgetsWhatWasProven(edit: Edit) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        let (environment, source) = (shelf.library.environment, shelf.library.source)
        try await shelf.proveDates()
        #expect(try await shelf.entries().count == 4)
        shelf.addBook(to: "d", movesDate: edit == .duringAQuickRead)
        let step: CatalogServer.Gate? = switch edit {
        case .betweenRefreshes: nil
        case .duringAQuickRead: shelf.library.server.hold("/series/d")
        case .duringTheBooks: try await environment.holdSaves(ofSeries: "d")
        case .duringTheEntries: try await environment.holdEntries(of: "d")
        }
        var refresh: RefreshUnderWay?
        if let step {
            refresh = RefreshUnderWay { [shelf] in
                if edit == .duringAQuickRead { try await shelf.library.refresh() } else { try await shelf.refreshInFull() }
            }
            await step.reached()
        }
        try await environment.saveSource(
            existingID: source.id, kind: .opds, name: source.name, baseURL: shelf.library.server.url("/opds/other"),
            sourceCredentials: nil, replaceCredentials: false
        )
        if let refresh {
            let result = try await refresh.end()
            #expect(throws: CancellationError.self) { try result.get() }
        }
        #expect(environment.opdsRefreshRecords[source.id] == nil)
        #expect(try await shelf.entries().isEmpty)
        step?.open()
    }

    /// The last read of the database before the evidence is worked out.
    enum Look: String, CaseIterable, Sendable {
        case beforeTheBooks = "SELECT volumeID, foundAt FROM opds_volume_sightings"
        case afterTheBooks = "FROM downloads d"
    }

    @Test("An edit while the evidence is worked out leaves the first read no signals of the address from before", arguments: Look.allCases)
    func editWhileTheEvidenceIsWorkedOut(look: Look) async throws {
        var shelf = try await Shelf(["a", "b"])
        let (environment, source) = (shelf.library.environment, shelf.library.source)
        shelf.library.server["/series/b"] = .status(500)
        try await shelf.library.refresh()
        try #require(environment.opdsRefreshRecords[source.id]?.isOnFirstRead == true)
        shelf.setCount(7, of: "a")
        let read = try await environment.holdReads(with: look.rawValue)
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await read.reached()
        read.open()
        // Waits for the end of that read without leaving the main actor, so that the refresh goes on only after this has
        // asked for the edit, and the edit comes before what the refresh does with the evidence.
        #expect(try environment.catalogStore.hasSeries(sourceID: source.id))
        try await environment.saveSource(
            existingID: source.id, kind: .opds, name: source.name, baseURL: shelf.library.server.url("/opds/other"),
            sourceCredentials: nil, replaceCredentials: false
        )
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(environment.opdsRefreshRecords[source.id]?.isOnFirstRead == true)
        #expect(environment.opdsRefreshRecords[source.id]?.signals == nil)
    }

    // MARK: - Quick refreshes

    @Test("Once dates are proven, a refresh reads the lists of the series whose dates moved alone", arguments: [false, true])
    func quickByDate(wasAskedFor: Bool) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        #expect(try await shelf.paths { try await shelf.library.refresh() } == shelf.allPaths)
        for name in ["a", "b", "c"] {
            shelf.addBook(to: name)
            #expect(try await shelf.paths { try await shelf.library.refresh() } == shelf.allPaths)
        }
        try #require(shelf.signals?.best == .date)
        func refresh(inHours hours: Double) async throws {
            if wasAskedFor { try await shelf.library.refresh() } else { try await shelf.refreshByItself(inHours: hours) }
        }
        let before = try await shelf.entries()
        #expect(try await shelf.paths { try await refresh(inHours: 1) } == ["/opds", "/opds/series"])
        shelf.addBook(to: "d")
        #expect(try await shelf.paths { try await refresh(inHours: 2) } == ["/opds", "/opds/series", "/series/d"])
        #expect(try shelf.books(of: "d") == ["d-1", "d-2"])
        #expect(shelf.library.seriesTitles == ["a", "b", "c", "d"])
        #expect(shelf.signals?.fullReads == 4)
        #expect(shelf.record?.problem == nil && shelf.record?.wait == 15 * 60)
        // The book is stored, so the next one leaves the series out again.
        #expect(try await shelf.paths { try await refresh(inHours: 3) } == ["/opds", "/opds/series"])
        let after = try await shelf.entries()
        #expect(after["d"]?.entry.updated == shelf.date(of: "d"))
        #expect(after["a"]?.booksReadAt == before["a"]?.booksReadAt)
    }

    @Test("Once counts are proven, a refresh reads the series whose counts changed alone")
    func quickByCount() async throws {
        var shelf = try await Shelf(["a", "b", "c"]) { ($0.text, $0.hasRightCount) = ("", true) }
        for _ in 1...2 { try await shelf.library.refresh() }
        try #require(shelf.signals?.best == .count)
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/opds", "/opds/series"])
        shelf.addBook(to: "b")
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/opds", "/opds/series", "/series/b"])
        #expect(try shelf.books(of: "b") == ["b-1", "b-2"])
        #expect(shelf.signals?.best == .count)
    }

    /// Reads until a list of newest books is proven, which names the series of the books or not. It is the only signal.
    /// Before the last read each series has so many books.
    private func shelfWithNewestBooks(namesSeries: Bool, books: Int = 1) async throws -> Shelf {
        var shelf = try await Shelf(["a", "b", "c"]) { ($0.text, $0.books) = ("", books) }
        let old = [("c-1", "c"), ("b-1", "b"), ("a-1", "a")]
        shelf.setNewest([old])
        try await shelf.library.refresh()
        for name in ["a", "b", "c"] { shelf.addBook(to: name) }
        let new = books + 1
        shelf.setNewest([[("c-\(new)", "c"), ("b-\(new)", "b"), ("a-\(new)", namesSeries ? "a" : nil)] + old])
        try await shelf.library.refresh()
        try #require(shelf.signals?.best == (namesSeries ? .newestWithSeries : .newest))
        return shelf
    }

    @Test("Once newest books that name their series are proven, a refresh reads those series alone")
    func quickByNewestBooks() async throws {
        var shelf = try await shelfWithNewestBooks(namesSeries: true)
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/books/latest", "/opds", "/opds/series"])
        shelf.addBook(to: "b")
        shelf.setNewest([[("b-3", "b"), ("c-2", "c")]])
        let paths = try await shelf.paths { try await shelf.library.refresh() }
        #expect(paths == ["/books/latest", "/opds", "/opds/series", "/series/b"])
        #expect(try shelf.books(of: "b") == ["b-1", "b-2", "b-3"])
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/books/latest", "/opds", "/opds/series"])
        #expect(shelf.signals?.best == .newestWithSeries)
    }

    @Test("Newest books without their series tell that nothing is new, and lead to a full read when something is")
    func nothingNewByNewestBooks() async throws {
        var shelf = try await shelfWithNewestBooks(namesSeries: false)
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/books/latest", "/opds", "/opds/series"])
        #expect(shelf.signals?.fullReads == 2)

        shelf.addBook(to: "b")
        shelf.setNewest([[("b-3", nil), ("c-2", "c")]])
        // Held at the last list, when the full read is under way.
        let list = shelf.library.server.hold("/series/c")
        let entries = try await shelf.entries()
        let count = shelf.library.server.requests.count
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await list.reached()
        #expect(shelf.library.environment.readsUnderWay.count == 1)
        #expect(try await shelf.entries().mapValues(\.booksReadAt) == entries.mapValues(\.booksReadAt))
        // It would still be due if it were cut off here.
        #expect(shelf.record?.needsFullRead == true)
        list.open()
        try await refresh.end().get()
        let paths = shelf.library.server.requests.dropFirst(count).compactMap { $0.url?.path }
        #expect(paths.prefix(3) == ["/opds", "/books/latest", "/opds"])
        #expect(paths.sorted() == (shelf.allPaths + ["/opds", "/books/latest", "/books/latest"]).sorted())
        #expect(try shelf.books(of: "b") == ["b-1", "b-2", "b-3"])
        #expect(shelf.record?.needsFullRead == nil && shelf.signals?.fullReads == 3)
        // The wait is that of a full read, which had six lists.
        #expect(shelf.record?.wait == 24)
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/books/latest", "/opds", "/opds/series"])
    }

    @Test("A new book behind those of another series is found by the next refresh, though this one missed it", arguments: [
        "the list that names its series fails", "the list of its series lacks it",
    ])
    func newBookBehindOthers(reason: String) async throws {
        var shelf = try await shelfWithNewestBooks(namesSeries: true)
        shelf.putOnSecondPage(["b"])
        shelf.addBook(to: "a")
        shelf.setNewest([[("a-3", "a")], [("b-3", "b"), ("c-2", "c")]])
        if reason == "the list that names its series fails" {
            shelf.addBook(to: "b")
            shelf.library.server["/opds/series?page=2"] = .status(404)
        }
        try await shelf.library.refresh()
        #expect(try shelf.books(of: "a") == ["a-1", "a-2", "a-3"])
        #expect(try shelf.books(of: "b") == ["b-1", "b-2"])
        // Else it would show what a person or a crawl asked for.
        #expect(shelf.record?.needsFullRead == nil)

        if reason == "the list of its series lacks it" { shelf.addBook(to: "b") } else { shelf.serve() }
        try await shelf.library.refresh()
        #expect(try shelf.books(of: "b") == ["b-1", "b-2", "b-3"])
        #expect(try await shelf.paths { try await shelf.library.refresh() }.filter { $0.hasPrefix("/series/") }.isEmpty)
    }

    @Test("A save that is cut off between two series leaves the second one due, behind the new books of the first")
    func cutOffBehindNewestBooks() async throws {
        var shelf = try await shelfWithNewestBooks(namesSeries: true)
        // As many as one step of the save takes, so that the next series is in another one.
        shelf.addBook(to: "a", count: 200)
        shelf.addBook(to: "b")
        shelf.setNewest([(3...202).reversed().map { ("a-\($0)", "a") }, [("b-3", "b"), ("c-2", "c")]])
        let save = try await shelf.library.environment.holdEntries(of: "b")
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await save.reached()
        try await shelf.cancel(refresh)
        save.open()
        #expect(try await shelf.entries()["a"]?.volumeIDs.count == 202)
        // The library has the book already, but no refresh has noted that it found it.
        #expect(try await shelf.entries()["b"]?.volumeIDs.count == 2)
        try await shelf.library.refresh()
        #expect(try shelf.books(of: "b") == ["b-1", "b-2", "b-3"])
        #expect(try await shelf.entries()["b"]?.volumeIDs.count == 3)
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/books/latest", "/opds", "/opds/series"])
    }

    @Test("A full read that became due during a quick refresh is still due after it")
    func fullReadAskedForDuringTheSave() async throws {
        var shelf = try await shelfWithNewestBooks(namesSeries: true)
        shelf.addBook(to: "b")
        shelf.setNewest([[("b-3", "b"), ("c-2", "c")]])
        let environment = shelf.library.environment
        let save = try await environment.holdEntries(of: "b")
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await save.reached()
        environment.noteFullReadIsDue(of: shelf.library.source)
        save.open()
        try await refresh.end().get()
        #expect(shelf.record?.needsFullRead == true)
        #expect(shelf.record?.newBooksCanHide == nil)
    }

    @Test("When newest books take over from dates that failed, everything is read first")
    func newestBooksAfterDates() async throws {
        // A count that is wrong is no signal.
        var shelf = try await Shelf(["a", "b", "c", "d"]) { $0.count = 99 }
        var newest: [(book: String, series: String?)] = [("d-1", "d"), ("c-1", "c"), ("b-1", "b"), ("a-1", "a")]
        shelf.setNewest([newest])
        try await shelf.library.refresh()
        for name in ["a", "b", "c"] {
            shelf.addBook(to: name)
            newest.insert(("\(name)-2", name), at: 0)
            shelf.setNewest([newest])
            try await shelf.library.refresh()
        }
        try #require(shelf.signals?.best == .date && shelf.signals?.newest == .proven)

        shelf.addBook(to: "a")
        shelf.addBook(to: "b", movesDate: false)
        shelf.setNewest([[("a-3", "a")], [("b-3", "b")] + newest])
        try await shelf.library.refresh()
        #expect(try shelf.books(of: "a").count == 3 && shelf.books(of: "b").count == 2)

        // Its entry changes, so it is read, and shows that a book can come without another date.
        shelf.addBook(to: "c", movesDate: false)
        shelf.setCount(98, of: "c")
        shelf.setNewest([[("c-3", "c")], [("a-3", "a")], [("b-3", "b")] + newest])
        try await shelf.library.refresh()
        #expect(shelf.signals?.best == .newestWithSeries)
        try await shelf.library.refresh()
        #expect(try shelf.books(of: "b") == ["b-1", "b-2", "b-3"])
    }

    /// Reads until dates and newest books are proven, and returns the list of newest books, in which each names its series.
    private func proveDatesAndNewestBooks(of shelf: inout Shelf) async throws -> [(book: String, series: String?)] {
        var newest = shelf.series.keys.sorted().reversed().map { (book: "\($0)-1", series: String?.some($0)) }
        shelf.setNewest([newest])
        try await shelf.library.refresh()
        for name in ["a", "b", "c"] {
            shelf.addBook(to: name)
            newest.insert(("\(name)-2", name), at: 0)
            shelf.setNewest([newest])
            try await shelf.library.refresh()
        }
        try #require(shelf.signals?.date == .proven && shelf.signals?.newest == .proven)
        return newest
    }

    @Test("Where many series have no date, a refresh goes by the newest books, and reads a series whose date changed all the same")
    func newestBooksWhereDatesSayLittle() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d", "e"])
        shelf.setDate("1970-01-01T00:00:00Z", of: "e")
        let newest = try await proveDatesAndNewestBooks(of: &shelf)
        #expect(shelf.signals?.best == .newestWithSeries)
        let lists = ["/books/latest", "/opds", "/opds/series"]
        #expect(try await shelf.paths { try await shelf.library.refresh() } == lists)

        // Without a new book, as when one was replaced.
        shelf.setDate("2026-12-20T00:00:00Z", of: "d")
        #expect(try await shelf.paths { try await shelf.library.refresh() } == lists + ["/series/d"])
        shelf.setCount(7, of: "c")
        #expect(try await shelf.paths { try await shelf.library.refresh() } == lists + ["/series/c"])

        shelf.addBook(to: "e")
        shelf.setNewest([[("e-2", "e")] + newest])
        #expect(try await shelf.paths { try await shelf.library.refresh() } == lists + ["/series/e"])
        #expect(try shelf.books(of: "e") == ["e-1", "e-2"])
        #expect(try await shelf.paths { try await shelf.library.refresh() } == lists)
    }

    @Test("When series lose their dates, the newest books take over only with a full read, which finds a book that waited")
    func newestBooksAfterSeriesLostTheirDates() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        let newest = try await proveDatesAndNewestBooks(of: &shelf)
        #expect(shelf.signals?.best == .date)

        // The first page with a known book would end the list ahead of the book that the dates did not show.
        shelf.addBook(to: "a")
        shelf.addBook(to: "b", movesDate: false)
        shelf.setNewest([[("a-3", "a")], [("b-3", "b")] + newest])
        try await shelf.library.refresh()
        #expect(try shelf.books(of: "a").count == 3 && shelf.books(of: "b").count == 2)
        let none = "1970-01-01T00:00:00Z"
        for name in ["c", "d"] { shelf.setDate(none, of: name) }
        try await shelf.library.refresh()
        #expect(shelf.signals?.best == .date)
        #expect(try shelf.books(of: "b").count == 2)

        // Without a date the series takes nothing back, so only the number of such series changes the signal.
        shelf.setDate(none, of: "b")
        try await shelf.refreshInFull()
        #expect(shelf.signals?.date == .proven && shelf.signals?.best == .newestWithSeries)
        #expect(try shelf.books(of: "b") == ["b-1", "b-2", "b-3"])
        #expect(shelf.record?.needsFullRead == nil && shelf.record?.newBooksCanHide == nil)
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/books/latest", "/opds", "/opds/series"])
    }

    @Test("A full read that does not count is followed by another, which finds a new book behind those of the first", arguments: [false, true])
    func newBookBehindAFullReadThatDoesNotCount(countsLead: Bool) async throws {
        var shelf: Shelf
        if countsLead {
            // As many lists as it takes for 21 others to be no more than a tenth.
            shelf = try await Shelf(["a", "b", "c"] + (1...210).map { "s\($0)" }) { ($0.text, $0.hasRightCount) = ("", true) }
            shelf.setOtherLists(21)
            let old = [("c-1", "c"), ("b-1", "b"), ("a-1", "a")]
            shelf.setNewest([old])
            try await shelf.library.refresh()
            for name in ["a", "b", "c"] { shelf.addBook(to: name) }
            shelf.setNewest([[("c-2", "c"), ("b-2", "b"), ("a-2", "a")] + old])
            try await shelf.library.refresh()
            try #require(shelf.signals?.best == .count && shelf.signals?.newest == .proven)
            // The count of this one stands still from now on.
            shelf.removeCount(of: "b")
            shelf.setCount(2, of: "b")
        } else {
            shelf = try await shelfWithNewestBooks(namesSeries: true)
        }
        shelf.putOnSecondPage(["b"])
        let fullReads = try #require(shelf.signals?.fullReads)

        // That a limit was reached is the only reason for the full read, which ends it.
        shelf.setTooDeep(true)
        #expect(try await !shelf.paths { try await shelf.library.refresh() }.contains("/series/c"))
        try #require(shelf.record?.reachedLimit == true && shelf.record?.needsFullRead == nil)
        shelf.setTooDeep(false)
        shelf.addBook(to: "a")
        shelf.addBook(to: "b")
        shelf.setNewest([[("a-3", "a")], [("b-3", "b"), ("c-2", "c")]])
        shelf.library.server["/opds/series?page=2"] = .status(404)
        #expect(try await shelf.paths { try await shelf.library.refresh() }.contains("/series/c"))
        #expect(shelf.record?.reachedLimit == false && shelf.signals?.fullReads == fullReads)
        #expect(try shelf.books(of: "a").count == 3 && shelf.books(of: "b").count == 2)

        shelf.serve()
        try await shelf.library.refresh()
        #expect(try shelf.books(of: "b") == ["b-1", "b-2", "b-3"])
        #expect(shelf.signals?.fullReads == fullReads + 1 && shelf.record?.needsFullRead == nil)
        #expect(try await !shelf.paths { try await shelf.library.refresh() }.contains("/series/c"))
    }

    @Test("A book on a server that has no others here is not taken for one of a series that was left out")
    func copyOnAnotherServer() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        shelf.setFileHost("files.example", of: ["d"])
        shelf.setFileHost("other.example", of: ["a"])
        try await shelf.proveDates()
        shelf.addCopy(of: "d-1", from: "d", on: "mirror.example", to: "a")
        let paths = try await shelf.paths { try await shelf.library.refresh() }
        #expect(paths.filter { $0 == "/series/a" }.count == 2 && paths.contains("/series/d"))
        let addresses = ["files.example", "mirror.example"].map { Shelf.address(of: "d-1", on: $0) }
        #expect(try await shelf.idsByListing(addresses) == [addresses[0]: addresses[0], addresses[1]: addresses[1]])
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/opds", "/opds/series"])
    }

    @Test("Books whose server has another name now stay the same, though the refresh was to read what changed")
    func filesOnAnotherServer() async throws {
        let names = ["a", "b", "c", "d"]
        var shelf = try await Shelf(names)
        shelf.setFileHost("old.example", of: names)
        try await shelf.proveDates()
        shelf.setFileHost("new.example", of: names)
        shelf.addBook(to: "d")
        try await shelf.library.refresh()
        let books = ["a-1", "a-2", "b-1", "b-2", "c-1", "c-2", "d-1"]
        let old = books.map { Shelf.address(of: $0, on: "old.example") }
        let new = books.map { Shelf.address(of: $0, on: "new.example") }
        #expect(try await shelf.idsByListing(new) == Dictionary(uniqueKeysWithValues: zip(new, old)))
        #expect(try await shelf.idsByListing(old).isEmpty)
        #expect(try shelf.books(of: "d").count == 2)
    }

    @Test("A book that the library has only because someone opened it is a new one")
    func bookWithoutASightingIsNew() async throws {
        var shelf = try await shelfWithNewestBooks(namesSeries: true)
        for _ in 1...2 { shelf.addBook(to: "a") }
        // The page with the opened book would end the list if the book were known.
        shelf.setNewest([[("a-4", "a")], [("a-3", "a"), ("c-2", "c")]])
        try await shelf.open("a-4", from: "/books/latest")
        try #require(try shelf.books(of: "a") == ["a-1", "a-2", "a-4"])
        #expect(try await shelf.paths { try await shelf.library.refresh() }.contains("/series/a"))
        #expect(try shelf.books(of: "a") == ["a-1", "a-2", "a-3", "a-4"])
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/books/latest", "/opds", "/opds/series"])
    }

    enum OpenedAs: CaseIterable, Sendable {
        case bookAlone, onlyBookOfASeries, oneOfTwoBooks
    }

    @Test("A book that someone opened comes into its series with a refresh of what changed, as with a full read", arguments: OpenedAs.allCases, [false, true])
    func openedBookComesIntoItsSeries(openedAs: OpenedAs, readsEverything: Bool) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        let (environment, source) = (shelf.library.environment, shelf.library.source)
        try await shelf.proveDates()
        shelf.addBook(to: "a")
        let page = openedAs == .bookAlone ? nil : "other"
        if openedAs == .oneOfTwoBooks {
            // It stays in the series that is left, because no list has it.
            shelf.library.server["/search"] = CatalogServer.atom([CatalogServer.atomBook("x")])
            try await shelf.open("x", from: "/search", onPageOf: page)
        }
        // The entry of the book does not say which series it is in.
        try await shelf.open("a-3", from: "/series/a", onPageOf: page)
        try #require(try shelf.books(of: "a") == ["a-1", "a-2"])
        try #require(shelf.library.seriesTitles == ["a", "b", "c", "d", page ?? "a-3"].sorted())
        try shelf.choose(.ltr, for: "a-3")

        let paths = try await shelf.paths { try await environment.refreshSource(source, everything: readsEverything) }
        #expect(paths == (readsEverything ? shelf.allPaths : ["/opds", "/opds/series", "/series/a"]))
        #expect(try shelf.books(of: "a") == ["a-1", "a-2", "a-3"])
        #expect(shelf.library.series("a")?.volumeCount == 3)
        #expect(shelf.library.seriesTitles == ["a", "b", "c", "d"] + (openedAs == .oneOfTwoBooks ? ["other"] : []))
        if openedAs == .oneOfTwoBooks {
            #expect(try shelf.books(of: "other") == ["x"] && shelf.library.series("other")?.volumeCount == 1)
            #expect(try shelf.direction(of: "x") == .ltr)
        }
        // The direction was chosen for the book by itself, or for the series that it was opened in. That one keeps it.
        #expect(try shelf.direction(of: "a-1") == nil && shelf.direction(of: "a-3") == nil)
        let choices = try environment.directionStore.choices(in: .local(sourceID: source.id))
        #expect(choices.count == (page == nil ? 0 : 1) && choices.values.allSatisfy { $0 == .ltr })
    }

    @Test("A refresh of what changed learns how the server is searched, and one that is cut off leaves that as it was", arguments: [
        false, true,
    ])
    func searchOfTheServer(isCutOffInAFullRead: Bool) async throws {
        var shelf: Shelf
        if isCutOffInAFullRead {
            shelf = try await shelfWithNewestBooks(namesSeries: false)
        } else {
            shelf = try await Shelf(["a", "b", "c", "d"])
            try await shelf.proveDates()
        }
        try #require(shelf.library.environment.opdsSearchSupport == [shelf.library.source.id: OPDSSearchSupport.none])
        shelf.serveSearch(at: "/search")
        #expect(try await !shelf.paths { try await shelf.library.refresh() }.contains { $0.hasPrefix("/series") })
        #expect(shelf.searchPath == "/search")

        if isCutOffInAFullRead { shelf.setNewest([[("a-9", nil)]]) }
        shelf.serveSearch(at: "/find")
        let list = shelf.library.server.hold("/opds/series")
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await list.reached()
        try await shelf.cancel(refresh)
        list.open()
        #expect(shelf.searchPath == "/search")

        try await shelf.library.environment.refreshSource(shelf.library.source, everything: true)
        #expect(shelf.searchPath == "/find")
    }

    @Test("Without a signal, refreshes that the app begins by itself go through all series in turn")
    func rotationReachesEverySeries() async throws {
        let names = (1...120).map { "s\($0)" }
        var shelf = try await Shelf(names) { $0.text = "" }
        for _ in 1...2 { try await shelf.library.refresh() }
        try #require(shelf.signals?.best == nil)
        for name in names { shelf.addBook(to: name) }
        var read: [String] = []
        for (refresh, count) in [50, 50, 50].enumerated() {
            let paths = try await shelf.paths { try await shelf.refreshByItself(inHours: Double(refresh + 1)) }
            #expect(paths.count == count + 2)
            read += paths.filter { $0.hasPrefix("/series/") }
        }
        #expect(Set(read) == Set(names.map { "/series/\($0)" }))
        #expect(try names.allSatisfy { try shelf.books(of: $0) == ["\($0)-1", "\($0)-2"] })
        #expect(shelf.signals?.fullReads == 2)
    }

    @Test("Without a signal, a refresh that a person asks for reads everything")
    func askedForWithoutASignalReadsEverything() async throws {
        let shelf = try await Shelf(["a", "b"]) { $0.text = "" }
        for _ in 1...3 {
            #expect(try await shelf.paths { try await shelf.library.refresh() } == shelf.allPaths)
        }
        // So few that a rotation reads all of them, and that is no full read.
        let fullReads = shelf.signals?.fullReads
        #expect(try await shelf.paths { try await shelf.refreshByItself(inHours: 1) } == shelf.allPaths)
        #expect(fullReads == 3 && shelf.signals?.fullReads == 3)
    }

    @Test("Where counts are the signal, a series without one is read each time")
    func seriesWithoutACountIsReadEachTime() async throws {
        let names = (0...9).map { "s\($0)" }
        var shelf = try await Shelf(names) { ($0.text, $0.hasRightCount) = ("", true) }
        shelf.removeCount(of: "s4")
        for _ in 1...2 { try await shelf.library.refresh() }
        try #require(shelf.signals?.best == .count)
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/opds", "/opds/series", "/series/s4"])
        shelf.addBook(to: "s4")
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/opds", "/opds/series", "/series/s4"])
        #expect(try shelf.books(of: "s4") == ["s4-1", "s4-2"])
    }

    @Test("Where dates are the signal, a series without one is read each time", arguments: ["", "1970-01-01T00:00:00Z"])
    func seriesWithoutADateIsReadEachTime(date: String) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d", "e", "f"])
        for name in ["d", "e"] { shelf.setDate(date, of: name) }
        try await shelf.proveDates()
        let paths = ["/opds", "/opds/series", "/series/d", "/series/e"]
        #expect(try await shelf.paths { try await shelf.library.refresh() } == paths)
        shelf.addBook(to: "e")
        #expect(try await shelf.paths { try await shelf.library.refresh() } == paths)
        #expect(try shelf.books(of: "e") == ["e-1", "e-2"])
        #expect(shelf.signals?.date == .proven)
    }

    @Test("Where dates are the signal, series of a date that many share are read each time", arguments: [49, 50])
    func seriesThatShareADateAreReadEachTime(count: Int) async throws {
        let shared = (1...count).map { "s\($0)" }
        var shelf = try await Shelf(["a", "b", "c"] + shared)
        for name in shared { shelf.setDate("2026-11-30T10:00:00Z", of: name) }
        try await shelf.proveDates()
        let read = count == 50 ? shared.map { "/series/\($0)" } : []
        let paths = (["/opds", "/opds/series"] + read).sorted()
        #expect(try await shelf.paths { try await shelf.library.refresh() } == paths)
        guard count == 50 else { return }
        shelf.addBook(to: "s7")
        #expect(try await shelf.paths { try await shelf.library.refresh() } == paths)
        #expect(try shelf.books(of: "s7") == ["s7-1", "s7-2"])
        #expect(shelf.signals?.best == .date)
    }

    @Test("A series that is left out counts as listed, and not as read")
    func unchangedEntriesCountAsListed() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        let before = try await shelf.entries()
        let start = Date()
        try await shelf.refreshByItself(inHours: 6 * 24)
        let listed = try await shelf.library.environment.database.dbQueue.read { db in
            try Double.fetchAll(db, sql: "SELECT listedAt FROM opds_series_entries")
        }
        // Without that they would go after 14 days.
        #expect(listed.count == 4)
        #expect(listed.allSatisfy { $0 >= start.timeIntervalSince1970 + 6 * 24 * 3600 })
        #expect(try await shelf.entries().mapValues(\.booksReadAt) == before.mapValues(\.booksReadAt))
    }

    @Test("A full read notes what the lists give")
    func notesTheFacts() async throws {
        var shelf = try await Shelf(["a", "b", "c"])
        shelf.setCount(1, of: "a")
        shelf.setCount(1, of: "b")
        try await shelf.library.refresh()

        let facts = try #require(shelf.record?.server)
        #expect(facts.version == .v1)
        let fullRead = try #require(facts.fullRead)
        #expect(fullRead.series == 3)
        #expect(fullRead.seriesWithDate == 3)
        #expect(fullRead.seriesWithCount == 2)
        #expect(fullRead.comics == 0)
        #expect(fullRead.linksToNewestBooks == false)
    }

    @Test("The facts count each series once by its address, and each comic by what the lists give of it")
    func countsTheFacts() {
        func reading(_ address: String, in library: String = "", updated: String? = nil, count: Int? = nil)
            -> OPDSSeriesReading {
            OPDSSeriesReading(
                entry: OPDSSeriesEntry(
                    libraryID: library, address: address, title: address, updated: updated, count: count
                ),
                volumeIDs: [], isWhole: true
            )
        }
        func book(_ id: String, _ kind: MediaKind = .comic, pages: Int = 0, streams: Bool = false) -> Volume {
            Volume(
                id: id, sourceID: "s", seriesID: "s", title: id, mediaKind: kind,
                editions: [Edition(
                    id: id, key: "default", label: "CBZ", pageCount: pages, isDefault: true, mediaKind: kind,
                    streamMetadata: streams ? OPDSStreamMetadata(pseStreamTemplate: "/p/{pageNumber}") : nil
                )]
            )
        }
        var facts = OPDSServerFacts()
        var index = OPDSLibraryIndex(
            series: [], volumes: [book("1", pages: 3, streams: true), book("2", pages: 2), book("3"), book("4", .epub)],
            editions: [], feedCount: 1, gaps: OPDSCrawlGaps(),
            readings: [
                reading("a", updated: "2026-12-01", count: 1), reading("a", in: "more", updated: "2026-12-01", count: 1),
                reading("b", updated: "1970-01-01T00:00:00Z"), reading("c"),
            ],
            hasReadAllLists: true, version: .v2, linksToNewestBooks: true
        )
        facts.note(index)
        #expect(facts.version == .v2)
        #expect(facts.fullRead == OPDSServerFacts.FullRead(
            series: 3, seriesWithDate: 1, seriesWithCount: 1, comics: 3, comicsThatStream: 1, comicsWithPageCount: 2,
            linksToNewestBooks: true
        ))

        // Neither counts as a full read, so what the last one gave stays.
        let noted = facts.fullRead
        index.hasReadAllLists = false
        index.readings = []
        facts.note(index)
        #expect(facts.fullRead == noted)
        facts.note(OPDSLibraryIndex(
            series: [], volumes: [], editions: [], feedCount: 1, gaps: OPDSCrawlGaps(), hasReadAllLists: true
        ))
        #expect(facts.fullRead == noted)
        #expect(facts.version == .v2)

        // The comics can be in the lists that failed, unless none did.
        func readsNoComic(failedFeeds: Int) -> OPDSLibraryIndex {
            OPDSLibraryIndex(
                series: [], volumes: [book("4", .epub)], editions: [], feedCount: 1,
                gaps: OPDSCrawlGaps(failedFeeds: failedFeeds), readings: [reading("a")], hasReadAllLists: true
            )
        }
        var unknown = OPDSServerFacts()
        unknown.note(readsNoComic(failedFeeds: 1))
        #expect(unknown.fullRead?.comics == 0)
        for (failedFeeds, comics) in [(1, (3, 1, 2)), (0, (0, 0, 0))] {
            facts.note(readsNoComic(failedFeeds: failedFeeds))
            #expect(facts.fullRead == OPDSServerFacts.FullRead(
                series: 1, seriesWithDate: 0, seriesWithCount: 0, comics: comics.0, comicsThatStream: comics.1,
                comicsWithPageCount: comics.2, linksToNewestBooks: nil
            ))
        }
    }

    @Test("A read of what changed leaves the facts of the last full read")
    func quickReadLeavesTheFacts() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        let before = try #require(shelf.record?.server?.fullRead)
        shelf.addBook(to: "d")
        try await shelf.library.refresh()
        try #require(shelf.record?.lastSync?.extent == .quick)
        #expect(shelf.record?.server?.fullRead == before)
    }

    @Test("The record says how much the last good refresh read")
    func saysHowMuchWasRead() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        func row() -> SourceResult? { shelf.library.environment.rowResult(of: shelf.library.source) }
        #expect(row() == nil)
        try await shelf.library.refresh()
        #expect(shelf.record?.lastSync?.extent == .everything)

        try await shelf.library.refresh()
        try await shelf.refreshByItself(inHours: 1)
        #expect(shelf.record?.lastSync?.extent == .some)

        try await shelf.proveDates()
        try await shelf.library.refresh()
        let good = try #require(shelf.record?.lastSync)
        #expect(good.extent == .quick)
        #expect(row() == .synced(good.endedAt, .quick))

        shelf.setTooDeep(true)
        try await shelf.refreshInFull()
        try #require(shelf.record?.problem?.kind == .partial)
        #expect(shelf.record?.lastSync == good)

        shelf.library.server["/opds"] = .status(500)
        try? await shelf.library.refresh()
        try #require(shelf.record?.problem?.kind == .failed)
        #expect(shelf.record?.lastSync == good)
        #expect(row() == .synced(good.endedAt, .quick))
    }

    @Test("A refresh from the row of a source says there how much it read")
    func rowSaysHowMuchWasRead() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        await shelf.library.environment.refreshForRow(of: shelf.library.source)
        let result = try #require(shelf.library.environment.sourceResults[shelf.library.source.id])
        // The time of the record, or the row would show another one after the next launch.
        let sync = try #require(shelf.record?.lastSync)
        #expect(result == .synced(sync.endedAt, .quick))
    }

    @Test(
        "Quick refresh is No while the newest books that it goes by are gone or fail, until they tell again",
        arguments: [(false, false), (false, true), (true, false), (true, true)]
    )
    func newestBooksThatNoLongerTell(fails: Bool, namesSeries: Bool) async throws {
        var shelf = try await shelfWithNewestBooks(namesSeries: namesSeries)
        func row(_ title: String) -> OPDSSourceInfo.Row? {
            shelf.library.environment.opdsSourceInfo(of: shelf.library.source).sections.flatMap(\.rows)
                .first { $0.title == title }
        }
        let (quick, newest) = (row("Quick refresh"), row("Newest books"))
        #expect(quick?.value == .state(namesSeries ? .yes : .some))
        #expect(newest?.value == .state(.yes))
        if fails { shelf.library.server["/books/latest"] = .status(500) } else { shelf.setNewest([]) }
        for _ in 1...2 {
            #expect(try await shelf.paths { try await shelf.library.refresh() }.contains("/series/a"))
        }
        // After a full read of its own as well, which did not try to tell.
        for isOwn in [false, true] {
            if isOwn { try await shelf.refreshInFull() }
            #expect(row("Quick refresh")?.value == .state(.no))
            #expect(row("Quick refresh")?.detail
                == "The last refreshes could not tell what changed, so the app read everything.")
            #expect(row("Newest books")?.value == .state(fails ? .yes : .no))
            #expect(shelf.signals?.newest == .proven)
        }

        shelf.setNewest([[("c-2", "c"), ("b-2", "b"), ("a-2", "a")]])
        #expect(try await !shelf.paths { try await shelf.library.refresh() }.contains("/series/a"))
        #expect(row("Quick refresh") == quick)
        try await shelf.refreshInFull()
        #expect(row("Newest books") == newest)
    }

    @Test(
        "A refresh that finds new books by the newest books could tell, however many in a row do", arguments: [false, true]
    )
    func newestBooksThatFindNewOnesEachTime(namesSeries: Bool) async throws {
        var shelf = try await shelfWithNewestBooks(namesSeries: namesSeries)
        let line = namesSeries
            ? "Reads the series of new books." : "Can tell when nothing is new. New books mean reading everything."
        #expect(shelf.quickRefresh()?.value == .state(namesSeries ? .yes : .some))
        shelf.library.server["/books/latest"] = .status(500)
        for _ in 1...2 { try await shelf.library.refresh() }
        #expect(shelf.quickRefresh()?.value == .state(.no))

        var newest: [(book: String, series: String?)] = [("c-2", "c")]
        for number in 3...5 {
            // A series that the app does not know needs a full read, though the list names it.
            let name = namesSeries ? "new \(number)" : "b"
            if namesSeries { shelf.addSeries(name) } else { shelf.addBook(to: name) }
            newest.insert(namesSeries ? ("\(name)-1", name) : ("b-\(number)", nil), at: 0)
            shelf.setNewest([newest])
            #expect(try await shelf.paths { try await shelf.library.refresh() }.contains("/series/a"))
            #expect(shelf.quickRefresh()?.value == .state(namesSeries ? .yes : .some), "\(number)")
            #expect(shelf.quickRefresh()?.detail == line, "\(number)")
        }
        #expect(shelf.signals?.fullReads == 7)
    }

    @Test("Full reads that are cut off again and again make Quick refresh No, until one is noted")
    func fullReadsThatAreCutOff() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        let (environment, source) = (shelf.library.environment, shelf.library.source)
        let byDates = "Reads the series whose date changed."
        let incomplete = "The last full read was not complete, so"
        let series = shelf.library.server.hold("/series/a")
        for turn in 1...3 {
            let hours = 169 + Double(turn)
            let read = RefreshUnderWay { [shelf] in try await shelf.refreshByItself(inHours: hours) }
            await series.reached()
            let during = shelf.quickRefresh(inHours: hours)
            #expect(during?.value == .state(turn < 3 ? .yes : .no), "\(turn)")
            #expect(during?.detail == (turn < 3
                ? "\(byDates) This refresh reads everything." : "\(incomplete) this refresh reads everything again."))
            // One that ends with the app is among them, and is not under way any more.
            let relaunched = shelf.quickRefresh(inHours: hours, in: shelf.relaunched())
            #expect(relaunched?.value == .state(turn < 2 ? .yes : .no), "\(turn)")
            if turn == 3 {
                series.open()
            } else {
                environment.cancelRefresh(of: source)
                #expect(shelf.quickRefresh(inHours: hours) == relaunched, "\(turn)")
            }
            try await read.end().get()
            if turn < 3 {
                #expect(shelf.quickRefresh(inHours: hours) == relaunched, "\(turn)")
                #expect(relaunched?.detail == (turn < 2
                    ? "\(byDates) The next refresh reads everything."
                    : "\(incomplete) the next refresh reads everything again."))
            }
        }
        #expect(shelf.quickRefresh(inHours: 173)?.value == .state(.yes))
        #expect(shelf.quickRefresh(inHours: 173)?.detail == byDates)
        #expect(shelf.record?.unfinishedFullReads == 0)
    }

    @Test("A request for everything changes nothing that Info says of quick refresh, unless it is cut off", arguments: [false, true])
    func requestForEverythingInInfo(duringAQuickRefresh: Bool) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        let before = shelf.quickRefresh()
        #expect(before?.value == .state(.yes) && before?.detail == "Reads the series whose date changed.")
        shelf.addBook(to: "d")
        let quick = server.hold("/series/d")
        var refreshes: [RefreshUnderWay] = []
        if duringAQuickRefresh {
            refreshes.append(RefreshUnderWay { await environment.refreshForRow(of: source) })
            await quick.reached()
            #expect(shelf.quickRefresh() == before)
        }
        let full = server.hold("/series/a")
        for _ in 1...2 {
            refreshes.append(RefreshUnderWay { await environment.refreshForRow(of: source, everything: true) })
            try await eventually("Nobody asks") { shelf.record?.needsFullRead == true }
            #expect(shelf.quickRefresh() == before)
        }
        await full.reached()
        #expect(shelf.quickRefresh() == before)
        // It is still due if the app ends now, and nobody asks any more.
        let due = "Reads the series whose date changed. The next refresh reads everything."
        #expect(shelf.quickRefresh(in: shelf.relaunched())?.detail == due)
        environment.cancelRefresh(of: source)
        #expect(shelf.quickRefresh()?.detail == due)
        for refresh in refreshes { try await refresh.end().get() }
        #expect(shelf.quickRefresh()?.value == .state(.yes) && shelf.quickRefresh()?.detail == due)

        // Now it was due before.
        let again = RefreshUnderWay { await environment.refreshForRow(of: source, everything: true) }
        await full.reached()
        #expect(shelf.quickRefresh()?.detail == "Reads the series whose date changed. This refresh reads everything.")
        for gate in [quick, full] { gate.open() }
        try await again.end().get()
        #expect(shelf.quickRefresh() == before)

        try await environment.refreshSource(source, everything: true)
        #expect(shelf.quickRefresh() == before && environment.fullReadsDueByRequest == [])
    }

    @Test("Info knows that a library which lost its series has all of them read, until that is done")
    func infoOfAnEmptiedLibrary() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        let (environment, source) = (shelf.library.environment, shelf.library.source)
        func quickRefresh() -> OPDSSourceInfo.Row? {
            environment.opdsSourceInfo(of: source).sections.flatMap(\.rows).first { $0.title == "Quick refresh" }
        }
        #expect(quickRefresh()?.value == .state(.yes))
        try await environment.database.dbQueue.write { try $0.execute(sql: "DELETE FROM series") }
        shelf.library.server["/opds"] = .status(500)
        await #expect(throws: (any Error).self) { try await shelf.library.refresh() }
        #expect(quickRefresh()?.value == .state(.no))
        #expect(quickRefresh()?.detail
            == "The last full read was not complete, so the next refresh reads everything again.")

        shelf.serve()
        // Comes after the record of the refresh, so an open Info has to hear of it.
        let isToldOfTheEnd = AppUITestBox(false)
        withObservationTracking { _ = environment.unfinishedFirstReads } onChange: { isToldOfTheEnd.set(true) }
        try await shelf.library.refresh()
        // Without the announcement of a full read. The dates are lost, because all books look new and none has moved.
        #expect(quickRefresh()?.detail == "The app goes through the series a few at a time.")
        #expect(isToldOfTheEnd.get())
    }

    @Test("The copied text of Info names nobody")
    func copiedTextNamesNobody() async throws {
        let shelf = try await Shelf(["Zebrafinch", "Quokka", "Narwhal"])
        try await shelf.library.refresh()
        let source = shelf.library.source
        let info = shelf.library.environment.opdsSourceInfo(of: source, locale: Locale(identifier: "en_GB"))
        let text = info.text(app: "1.2 (3)", system: "iOS 27.0")
        #expect(text.contains("3 series"))
        let host = try #require(source.baseURL?.host())
        for name in [source.name, host, "reader", "hunter2", "All Series", "Zebrafinch", "Quokka", "Narwhal"] {
            #expect(!text.localizedCaseInsensitiveContains(name), "\(name)")
        }
    }

    @Test("Facts that do not decode are dropped alone")
    func factsThatDoNotDecode() async throws {
        let shelf = try await Shelf(["a", "b", "c"])
        try await shelf.library.refresh()
        var record = try #require(shelf.record)
        record.noteCouldNotTell()
        record.noteFullReadBegins()
        var stored = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any]
        )
        for key in [
            "storedServer", "storedSync", "storedLastFullReadCounted", "storedRefreshesThatCouldNotTell",
            "storedUnfinishedFullReads",
        ] {
            try #require(stored[key] != nil, "\(key)")
            stored[key] = "x"
        }

        let decoded = try JSONDecoder().decode(
            OPDSRefreshRecord.self, from: JSONSerialization.data(withJSONObject: stored)
        )
        #expect(decoded.server == nil)
        #expect(decoded.lastSync == nil)
        #expect(decoded.lastFullReadCounted == nil)
        #expect(decoded.refreshesThatCouldNotTell == 0 && decoded.unfinishedFullReads == 0)
        #expect(decoded.signals == record.signals)
    }

    @Test("Everything is read once in a week")
    func weeklyFullRead() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        #expect(try await shelf.paths { try await shelf.refreshByItself(inHours: 167) } == ["/opds", "/opds/series"])
        #expect(try await shelf.paths { try await shelf.refreshByItself(inHours: 169) } == shelf.allPaths)
        #expect(try await shelf.paths { try await shelf.refreshByItself(inHours: 171) } == ["/opds", "/opds/series"])
    }

    @Test("When proven dates stop moving, the weekly read finds the book and no longer goes by them")
    func datesThatStop() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        shelf.addBook(to: "d", movesDate: false)
        try await shelf.library.refresh()
        #expect(try shelf.books(of: "d") == ["d-1"])
        #expect(shelf.signals?.best == .date)
        try await shelf.refreshByItself(inHours: 169)
        #expect(try shelf.books(of: "d") == ["d-1", "d-2"])
        #expect(shelf.signals?.date == .lost)
        // Nothing is proven now, and a rotation reads all of the few series.
        let paths = try await shelf.paths { try await shelf.refreshByItself(inHours: 170) }
        #expect(paths == ["/opds", "/opds/series", "/series/a", "/series/b", "/series/c", "/series/d"])
    }

    @Test("A quick refresh whose save is cut off leaves the series due that it did not reach", arguments: Cut.allCases)
    func cutOffQuickRefresh(cut: Cut) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        shelf.addBook(to: "b")
        shelf.addBook(to: "d")
        let environment = shelf.library.environment
        let save = switch cut {
        case .books: try await environment.holdSaves(ofSeries: "d")
        case .entries: try await environment.holdEntries(of: "d")
        }
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await save.reached()
        try await shelf.cancel(refresh)
        save.open()
        #expect(shelf.record?.needsFullRead == nil)
        let paths = try await shelf.paths { try await shelf.library.refresh() }
        #expect(paths.contains("/series/d") && !paths.contains("/series/a"))
        #expect(try shelf.books(of: "b") == ["b-1", "b-2", "b-3"])
        #expect(try shelf.books(of: "d") == ["d-1", "d-2"])
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/opds", "/opds/series"])
    }

    @Test("A notice of what a full read missed stays until the next one")
    func noticeOfAFullReadStays() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        // An entry without a file cannot be read.
        let entry = "<entry><title>Broken</title></entry>"
        shelf.library.server["/series/d"] = CatalogServer.atom([CatalogServer.atomBook("d-1"), entry])
        try await shelf.refreshInFull()
        let problem = try #require(shelf.record?.problem)
        #expect(problem.kind == .partial)
        let lastGoodAt = shelf.record?.lastGoodAt

        shelf.library.server["/opds"] = .status(500)
        await #expect(throws: (any Error).self) { try await shelf.library.refresh() }
        #expect(shelf.record?.problem?.kind == .failed)
        shelf.serve()
        #expect(try await shelf.paths { try await shelf.library.refresh() }.filter { $0 == "/opds/series" }.count == 1)
        #expect(shelf.record?.problem == problem && shelf.record?.isNotice == true)
        #expect(shelf.record?.lastGoodAt == lastGoodAt)
        try await shelf.refreshByItself(inHours: 169)
        #expect(shelf.record?.problem == nil)
    }

    @Test("A quick refresh neither counts a book as missed nor takes back that it was")
    func quickRefreshCountsNoMiss() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        shelf.addBook(to: "d", count: 20)
        try await shelf.library.refresh()
        shelf.removeBook(from: "a")
        try await shelf.refreshInFull()
        #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
        // It reads the list of b, which lacks a book, and leaves out that of a. The server has no files at all, which tells
        // nothing of the book.
        shelf.removeBook(from: "b")
        shelf.setDate("2026-12-09T00:00:00Z", of: "b")
        let files = ["/get/a-1", "/get/a-2", "/get/b-1"]
        for expected in [files + ["/opds", "/opds/series", "/series/b"], ["/opds", "/opds/series"]] {
            #expect(try await shelf.paths { try await shelf.library.refresh() } == expected)
        }
        #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
        try await shelf.refreshInFull()
        #expect(try shelf.books(of: "a") == ["a-1"])
        #expect(try shelf.books(of: "b") == ["b-1", "b-2"])
        try await shelf.refreshInFull()
        #expect(try shelf.books(of: "b") == ["b-1"])
    }

    @Test("A sign-in that expires during a quick refresh removes nothing, and makes nothing look read", arguments: [
        "/opds", "/opds/series", "/series/d",
    ])
    func expiredSignInDuringAQuickRefresh(path: String) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        let before = try await shelf.entries()
        let lists = try #require(shelf.record?.listsOfLastFullRead)
        shelf.addBook(to: "d")
        shelf.library.server[path] = .status(401)
        for _ in 1...3 { try? await shelf.library.refresh() }
        #expect(shelf.record?.isNotice == true)
        // Still what the next full read will ask for.
        #expect(shelf.record?.listsOfLastFullRead == lists)
        #expect(shelf.library.seriesTitles == ["a", "b", "c", "d"])
        #expect(try shelf.books(of: "a") == ["a-1", "a-2"] && shelf.books(of: "d") == ["d-1"])
        let after = try await shelf.entries()
        for name in ["a", "b", "c"] { #expect(after[name]?.booksReadAt == before[name]?.booksReadAt) }
        if path == "/series/d" {
            // Its new entry is stored as one whose books are still to be read.
            #expect(after["d"]?.entry.updated == shelf.date(of: "d"))
            #expect(after["d"]?.booksReadAt == nil)
        } else {
            // No list said anything of it.
            #expect(after["d"]?.entry == before["d"]?.entry)
            #expect(after["d"]?.booksReadAt == before["d"]?.booksReadAt)
        }

        shelf.serve()
        #expect(try await shelf.paths { try await shelf.library.refresh() } == ["/opds", "/opds/series", "/series/d"])
        #expect(try shelf.books(of: "d") == ["d-1", "d-2"])
    }

    @Test("A server that lists nothing for a moment has a full read follow at once")
    func emptyAnswerTellsNoChange() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        shelf.library.server["/opds/series"] = CatalogServer.atom([])
        let paths = try await shelf.paths { try await shelf.library.refresh() }
        #expect(paths.filter { $0 == "/opds" }.count == 2)
        #expect(shelf.record?.problem?.kind == .partial)
        #expect(shelf.library.seriesTitles == ["a", "b", "c", "d"])
        // None was found, so it is still due.
        shelf.serve()
        #expect(try await shelf.paths { try await shelf.library.refresh() } == shelf.allPaths)
        #expect(shelf.record?.problem == nil)
    }

    @Test("A library that lost the series of a source reads all of them, whatever is known of them")
    func emptiedLibraryIsReadInFull() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        try await shelf.library.environment.database.dbQueue.write { try $0.execute(sql: "DELETE FROM series") }
        #expect(try await shelf.paths { try await shelf.library.refresh() } == shelf.allPaths)
        #expect(shelf.library.seriesTitles == ["a", "b", "c", "d"])
    }

    @Test("A background task knows how many lists are to come only once everything is read")
    func listsToComeOfAQuickRefresh() async throws {
        var shelf = try await shelfWithNewestBooks(namesSeries: false)
        let (environment, server) = (shelf.library.environment, shelf.library.server)
        let system = FakeTaskSystem()
        environment.allowBackgroundRefresh(through: system)
        environment.backgroundRefresh.interval = .milliseconds(1)
        shelf.addBook(to: "b")
        shelf.setNewest([[("b-3", nil), ("c-2", "c")]])
        let (root, newest, series) = (server.hold("/opds"), server.hold("/books/latest"), server.hold("/series/a"))
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await root.reached()
        // Before the first list, because a task counts from where it begins.
        let task = system.begin()
        root.open()
        await newest.reached()
        // One of about 500.
        try await eventually("The root is not counted") { task.shows.last?.subtitle == "1 list read" }
        let quick = try #require(task.shows.last?.fraction)
        #expect(quick < 0.01)
        newest.open()
        await series.reached()
        try await eventually("The full read is not counted") { (task.shows.last?.fraction ?? 0) > 0.2 }
        series.open()
        try await refresh.end().get()
        #expect(task.ended == true)
    }

    // MARK: - Asked for while a source is read

    @Test("Read Everything Again reads what looks unchanged too, and settles what an earlier full read missed")
    func everythingAgain() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        // An entry without a file cannot be read.
        let entry = "<entry><title>Broken</title></entry>"
        shelf.library.server["/series/d"] = CatalogServer.atom([CatalogServer.atomBook("d-1"), entry])
        try await shelf.refreshInFull()
        shelf.serve()
        shelf.addBook(to: "a", movesDate: false)
        let paths = try await shelf.paths { try await shelf.library.refresh() }
        #expect(paths == ["/opds", "/opds/series", "/series/d"])
        #expect(shelf.record?.problem?.kind == .partial)

        let (environment, source) = (shelf.library.environment, shelf.library.source)
        let fullReads = try #require(shelf.signals?.fullReads)
        #expect(try await shelf.paths { await environment.refreshForRow(of: source, everything: true) } == shelf.allPaths)
        #expect(shelf.record?.problem == nil && environment.refreshNotices(for: .all).isEmpty)
        #expect(try shelf.books(of: "a") == ["a-1", "a-2", "a-3"])
        #expect(shelf.signals?.fullReads == fullReads + 1)
        #expect(shelf.record?.needsFullRead == nil)
    }

    @Test("Read Everything Again during a quick refresh takes its place, and stays one refresh")
    func everythingAgainDuringAQuickRefresh() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        shelf.addBook(to: "a", movesDate: false)
        shelf.addBook(to: "d")
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        let (count, fullReads) = (server.requestCount(for: "/opds"), try #require(shelf.signals?.fullReads))
        let quick = server.hold("/series/d")
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await quick.reached()
        let progress = try #require(environment.readProgress(of: source))
        let full = server.hold("/series/a")
        let asked = (1...2).map { _ in
            RefreshUnderWay { try await environment.refreshSource(source, everything: true) }
        }
        // Though the list that the quick read waits for has no answer yet.
        try await eventually("The quick read goes on") { server.requestCount(for: "/opds") == count + 2 }
        await full.reached()
        #expect(environment.readProgress(of: source) === progress)
        #expect(environment.canCancelRefresh(of: source))
        #expect(environment.opdsRefreshesAskedFor == [source.id])
        #expect(shelf.record?.cancelledAt == nil && shelf.record?.needsFullRead == true)
        #expect(refresh.result == nil && asked.allSatisfy { $0.result == nil })
        quick.open()
        full.open()
        for refresh in [refresh] + asked { try await refresh.end().get() }
        #expect(server.requestCount(for: "/opds") == count + 2)
        #expect(try shelf.books(of: "a") == ["a-1", "a-2", "a-3"] && shelf.books(of: "d") == ["d-1", "d-2"])
        #expect(shelf.signals?.fullReads == fullReads + 1)
        #expect(shelf.record?.cancelledAt == nil && shelf.record?.needsFullRead == nil && shelf.record?.problem == nil)
        #expect(!environment.isRefreshing(source) && environment.opdsRefreshesAskedFor == [])
        // The person ended the quick read, which might have told.
        #expect(shelf.record?.refreshesThatCouldNotTell == 0)
    }

    @Test("A refresh gives everything from when a person asks for it, also while the smaller read is still ending")
    func endsWithEverything() {
        let quick = OPDSReadUnderWay(kind: .quick(.date))
        #expect(!quick.endsWithEverything)
        #expect(!quick.noteRequest(forEverything: false) && !quick.endsWithEverything)
        #expect(quick.noteRequest(forEverything: true) && quick.kind != .full && quick.endsWithEverything)
        quick.beginFullRead()
        #expect(quick.endsWithEverything)

        let rotation = OPDSReadUnderWay(kind: .rotation)
        #expect(!rotation.endsWithEverything)
        #expect(rotation.noteRequest(forEverything: false) && rotation.endsWithEverything)
    }

    @Test("Everything can be asked for during a quick refresh, and then not again until it was read")
    func askingForEverythingOnce() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        shelf.addBook(to: "d")
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        #expect(!environment.isReadingEverything(of: source))
        let (quick, full) = (server.hold("/series/d"), server.hold("/series/a"))
        let isTold = AppUITestBox(false)
        func lookAtTheButton() {
            isTold.set(false)
            let isReadingEverything = withObservationTracking {
                environment.isReadingEverything(of: source)
            } onChange: {
                isTold.set(true)
            }
            #expect(!isReadingEverything && !isTold.get())
        }
        // What the button goes by is another thing before the read begins than during it.
        let refresh = RefreshUnderWay { await environment.refreshForRow(of: source) }
        // The read begins in a task that this refresh makes, so on the main actor it waits behind the next one. After a
        // yield it could have begun, because the way back from that goes over another thread.
        try await Task {
            try #require(environment.isRefreshing(source) && environment.opdsReadsUnderWay[source.id] == nil)
            lookAtTheButton()
        }.value
        try await eventually("The begin is not told") { isTold.get() }
        await quick.reached()
        lookAtTheButton()

        let asked = RefreshUnderWay { await environment.refreshForRow(of: source, everything: true) }
        await full.reached()
        #expect(environment.isReadingEverything(of: source) && isTold.get())
        quick.open()
        full.open()
        for refresh in [refresh, asked] { try await refresh.end().get() }
        #expect(!environment.isReadingEverything(of: source))

        let last = server.hold("/series/a")
        let again = RefreshUnderWay { await environment.refreshForRow(of: source, everything: true) }
        await last.reached()
        #expect(environment.isReadingEverything(of: source))
        last.open()
        try await again.end().get()
    }

    @Test("A full read that failed or was cancelled says so once it has ended, and can be asked for again")
    func problemOfAFullRead() async throws {
        let shelf = try await Shelf(["a", "b"])
        try await shelf.library.refresh()
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        #expect(environment.rowState(of: source).problem == nil)
        server["/opds"] = .status(500)
        await environment.refreshForRow(of: source, everything: true)
        let problem = try #require(environment.rowState(of: source).problem)
        #expect(problem.contains("could not be refreshed. The library shown may be out of date."))
        #expect(!environment.isReadingEverything(of: source))

        let root = server.hold("/opds")
        let again = RefreshUnderWay { await environment.refreshForRow(of: source, everything: true) }
        await root.reached()
        #expect(environment.rowState(of: source).problem == nil)
        root.open()
        try await again.end().get()
        #expect(environment.rowState(of: source).problem == problem)
        #expect(!environment.isReadingEverything(of: source) && environment.rowState(of: source).remark == nil)

        let held = server.hold("/opds")
        let cancelled = RefreshUnderWay { await environment.refreshForRow(of: source, everything: true) }
        await held.reached()
        environment.cancelRefresh(of: source)
        try await cancelled.end().get()
        #expect(environment.rowState(of: source).remark?.hasPrefix("Cancelled ") == true)
        held.open()
    }

    @Test("Info says when the last good refresh ended and what else to know of the last one, or its problem instead")
    func lastRefreshInInfo() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        // After a connection test, whose result is only for the row.
        func lastRefresh() -> SourceRowState? {
            environment.noteResult(.message("Connected"), of: source)
            return environment.lastRefreshState(of: source)
        }
        #expect(lastRefresh() == nil)

        func cancelARead() async throws -> SourceRowState {
            let root = server.hold("/opds")
            let cancelled = RefreshUnderWay { await environment.refreshForRow(of: source, everything: true) }
            await root.reached()
            environment.cancelRefresh(of: source)
            try await cancelled.end().get()
            root.open()
            return environment.rowState(of: source)
        }
        let firstRead = try await cancelARead()
        try #require(firstRead.remark != nil)
        #expect(lastRefresh() == .idle(result: nil, problem: nil, remark: firstRead.remark))

        try await shelf.proveDates()
        try await shelf.library.refresh()
        let good = try #require(shelf.record?.lastSync)
        let time = SourceResult.synced(good.endedAt, .quick)
        #expect(lastRefresh() == .idle(result: time, problem: nil, remark: nil))

        let afterACancel = try await cancelARead()
        try #require(afterACancel.problem == nil && afterACancel.remark != nil)
        #expect(lastRefresh() == .idle(result: time, problem: nil, remark: afterACancel.remark))

        server["/opds"] = .status(500)
        await environment.refreshForRow(of: source, everything: true)
        let problem = try #require(environment.rowState(of: source).problem)
        #expect(shelf.record?.lastSync == good)
        #expect(lastRefresh() == .idle(result: nil, problem: problem, remark: nil))

        let row = try await cancelARead()
        try #require(row.problem != nil && row.remark != nil)
        #expect(shelf.record?.lastSync == good)
        #expect(lastRefresh() == .idle(result: nil, problem: row.problem, remark: row.remark))
    }

    @Test("A person who refreshes during a rotation gets a full read in its place", arguments: [false, true])
    func refreshDuringARotation(isPull: Bool) async throws {
        let names = (1...60).map { "s\($0)" }
        let shelf = try await Shelf(names) { $0.text = "" }
        for _ in 1...2 { try await shelf.library.refresh() }
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        let list = server.hold("/opds/series")
        var asked: RefreshUnderWay?
        let paths = try await shelf.paths {
            let rotation = RefreshUnderWay { try await shelf.refreshByItself(inHours: 1) }
            await list.reached()
            let progress = try #require(environment.readProgress(of: source))
            asked = RefreshUnderWay {
                if isPull { await environment.refreshAllSources() } else { try await environment.refreshSource(source) }
            }
            await list.reached()
            #expect(environment.readProgress(of: source) === progress)
            #expect(environment.opdsRefreshesAskedFor == [source.id])
            #expect(shelf.record?.needsFullRead == true)
            #expect(rotation.result == nil && shelf.record?.cancelledAt == nil)
            list.open()
            try await rotation.end().get()
        }
        try await asked?.end().get()
        #expect(paths == (["/opds", "/opds", "/opds/series", "/opds/series"] + names.map { "/series/\($0)" }).sorted())
        #expect(shelf.signals?.fullReads == 3 && shelf.record?.needsFullRead == nil)
        #expect(shelf.record?.cancelledAt == nil && shelf.record?.problem == nil)
        #expect(!environment.isRefreshing(source) && environment.opdsRefreshesAskedFor == [])
    }

    @Test("A read that gives a person what they ask for goes on as it is", arguments: [
        (hours: 1.0, everything: false), (169, false), (169, true),
    ])
    func refreshDuringARead(hours: Double, everything: Bool) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        shelf.addBook(to: "d")
        let (environment, source) = (shelf.library.environment, shelf.library.source)
        let series = shelf.library.server.hold("/series/d")
        var asked: RefreshUnderWay?
        let paths = try await shelf.paths {
            let refresh = RefreshUnderWay { [shelf] in try await shelf.refreshByItself(inHours: hours) }
            await series.reached()
            asked = RefreshUnderWay { try await environment.refreshSource(source, everything: everything) }
            try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id] }
            series.open()
            try await refresh.end().get()
        }
        try await asked?.end().get()
        #expect(paths == (hours == 1 ? ["/opds", "/opds/series", "/series/d"] : shelf.allPaths))
        #expect(try shelf.books(of: "d") == ["d-1", "d-2"])
        #expect(shelf.record?.needsFullRead == nil)
    }

    @Test("A full read that is asked for during the save of a smaller one follows it", arguments: [false, true])
    func fullReadAfterTheSave(everything: Bool) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        if everything {
            try await shelf.proveDates()
        } else {
            // The rotation proves the dates with its save. The person gets a full read all the same.
            try await shelf.library.refresh()
            for name in ["a", "b"] {
                shelf.addBook(to: name)
                try await shelf.library.refresh()
            }
            try #require(shelf.signals?.best == nil)
        }
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        let system = FakeTaskSystem()
        environment.allowBackgroundRefresh(through: system)
        environment.backgroundRefresh.interval = .milliseconds(1)
        let fullReads = try #require(shelf.signals?.fullReads)
        shelf.addBook(to: "d")
        let save = try await environment.holdSaves(ofSeries: "d")
        let refresh = RefreshUnderWay { [shelf] in
            if everything { try await shelf.library.refresh() } else { try await shelf.refreshByItself(inHours: 1) }
        }
        await save.reached()
        let (count, version) = (server.requestCount(for: "/opds"), environment.dataVersion)
        shelf.addBook(to: "a", movesDate: false)
        let (root, series) = (server.hold("/opds"), server.hold("/series/a"))
        let asked = RefreshUnderWay { try await environment.refreshSource(source, everything: everything) }
        // Now, because the request waits on the main actor for the database that the save holds.
        save.open()
        await root.reached()
        let task = system.begin()
        root.open()
        await series.reached()
        #expect(try shelf.books(of: "d") == ["d-1", "d-2"] && environment.dataVersion > version)
        #expect(shelf.signals?.best == .date && shelf.signals?.fullReads == fullReads)
        #expect(environment.opdsRefreshesAskedFor == [source.id] && shelf.record?.needsFullRead == true)
        #expect(shelf.record?.cancelledAt == nil && refresh.result == nil && asked.result == nil)
        try await eventually("The full read is not counted") { (task.shows.last?.fraction ?? 0) > 0.2 }
        #expect(task.ended == nil)
        series.open()
        for refresh in [refresh, asked] { try await refresh.end().get() }
        #expect(server.requestCount(for: "/opds") == count + 1)
        #expect(try shelf.books(of: "a") == ["a-1", "a-2", "a-3"])
        #expect(shelf.signals?.fullReads == fullReads + 1)
        #expect(shelf.record?.needsFullRead == nil && environment.opdsRefreshesAskedFor == [])
        #expect(task.ended == true)
    }

    enum Moment: CaseIterable, Sendable {
        case quickRead, quickSave, betweenTheReads, fullRead, fullSave

        /// The refresh is cancelled in its quick part as it is, and otherwise once everything was asked for.
        var everything: Bool { self != .quickRead }
        var isInFullRead: Bool { self == .fullRead || self == .fullSave }
    }

    @Test("Cancel ends a refresh with all that was to follow, at any moment", arguments: Moment.allCases)
    func cancelDuringTheSecondRead(moment: Moment) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        shelf.addBook(to: "a", movesDate: false)
        shelf.addBook(to: "d")
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        let (count, fullReads) = (server.requestCount(for: "/opds"), try #require(shelf.signals?.fullReads))
        let (quick, full) = (server.hold("/series/d"), server.hold("/series/a"))
        let save: CatalogServer.Gate? = switch moment {
        case .quickSave: try await environment.holdSaves(ofSeries: "d")
        case .fullSave: try await environment.holdSaves(ofSeries: "a")
        default: nil
        }
        var refreshes = [RefreshUnderWay { [library = shelf.library] in try await library.refresh() }]
        await quick.reached()
        if moment == .quickSave {
            quick.open()
            await save?.reached()
        }
        if moment.everything {
            refreshes.append(RefreshUnderWay { try await environment.refreshSource(source, everything: true) })
        }
        if moment.isInFullRead { await full.reached() }
        if moment == .fullSave {
            quick.open()
            full.open()
            await save?.reached()
        }
        // Follows the request on the main actor before anything that the request leads to.
        let cancel = RefreshUnderWay { environment.cancelRefresh(of: source) }
        // Now, because the request waits on the main actor for the database that the save holds.
        if moment == .quickSave { save?.open() }
        try await cancel.end().get()
        for refresh in refreshes {
            let result = try await refresh.end()
            #expect(throws: CancellationError.self) { try result.get() }
        }
        #expect(server.requestCount(for: "/opds") == count + (moment.isInFullRead ? 2 : 1))
        #expect(shelf.record?.cancelledAt != nil && shelf.record?.problem == nil)
        #expect(!environment.isRefreshing(source) && environment.opdsRefreshesAskedFor == [])
        #expect(environment.lastErrorMessage == nil)

        for gate in [quick, full, save] { gate?.open() }
        // Neither before the day is over, nor as a refresh that has to be done again.
        #expect(try await shelf.paths { try await shelf.refreshByItself(inHours: 23) } == [])
        #expect(shelf.record?.needsFullRead == (moment.everything ? true : nil))
        try await shelf.refreshByItself(inHours: 25)
        #expect(shelf.signals?.fullReads == fullReads + (moment.everything ? 1 : 0))
        #expect(try shelf.books(of: "a").contains("a-3") == moment.everything)
        #expect(try shelf.books(of: "d") == ["d-1", "d-2"])
    }

    @Test("A full read that takes the place of a rotation is still due when it is cut off")
    func cancelledFullReadAfterARotation() async throws {
        let shelf = try await Shelf((1...60).map { "s\($0)" }) { $0.text = "" }
        for _ in 1...2 { try await shelf.library.refresh() }
        let list = shelf.library.server.hold("/opds/series")
        let rotation = RefreshUnderWay { try await shelf.refreshByItself(inHours: 1) }
        await list.reached()
        let asked = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await list.reached()
        try await shelf.cancel(asked)
        _ = try await rotation.end()
        list.open()
        // By itself the app would go on with the rotation.
        #expect(try await shelf.paths { try await shelf.refreshByItself(inHours: 25) } == shelf.allPaths)
        #expect(shelf.signals?.fullReads == 3 && shelf.record?.needsFullRead == nil)
    }

    enum Next: CaseIterable, Sendable {
        case pullAgain, cancel
    }

    @Test("A pull after a rotation, while another source is still read, has all of the first one read", arguments: Next.allCases)
    func pullAfterARotation(next: Next) async throws {
        let shelf = try await Shelf((1...60).map { "s\($0)" }) { $0.text = "" }
        for _ in 1...2 { try await shelf.library.refresh() }
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        let (other, otherSource) = try await addSource(to: environment)
        let slow = other.hold("/opds")
        let run = RefreshUnderWay { try await shelf.refreshByItself(inHours: 1) }
        await slow.reached()
        try await eventually("The rotation does not end") {
            server.requestCount(for: "/opds") == 3 && !environment.isRefreshing(source)
        }

        let series = server.hold("/series/s1")
        let count = server.requests.count
        var pulls = [RefreshUnderWay { await environment.refreshAllSources() }]
        await series.reached()
        #expect(environment.canCancelRefresh(of: source))
        if next == .cancel {
            environment.cancelRefresh(of: source)
        } else {
            pulls.append(RefreshUnderWay { await environment.refreshAllSources() })
        }
        series.open()
        try await eventually("The read does not end") { !environment.isRefreshing(source) }
        #expect((shelf.record?.cancelledAt != nil) == (next == .cancel))
        if next == .pullAgain {
            let paths = server.requests.dropFirst(count).compactMap { $0.url?.path }
            #expect(paths.sorted() == shelf.allPaths)
            #expect(shelf.signals?.fullReads == 3)
            // It has had its full read, so the next pull waits for the other source alone.
            pulls.append(RefreshUnderWay { await environment.refreshAllSources() })
            try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id, otherSource.id] }
            #expect(!environment.isRefreshing(source))
        }
        #expect(run.result == nil && pulls.allSatisfy { $0.result == nil })
        slow.open()
        for refresh in [run] + pulls { try await refresh.end().get() }
        #expect(server.requestCount(for: "/opds") == 4)
        #expect(environment.opdsRefreshesAskedFor == [] && !environment.isRefreshing)
    }

    @Test("A pull after a quick read by a proven signal, while another source is still read, does not repeat it")
    func pullAfterAQuickRead() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        let (other, otherSource) = try await addSource(to: environment)
        let slow = other.hold("/opds")
        let count = server.requestCount(for: "/opds")
        let run = RefreshUnderWay { [shelf] in try await shelf.refreshByItself(inHours: 1) }
        await slow.reached()
        try await eventually("The quick read does not end") {
            server.requestCount(for: "/opds") == count + 1 && !environment.isRefreshing(source)
        }
        let pull = RefreshUnderWay { await environment.refreshAllSources() }
        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id, otherSource.id] }
        #expect(!environment.isRefreshing(source))
        slow.open()
        for refresh in [run, pull] { try await refresh.end().get() }
        #expect(server.requestCount(for: "/opds") == count + 1)
    }

    enum Step: CaseIterable, Sendable {
        case endOfTheSave, reloadAfterIt
    }

    @Test("A pull as a rotation ends, before the refresh that it was part of does, has everything read", arguments: Step.allCases)
    func pullAsARotationEnds(step: Step) async throws {
        let shelf = try await Shelf((1...60).map { "s\($0)" }) { $0.text = "" }
        for _ in 1...2 { try await shelf.library.refresh() }
        let environment = shelf.library.environment
        // The rotation takes the series in the order of their addresses, as text.
        let save = try await environment.holdEntries(of: "s1")
        var pull: RefreshUnderWay?
        let paths = try await shelf.paths {
            let run = RefreshUnderWay { try await shelf.refreshByItself(inHours: 1) }
            await save.reached()
            // Both change once more: the record with the end of the save, and the version when those who waited go on.
            withObservationTracking {
                switch step {
                case .endOfTheSave: _ = environment.opdsRefreshRecords
                case .reloadAfterIt: _ = environment.dataVersion
                }
            } onChange: {
                MainActor.assumeIsolated { pull = RefreshUnderWay { await environment.refreshAllSources() } }
            }
            save.open()
            try await run.end().get()
            try await #require(pull).end().get()
        }
        #expect(paths.filter { $0 == "/opds" }.count == 2)
        #expect(paths.filter { $0.hasPrefix("/series/") }.count == 50 + 60)
        #expect(shelf.signals?.fullReads == 3 && shelf.record?.needsFullRead == nil)
        #expect(environment.opdsRefreshesAskedFor == [] && !environment.isRefreshing)
    }

    private func addSource(to environment: AppEnvironment) async throws -> (server: CatalogServer, source: Source) {
        let server = CatalogServer()
        server.listOPDSSeries(["other"])
        let source = try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: server.url("/opds"), sourceCredentials: nil
        )
        return (server, source)
    }

    @Test("Who asks as a refresh ends, before those who waited for it go on, gets a read of their own", arguments: [false, true])
    func askedAsARefreshEnds(isPull: Bool) async throws {
        var shelf = isPull
            ? try await Shelf((1...60).map { "s\($0)" }) { $0.text = "" } : try await Shelf(["a", "b", "c", "d"])
        if isPull {
            for _ in 1...2 { try await shelf.library.refresh() }
        } else {
            try await shelf.proveDates()
        }
        let (environment, source) = (shelf.library.environment, shelf.library.source)
        let fullReads = try #require(shelf.signals?.fullReads)
        var asked: RefreshUnderWay?
        // Called at the end of the save. What it begins comes before all who wait for the refresh.
        environment.screenAwake = ScreenAwake { isHeld in
            guard !isHeld, asked == nil else { return }
            asked = RefreshUnderWay {
                if isPull {
                    await environment.refreshAllSources()
                } else {
                    try await environment.refreshSource(source, everything: true)
                }
            }
        }
        let paths = try await shelf.paths { [shelf] in
            try await shelf.library.refresh()
            try await #require(asked).end().get()
        }
        #expect(paths == ((isPull ? shelf.allPaths : ["/opds", "/opds/series"]) + shelf.allPaths).sorted())
        #expect(shelf.signals?.fullReads == fullReads + (isPull ? 2 : 1))
        #expect(shelf.record?.needsFullRead == nil)
        #expect(environment.opdsRefreshesAskedFor == [] && !environment.isRefreshing(source))
        #expect(environment.screenAwake.reasons == [])
    }

    @Test("A pull keeps its request until its own refresh comes to the source, whatever read of it ends before")
    func pullBeforeItsTurn() async throws {
        let names = (1...60).map { "s\($0)" }
        let shelf = try await Shelf(names) { $0.text = "" }
        for _ in 1...2 { try await shelf.library.refresh() }
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        let (other, otherSource) = try await addSource(to: environment)
        let (slow, series) = (other.hold("/opds"), server.hold("/series/s1"))
        let row = RefreshUnderWay { await environment.refreshForRow(of: source) }
        await series.reached()
        // It passes over the source that is being read, and comes back to it only for a person.
        let run = RefreshUnderWay { try await shelf.refreshByItself(inHours: 1) }
        await slow.reached()
        let pull = RefreshUnderWay { await environment.refreshAllSources() }
        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id, otherSource.id] }
        series.open()
        try await row.end().get()
        #expect(environment.opdsRefreshesAskedFor == [source.id, otherSource.id] && shelf.signals?.fullReads == 3)
        #expect(!environment.isRefreshing(source))
        let paths = try await shelf.paths {
            slow.open()
            for refresh in [run, pull] { try await refresh.end().get() }
        }
        #expect(paths == shelf.allPaths)
        #expect(shelf.signals?.fullReads == 4)
        #expect(environment.opdsRefreshesAskedFor == [] && !environment.isRefreshing)
    }

    @Test("A read whose source is deleted or edited before it begins leaves nothing behind", arguments: [false, true])
    func changeBeforeTheReadBegins(isEdit: Bool) async throws {
        let shelf = try await Shelf(["a"])
        try await shelf.library.refresh()
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        let count = server.requests.count
        func edit() async throws {
            _ = try await environment.saveSource(
                existingID: source.id, kind: .opds, name: "Another name", baseURL: source.baseURL,
                sourceCredentials: nil, replaceCredentials: false
            )
        }
        // Each comes on the main actor between the refresh and the read that it makes. An edit has a step more, so it begins
        // first.
        let edit = isEdit ? RefreshUnderWay(edit) : nil
        let refresh = RefreshUnderWay { try await environment.refreshSource(source) }
        let deletion = isEdit ? nil : RefreshUnderWay { try environment.deleteSource(source) }
        try await edit?.end().get()
        try await deletion?.end().get()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(environment.opdsReadsUnderWay.isEmpty)
        #expect(server.requests.count == count && environment.opdsRefreshesAskedFor == [])
    }

    @Test("A full read that follows a save has no earlier time than a return during the first part")
    func absenceBeforeTheFullRead() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        let (environment, source) = (shelf.library.environment, shelf.library.source)
        shelf.addBook(to: "d")
        let series = shelf.library.server.hold("/series/d")
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
        await series.reached()
        environment.didEnterBackground()
        let save = try await environment.holdSaves(ofSeries: "d")
        let returnDate = Date() + 2 * 3600
        let activation = RefreshUnderWay { [library = shelf.library] in try await library.comeBack(now: returnDate) }
        try await eventually("The app does not come back") { environment.foregroundGate.isOpen }
        series.open()
        await save.reached()
        let asked = RefreshUnderWay { try await environment.refreshSource(source, everything: true) }
        // Now, because the request waits on the main actor for the database that the save holds.
        save.open()
        for refresh in [refresh, activation, asked] { try await refresh.end().get() }
        #expect(shelf.signals?.fullReads == 5)
        #expect(shelf.record?.crawledAt == returnDate)
    }

    @Test("A crawl of the changes that fails by itself does not end a refresh that a full read follows", arguments: [false, true])
    func failureAfterARequest(isAskedFor: Bool) async throws {
        let read = OPDSReadUnderWay(kind: .rotation)
        func readChanges() async throws -> OPDSLibraryIndex? {
            try await read.readChanges {
                if isAskedFor { #expect(read.noteRequest(forEverything: false)) }
                throw OPDSError.unauthorized
            }
        }
        if isAskedFor {
            #expect(try await readChanges() == nil)
        } else {
            await #expect(throws: OPDSError.unauthorized) { try await readChanges() }
        }
        #expect(read.isFollowedByFullRead == isAskedFor)
    }

    @Test("A refresh that is cancelled as its crawl of the changes ends without an answer has no full read follow")
    func cancelAsTheCrawlEnds() async throws {
        let read = OPDSReadUnderWay(kind: .rotation)
        var refresh: Task<Bool, any Error>?
        refresh = Task {
            try await read.readChanges {
                refresh?.cancel()
                return nil
            } == nil
        }
        await #expect(throws: CancellationError.self) { try await refresh?.value }
    }

    // MARK: - Books that seem gone

    /// After the refreshes that prove its dates. Its series a, b and c have two books each, and d has the others.
    private func shelfWithFiles(books: Int = 30) async throws -> Shelf {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        try await shelf.proveDates()
        shelf.addBook(to: "d", count: books - 7)
        shelf.serveFiles()
        try await shelf.library.refresh()
        return shelf
    }

    @Test("A book goes when its server has said twice, an hour apart, that it is gone")
    func goneAfterTwoAnswersAnHourApart() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        // One that is still listed comes first.
        #expect(try await shelf.lookups(atMinute: 0) == ["/get/a-1", "/get/a-2"])
        #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
        #expect(try await shelf.notedAsGone() == ["a-2"])
        // By now the entry of its series is what it was before.
        #expect(try await shelf.lookups(atMinute: 60) == ["/get/a-1", "/get/a-2"])
        #expect(try shelf.books(of: "a") == ["a-1"] && shelf.library.series("a")?.volumeCount == 1)
        #expect(try shelf.books(of: "b") == ["b-1", "b-2"] && shelf.books(of: "d").count == 24)
        #expect(shelf.record?.problem == nil && shelf.record?.needsFullRead == nil)
        // Its series is read again, in case the book comes back with the entry from before.
        let paths = try await shelf.paths { try await shelf.refresh(atMinute: 61) }
        #expect(paths == ["/opds", "/opds/series", "/series/a"])
    }

    @Test("A second answer within the hour does not count, and the first one stays the first")
    func notWithinTheHour() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        for minute in [0.0, 30, 59] {
            #expect(try await shelf.lookups(atMinute: minute).last == "/get/a-2")
            #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
        }
        try await shelf.refresh(atMinute: 60)
        #expect(try shelf.books(of: "a") == ["a-1"])
    }

    @Test("An answer from before the clock was set back does not count")
    func answerFromTheFuture() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        for minute in [600.0, 0, 59] {
            try await shelf.refresh(atMinute: minute)
            #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
        }
        try await shelf.refresh(atMinute: 60)
        #expect(try shelf.books(of: "a") == ["a-1"])
    }

    @Test("A book that its server has stays, and an earlier answer that it is gone counts no more")
    func staysWhenTheServerHasIt() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        #expect(try await shelf.lookups(atMinute: 0) == ["/get/a-1", "/get/a-2"])
        // It is not listed, and nothing says that it is gone, so no one asks again.
        #expect(try await shelf.lookups(atMinute: 60) == [])
        shelf.setDate("2026-12-09T00:00:00Z", of: "a")
        shelf.setFiles(["a-2"])
        try await shelf.refresh(atMinute: 70)
        shelf.setFiles(["a-2"], Shelf.epub)
        try await shelf.refresh(atMinute: 130)
        #expect(try await shelf.notedAsGone() == [])
        shelf.setDate("2026-12-10T00:00:00Z", of: "a")
        shelf.setFiles(["a-2"])
        for minute in [140.0, 199] {
            try await shelf.refresh(atMinute: minute)
            #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
        }
        try await shelf.refresh(atMinute: 200)
        #expect(try shelf.books(of: "a") == ["a-1"])
    }

    @Test("Any other answer, or none, proves nothing", arguments: [401, 403, 500, nil])
    func staysOnAnyOtherAnswer(status: Int?) async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        let answer = status.map(CatalogServer.Answer.status) ?? .failure(.timedOut)
        shelf.setFiles(["a-2"], answer)
        try await shelf.refresh(atMinute: 0)
        #expect(try await shelf.notedAsGone() == [])
        #expect(shelf.record?.problem == nil && shelf.record?.lastGoodAt == shelf.record?.crawledAt)
        shelf.setDate("2026-12-09T00:00:00Z", of: "a")
        shelf.setFiles(["a-2"])
        try await shelf.refresh(atMinute: 60)
        #expect(try await shelf.notedAsGone() == ["a-2"])
        shelf.setFiles(["a-2"], answer)
        try await shelf.refresh(atMinute: 180)
        #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
    }

    @Test("When three books that are still listed are gone too, the answers of their server tell nothing")
    func staysWhenAListedBookIsGoneToo() async throws {
        var shelf = try await shelfWithFiles()
        let listed = ["a-1", "b-1", "b-2"]
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(listed + ["a-2"])
        #expect(try await shelf.lookups(atMinute: 0) == listed.map { "/get/\($0)" })
        #expect(try await shelf.notedAsGone() == [])
        shelf.setDate("2026-12-09T00:00:00Z", of: "a")
        shelf.setFiles(listed, Shelf.epub)
        try await shelf.refresh(atMinute: 60)
        #expect(try await shelf.notedAsGone() == ["a-2"])
        // The drive with the books is not there for a moment, when the hour has passed.
        shelf.setFiles(listed)
        #expect(try await shelf.lookups(atMinute: 180).count == 3)
        #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
    }

    @Test("A listed book whose own file is missing does not end the look")
    func anotherListedBookIsTried() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-1", "a-2", "b-1"])
        #expect(try await shelf.lookups(atMinute: 0) == ["/get/a-1", "/get/b-1", "/get/b-2", "/get/a-2"])
        try await shelf.refresh(atMinute: 60)
        #expect(try shelf.books(of: "a") == ["a-1"])
    }

    @Test("Each server needs a listed book of its own that it has", arguments: [false, true])
    func booksOnTwoServers(hasListedBook: Bool) async throws {
        let files = CatalogServer()
        var shelf = try await Shelf(["a", "b", "c", "d"])
        shelf.setFileHost(files.host, of: ["a"])
        try await shelf.proveDates()
        shelf.addBook(to: "d", count: 23)
        shelf.serveFiles()
        try await shelf.library.refresh()
        shelf.removeBook(from: "d", movesDate: true)
        shelf.setFiles(["d-24"])
        if hasListedBook {
            shelf.removeBook(from: "a", movesDate: true)
            files["/files/a-1.cbz"] = .page("", type: "application/x-cbz")
        } else {
            shelf.removeSeries("a")
        }
        for minute in [0.0, 60] {
            let lookups = try await shelf.lookups(atMinute: minute)
            #expect(lookups.first?.hasPrefix("/get/") == true && lookups.last == "/get/d-24" && lookups.count == 2)
        }
        #expect(files.requests.map { $0.url?.path } == (hasListedBook ? ["/files/a-1.cbz", "/files/a-2.cbz"] : [])
            + (hasListedBook ? ["/files/a-1.cbz", "/files/a-2.cbz"] : []))
        #expect(files.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
        #expect(try shelf.books(of: "a").count == (hasListedBook ? 1 : 2) && shelf.books(of: "d").count == 23)
    }

    @Test("A book that this refresh found in another series is not asked for")
    func movedToAnotherSeriesIsNotAskedFor() async throws {
        // So many that all books of both series are not too many to be asked for.
        var shelf = try await shelfWithFiles(books: 100)
        shelf.removeBook(from: "a", movesDate: true)
        shelf.addBook(to: "b")
        shelf.setFiles(["a-2"])
        shelf.library.server["/series/b"] = CatalogServer.atom(["b-1", "b-2", "b-3", "a-2"].map { CatalogServer.atomBook($0) })
        let paths = try await shelf.paths { try await shelf.refresh(atMinute: 0) }
        #expect(paths == ["/opds", "/opds/series", "/series/a", "/series/b"])
        #expect(shelf.record?.needsFullRead == nil)
        #expect(try await shelf.notedAsGone() == [])
    }

    @Test("The books of a series that is in no list any more go, whether its own address still answers or not", arguments: [
        CatalogServer.atom([]), .status(404),
    ])
    func seriesGoneWithItsBooks(answer: CatalogServer.Answer) async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeSeries("a")
        shelf.library.server["/series/a"] = answer
        shelf.setFiles(["a-1", "a-2"])
        for minute in [0.0, 60] {
            #expect(shelf.library.seriesTitles == ["a", "b", "c", "d"])
            #expect(try await shelf.lookups(atMinute: minute) == ["/get/b-1", "/get/a-1", "/get/a-2"])
        }
        #expect(shelf.library.seriesTitles == ["b", "c", "d"])
        #expect(try shelf.books(of: "b") == ["b-1", "b-2"] && shelf.books(of: "d").count == 24)
    }

    @Test("A series that is in no list any more keeps its books while their files answer, and an earlier answer counts no more")
    func unlistedSeriesWhoseFilesAnswer() async throws {
        var shelf = try await shelfWithFiles()
        let books = ["a-1", "a-2"]
        shelf.removeSeries("a")
        shelf.library.server["/series/a"] = .status(404)
        // The last one comes an hour after the first, but its server had them in between.
        for (minute, isGone) in [(0.0, true), (30, false), (60, true)] {
            shelf.setFiles(books, isGone ? .status(404) : Shelf.epub)
            #expect(try await shelf.lookups(atMinute: minute) == ["/get/b-1", "/get/a-1", "/get/a-2"])
            #expect(try await shelf.notedAsGone() == (isGone ? books : []))
            #expect(try shelf.books(of: "a") == books)
        }
    }

    @Test("A series that no list named is gone only if the refresh knows all of them", arguments: [false, true])
    func seriesMissingFromSomeLists(namesAllSeries: Bool) async throws {
        let shelf = try await shelfWithFiles()
        let (store, id) = (shelf.library.environment.catalogStore, shelf.library.source.id)
        let entries = try await store.opdsEntries(sourceID: id).map(\.entry)
        let index = OPDSLibraryIndex(
            series: [], volumes: [], editions: [], feedCount: 2, gaps: OPDSCrawlGaps(), outcome: .changes,
            unchanged: Set(entries.filter { $0.title != "a" }), namesAllSeries: namesAllSeries
        )
        let books = try await OPDSGoneBooks.find(
            missingFrom: try #require(index.partial), foundVolumeIDs: [], sourceID: id, authHeader: nil, catalogStore: store
        )
        #expect(books.isEmpty != namesAllSeries)
    }

    @Test("Too many books at once are not asked for, and everything is read next", arguments: [
        (books: 600, gone: 50, areTooMany: false), (600, 51, true), (20, 2, false), (20, 3, true),
    ])
    func tooManyAtOnce(books: Int, gone: Int, areTooMany: Bool) async throws {
        var shelf = try await shelfWithFiles(books: books)
        let names = (1...gone).map { "d-\(books - 6 - gone + $0)" }
        shelf.removeBook(from: "d", count: gone, movesDate: true)
        shelf.setFiles(names)
        #expect(try await shelf.lookups(atMinute: 0).count == (areTooMany ? 0 : gone + 1))
        #expect(try await shelf.notedAsGone().count == (areTooMany ? 0 : gone))
        #expect(shelf.record?.needsFullRead == (areTooMany ? true : nil))
        let paths = try await shelf.paths { try await shelf.refresh(atMinute: 60) }
        #expect(paths.contains("/series/b") == areTooMany)
        #expect(try shelf.books(of: "d").count == books - 6 - (areTooMany ? 0 : gone))
    }

    @Test("Books that were noted before count among those that are too many")
    func notedBooksCountToo() async throws {
        var shelf = try await shelfWithFiles(books: 20)
        for name in ["a", "b"] { shelf.removeBook(from: name, movesDate: true) }
        shelf.setFiles(["a-2", "b-2", "c-2"])
        try await shelf.refresh(atMinute: 0)
        #expect(try await shelf.notedAsGone() == ["a-2", "b-2"])
        shelf.removeBook(from: "c", movesDate: true)
        #expect(try await shelf.lookups(atMinute: 60) == [])
        #expect(shelf.record?.needsFullRead == true)
        #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
    }

    @Test("Books that are downloaded, begun or open stay, whatever their server says")
    func usedBooksStay() async throws {
        var shelf = try await shelfWithFiles()
        let (environment, library) = (shelf.library.environment, shelf.library)
        for name in ["a", "b", "c"] { shelf.removeBook(from: name, movesDate: true) }
        shelf.setFiles(["a-2", "b-2", "c-2"])
        try environment.downloadStore.enqueue(
            sourceID: library.source.id, volumeID: library.volumeID("a-2"), editionKey: "default"
        )
        try environment.progressStore.saveProgress(ReadingProgress(
            volumeID: library.volumeID("b-2"), editionKey: "default", pageIndex: 1, totalPages: 10, isCompleted: false
        ))
        environment.openReader(volume: try #require(try environment.catalogStore.fetchVolume(id: library.volumeID("c-2"))))
        for minute in [0.0, 60] {
            // The first two stay in any case, so their answers would only count for nothing.
            #expect(try await shelf.lookups(atMinute: minute) == ["/get/a-1", "/get/c-2"])
        }
        for name in ["a", "b", "c"] { #expect(try shelf.books(of: name).count == 2, "\(name)") }
        environment.finishReaderSession(seriesID: try #require(library.series("c")?.id))
        try await shelf.refresh(atMinute: 61)
        #expect(try shelf.books(of: "a").count == 2 && shelf.books(of: "b").count == 2 && shelf.books(of: "c") == ["c-1"])
    }

    @Test("A book that no refresh has found is not taken for one that is gone")
    func bookWithoutASightingStays() async throws {
        var shelf = try await shelfWithFiles()
        shelf.library.server["/search"] = CatalogServer.atom([CatalogServer.atomBook("a-9", file: "/get/a-9")])
        try await shelf.open("a-9", from: "/search", onPageOf: "a")
        try #require(try shelf.books(of: "a") == ["a-1", "a-2", "a-9"])
        shelf.addBook(to: "a")
        for minute in [0.0, 60] { #expect(try await shelf.lookups(atMinute: minute) == []) }
        #expect(try shelf.books(of: "a") == ["a-1", "a-2", "a-3", "a-9"])
    }

    enum FullRead: CaseIterable, Sendable {
        case due, inPlaceOfAQuickOne, behindAQuickOne
    }

    @Test("A refresh that ends as a full read asks for no book", arguments: FullRead.allCases)
    func fullReadAsksForNoBook(kind: FullRead) async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        let list = shelf.library.server.hold("/series/a")
        let save = try await shelf.library.environment.holdEntries(of: "a")
        if kind != .behindAQuickOne { save.open() }
        let lookups = try await shelf.lookups {
            if kind == .due { shelf.library.environment.noteFullReadIsDue(of: shelf.library.source) }
            let refresh = RefreshUnderWay { [shelf] in try await shelf.refresh(atMinute: 0) }
            await list.reached()
            if kind == .inPlaceOfAQuickOne {
                let asked = RefreshUnderWay { [library = shelf.library] in
                    try await library.environment.refreshSource(library.source, everything: true)
                }
                await list.reached()
                list.open()
                try await asked.end().get()
            }
            list.open()
            if kind == .behindAQuickOne {
                await save.reached()
                let asked = RefreshUnderWay { [library = shelf.library] in
                    try await library.environment.refreshSource(library.source, everything: true)
                }
                // Now, because the request waits on the main actor for the database that the save holds.
                save.open()
                try await asked.end().get()
            }
            try await refresh.end().get()
        }
        #expect(lookups == [])
        #expect(try await shelf.notedAsGone() == [])
        #expect(shelf.signals?.fullReads == 5)
    }

    @Test("A refresh that missed a list asks for no book, because that list can have it")
    func failedListStopsTheLook() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.addBook(to: "b")
        shelf.setFiles(["a-2"])
        shelf.library.server["/series/b"] = .status(500)
        #expect(try await shelf.lookups(atMinute: 0) == [])
        #expect(shelf.record?.problem?.kind == .partial)
        #expect(try await shelf.notedAsGone() == [])
    }

    @Test("A book that is listed again and goes once more starts from nothing")
    func foundAgainStartsFromNothing() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        try await shelf.refresh(atMinute: 0)
        shelf.addBook(to: "a")
        try await shelf.refresh(atMinute: 30)
        #expect(try await shelf.notedAsGone() == [])
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        for minute in [60.0, 119] {
            try await shelf.refresh(atMinute: minute)
            #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
        }
        try await shelf.refresh(atMinute: 120)
        #expect(try shelf.books(of: "a") == ["a-1"])
    }

    @Test("A rotation asks for the books that it misses, and takes none away that can be in a series still to be read")
    func rotationAsksForBooks() async throws {
        // Each rotation reads 50, in the order of their addresses, so the last one comes in the third.
        var shelf = try await Shelf((1...160).map { "s\($0)" }) { ($0.text, $0.books) = ("", 2) }
        shelf.serveFiles()
        for _ in 1...2 { try await shelf.library.refresh() }
        let firstSeen = try #require(try await shelf.firstSeen("s1-2"))
        shelf.moveBook(from: "s1", to: "s9")
        let environment = shelf.library.environment
        for turn in 0..<3 {
            environment.clockOfGoneBooks = { Date(timeIntervalSince1970: 1_000_000 + Double(turn) * 7200) }
            let lookups = try await shelf.lookups { try await shelf.refreshByItself(inHours: Double(1 + 2 * turn)) }
            #expect(lookups.last == (turn < 2 ? "/get/s1-2" : nil))
            #expect(try await shelf.notedAsGone() == (turn < 2 ? ["s1-2"] : []))
            #expect(try shelf.books(of: "s1") == ["s1-1", "s1-2"])
        }
        #expect(shelf.signals?.fullReads == 2)
        // It has been found, but only a complete read moves a book that the library has to another series.
        try await shelf.refreshInFull()
        #expect(try shelf.books(of: "s9").contains("s1-2") && shelf.books(of: "s1") == ["s1-1"])
        #expect(try await shelf.firstSeen("s1-2") == firstSeen)
    }

    @Test("A read by newest books takes no book away, because one that moved is not among them")
    func newestBooksTakeNoBookAway() async throws {
        var shelf = try await shelfWithNewestBooks(namesSeries: true, books: 10)
        let firstSeen = try #require(try await shelf.firstSeen("a-11"))
        shelf.serveFiles()
        shelf.moveBook(from: "a", to: "b")
        shelf.addGuest("new", to: "a")
        shelf.setNewest([[("new", "a"), ("c-11", "c")]])
        shelf.setFiles(["a-11"])
        for minute in [0.0, 60] {
            let paths = try await shelf.paths { try await shelf.refresh(atMinute: minute) }
            #expect(paths.contains("/get/a-11") && !paths.contains("/series/b"))
            #expect(try shelf.books(of: "a").contains("a-11"))
        }
        #expect(try await shelf.notedAsGone() == ["a-11"])
        try await shelf.refreshInFull(atMinute: 61)
        #expect(try shelf.books(of: "b").contains("a-11") && !shelf.books(of: "a").contains("a-11"))
        #expect(try await shelf.firstSeen("a-11") == firstSeen)
        #expect(try await shelf.notedAsGone() == [])
    }

    @Test("While an entry cannot be read, no book goes, because that can be its new entry")
    func unreadableEntryKeepsBooks() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setUnreadable(["b"])
        shelf.setFiles(["a-2"])
        for minute in [0.0, 60] {
            #expect(try await shelf.lookups(atMinute: minute).last == "/get/a-2")
            #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
        }
        shelf.setUnreadable([])
        shelf.setFiles(["a-2"])
        try await shelf.refresh(atMinute: 61)
        #expect(try shelf.books(of: "a") == ["a-1"])
    }

    @Test("A full read that misses a book takes it away at once if its server said so an hour before", arguments: [
        (noted: 0.0, read: 60.0, goesAtOnce: true), (0, 59, false), (600, 0, false),
    ])
    func fullReadAfterAnAnswer(noted: Double, read: Double, goesAtOnce: Bool) async throws {
        var shelf = try await shelfWithFiles()
        for name in ["a", "b"] { shelf.removeBook(from: name, movesDate: true) }
        shelf.setFiles(["a-2", "b-2"])
        try await shelf.refresh(atMinute: noted)
        #expect(try await shelf.notedAsGone() == ["a-2", "b-2"])
        try shelf.library.environment.downloadStore.enqueue(
            sourceID: shelf.library.source.id, volumeID: shelf.library.volumeID("b-2"), editionKey: "default"
        )
        try await shelf.refreshInFull(atMinute: read)
        #expect(try shelf.books(of: "a") == (goesAtOnce ? ["a-1"] : ["a-1", "a-2"]))
        try await shelf.refreshInFull(atMinute: read)
        #expect(try shelf.books(of: "a") == ["a-1"] && shelf.books(of: "b") == ["b-1", "b-2"])
    }

    @Test("A full read that misses something takes no book away, whatever its server said")
    func incompleteFullReadAfterAnAnswer() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        try await shelf.refresh(atMinute: 0)
        shelf.library.server["/series/b"] = .status(500)
        try await shelf.refreshInFull(atMinute: 60)
        #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
    }

    @Test("A book that a full read finds stays, and starts from nothing")
    func fullReadFindsANotedBook() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        try await shelf.refresh(atMinute: 0)
        shelf.addBook(to: "a", movesDate: false)
        try await shelf.refreshInFull(atMinute: 60)
        #expect(try await shelf.notedAsGone() == [])
        shelf.removeBook(from: "a")
        try await shelf.refreshInFull(atMinute: 61)
        #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
    }

    @Test("Too many gone books make no full read due again while none is complete")
    func fullReadsForTooManyBooksEnd() async throws {
        var shelf = try await shelfWithFiles(books: 20)
        shelf.setUnreadable(["b"])
        let books = try shelf.books(of: "d")
        shelf.removeBook(from: "d", count: 3, movesDate: true)
        try await shelf.refresh(atMinute: 0)
        #expect(shelf.record?.needsFullRead == true)
        try await shelf.refresh(atMinute: 0)
        // The second refresh after the full read leaves their series out, and those before and after it do not.
        for (date, readsTheirSeries) in [("2026-12-10", true), ("2026-12-10", false), ("2026-12-11", true)] {
            #expect(shelf.signals?.fullReads == 5 && shelf.record?.needsFullRead == nil)
            shelf.setDate("\(date)T00:00:00Z", of: "d")
            let paths = try await shelf.paths { try await shelf.refresh(atMinute: 0) }
            #expect(paths.contains("/series/d") == readsTheirSeries && !paths.contains { $0.hasPrefix("/get/") })
        }
        #expect(shelf.signals?.fullReads == 5 && shelf.record?.needsFullRead == nil)
        #expect(try shelf.books(of: "d") == books)
    }

    @Test("Complete full reads take too many gone books away, and then no more follow")
    func completeFullReadsForTooManyBooks() async throws {
        var shelf = try await shelfWithFiles(books: 20)
        for name in ["a", "c"] { shelf.removeSeries(name) }
        for fullReads in [4, 5, 5, 6] {
            #expect(shelf.library.seriesTitles == ["a", "b", "c", "d"])
            try await shelf.refresh(atMinute: 0)
            #expect(shelf.signals?.fullReads == fullReads)
        }
        #expect(shelf.library.seriesTitles == ["b", "d"])
        try await shelf.refresh(atMinute: 0)
        #expect(shelf.signals?.fullReads == 6 && shelf.record?.needsFullRead == nil)
    }

    @Test("When the answers cannot be saved, the books stay and the refresh is good")
    func failedNoteKeepsTheBook() async throws {
        var shelf = try await shelfWithFiles()
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        try await shelf.library.environment.database.dbQueue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_note BEFORE UPDATE ON opds_volume_sightings WHEN NEW.goneAt IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'no'); END
                """)
        }
        #expect(try await shelf.lookups(atMinute: 0).last == "/get/a-2")
        #expect(shelf.record?.problem == nil && shelf.record?.lastGoodAt == shelf.record?.crawledAt)
        #expect(try await shelf.notedAsGone() == [])
        #expect(try shelf.books(of: "a") == ["a-1", "a-2"])
    }

    @Test("The look for removed books is shown, in the app and by the background task")
    func lookIsShown() async throws {
        var shelf = try await shelfWithFiles()
        let (environment, system) = (shelf.library.environment, FakeTaskSystem())
        environment.allowBackgroundRefresh(through: system)
        environment.backgroundRefresh.interval = .milliseconds(1)
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        let (listed, gone) = (shelf.library.server.hold("/get/a-1"), shelf.library.server.hold("/get/a-2"))
        let refresh = RefreshUnderWay { [shelf] in try await shelf.refresh(atMinute: 0) }
        await listed.reached()
        let task = system.begin()
        let progress = try #require(environment.readProgress(of: shelf.library.source))
        try await eventually("The look is not shown") { progress.stage == .checkingForRemovedBooks(0) }
        try await eventually("The task does not tell of it") { task.shows.last?.subtitle == "Checking for removed books" }
        let before = try #require(task.shows.last?.fraction)
        listed.open()
        await gone.reached()
        try await eventually("The request is not counted") { progress.stage == .checkingForRemovedBooks(1) }
        try await eventually("The bar stands still") { task.shows.last.map { $0.fraction > before } == true }
        gone.open()
        try await refresh.end().get()
        #expect(task.ending == .done)
    }

    enum Interruption: CaseIterable, Sendable {
        case cancel, edit, readEverything
    }

    @Test("The look for books ends when the refresh does, and takes none away", arguments: Interruption.allCases)
    func interruptedLook(by interruption: Interruption) async throws {
        var shelf = try await shelfWithFiles()
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        for name in ["a", "c"] { shelf.removeBook(from: name, movesDate: true) }
        shelf.setFiles(["a-2", "c-2"])
        try await shelf.refresh(atMinute: 0)
        #expect(server.requestCount(for: "/get/c-2") == 1)
        let before = shelf.record?.crawledAt
        shelf.addBook(to: "b")
        let file = server.hold("/get/a-2")
        let refresh = RefreshUnderWay { [shelf] in try await shelf.refresh(atMinute: 60) }
        await file.reached()
        // What it read is stored and shown, and whoever asked still waits.
        #expect(shelf.library.series("b")?.volumeCount == 3)
        #expect(shelf.record?.crawledAt != before && environment.opdsRefreshesAskedFor == [source.id])
        switch interruption {
        case .cancel:
            try await shelf.cancel(refresh)
            #expect(shelf.record?.cancelledAt != nil && shelf.record?.crawledAt != before && shelf.record?.problem == nil)
        case .edit:
            _ = try await environment.saveSource(
                existingID: source.id, kind: .opds, name: "Another name", baseURL: source.baseURL,
                sourceCredentials: nil, replaceCredentials: false
            )
            let result = try await refresh.end()
            #expect(throws: CancellationError.self) { try result.get() }
            #expect(try await shelf.notedAsGone() == [])
        case .readEverything:
            // The file has no answer yet.
            try await environment.refreshSource(source, everything: true)
            try await refresh.end().get()
            #expect(shelf.signals?.fullReads == 5 && shelf.record?.cancelledAt == nil && shelf.record?.needsFullRead == nil)
        }
        file.open()
        // A look that went on would have come to the next book, at the latest when the server took too long for this one.
        #expect(server.requestCount(for: "/get/c-2") == 1)
        // The full read missed them an hour after the first answer.
        let number = interruption == .readEverything ? 1 : 2
        #expect(try shelf.books(of: "a").count == number && shelf.books(of: "c").count == number)
        #expect(!environment.isRefreshing(source) && environment.opdsRefreshesAskedFor == [])
    }

    @Test("While the app is away, no book is asked for")
    func lookWaitsForTheApp() async throws {
        var shelf = try await shelfWithFiles()
        let (environment, server) = (shelf.library.environment, shelf.library.server)
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        let listed = server.hold("/get/a-1")
        let lookups = try await shelf.lookups {
            let refresh = RefreshUnderWay { [shelf] in try await shelf.refresh(atMinute: 0) }
            await listed.reached()
            environment.didEnterBackground()
            listed.open()
            try await shelf.library.waitsForTheApp()
            #expect(server.requestCount(for: "/get/a-2") == 0)
            try await shelf.library.comeBack()
            try await refresh.end().get()
        }
        #expect(lookups == ["/get/a-1", "/get/a-2"])
        #expect(try await shelf.notedAsGone() == ["a-2"])
        #expect(shelf.record?.problem == nil)
    }

    @Test("When iOS ends the task during the look, the refresh and the answers so far are saved, and the rest is asked at the return")
    func taskEndsDuringTheLook() async throws {
        var shelf = try await shelfWithFiles()
        let (environment, source, server) = (shelf.library.environment, shelf.library.source, shelf.library.server)
        let system = FakeTaskSystem()
        environment.allowBackgroundRefresh(through: system)
        shelf.removeBook(from: "a", movesDate: true)
        shelf.setFiles(["a-2"])
        try await shelf.refresh(atMinute: 0)
        for name in ["b", "c"] { shelf.removeBook(from: name, movesDate: true) }
        shelf.setFiles(["b-2", "c-2"])
        let before = shelf.record?.crawledAt
        // The connection is lost with the task, and that is no fault of the server.
        server.dropRequests(for: "/get/c-2", count: 1)
        let file = server.hold("/get/c-2")
        let refresh = RefreshUnderWay { [shelf] in try await shelf.refresh(atMinute: 60) }
        await file.reached()
        let task = system.begin()
        environment.didEnterBackground()
        task.expire()
        file.open()
        try await shelf.library.waitsForTheApp()

        #expect(task.ended == false && refresh.result == nil)
        let record = try #require(shelf.record)
        #expect(record.problem == nil && record.crawledAt != before && record.lastGoodAt == record.crawledAt)
        // All that is left if iOS closes the app now.
        let relaunched = AppEnvironment(
            database: environment.database, userDefaults: shelf.library.defaults, urlSession: CatalogServer.session()
        )
        #expect(relaunched.opdsRefreshRecords[source.id] == record)
        #expect(try await shelf.notedAsGone().sorted() == ["a-2", "b-2"])
        #expect(try ["a", "b", "c"].allSatisfy { try shelf.books(of: $0) == ["\($0)-1", "\($0)-2"] })

        // The server has the last one again.
        shelf.setFiles(["c-2"], Shelf.epub)
        let lookups = try await shelf.lookups {
            try await shelf.library.comeBack()
            try await refresh.end().get()
        }
        #expect(lookups == ["/get/c-2"])
        #expect(try await shelf.notedAsGone() == ["b-2"])
        #expect(try shelf.books(of: "a") == ["a-1"] && shelf.books(of: "b").count == 2 && shelf.books(of: "c").count == 2)
        #expect(shelf.record?.problem == nil && !environment.isRefreshing(source))
    }
}

private extension AppEnvironment {
    /// Holds each read back whose statement has this text, until the gate opens or the read is cancelled.
    func holdReads(with text: String) async throws -> CatalogServer.Gate {
        let gate = CatalogServer.Gate()
        try await database.dbQueue.write { db in
            db.trace { event in
                if case .statement(let statement) = event, statement.sql.contains(text) { gate.passUnlessCancelled() }
            }
        }
        return gate
    }

    /// Lets each save of an entry fail, until it is called with `false`.
    func failEntries(_ fails: Bool) async throws {
        try await database.dbQueue.write { db in
            try db.execute(sql: fails
                ? "CREATE TRIGGER fail BEFORE INSERT ON opds_series_entries BEGIN SELECT RAISE(ABORT, 'no'); END"
                : "DROP TRIGGER fail")
        }
    }

    /// Holds each save of a series' entry back in the middle of its write, as `holdSaves` does with the series itself.
    func holdEntries(of title: String) async throws -> CatalogServer.Gate {
        let gate = CatalogServer.Gate()
        try await database.dbQueue.write { db in
            db.add(function: DatabaseFunction("hold_entry", argumentCount: 0) { _ in
                gate.passUnlessCancelled()
                return nil
            })
            try db.execute(sql: """
                CREATE TRIGGER hold_entry BEFORE INSERT ON opds_series_entries WHEN NEW.title = '\(title)'
                BEGIN SELECT hold_entry(); END
                """)
        }
        return gate
    }
}
