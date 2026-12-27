import CoreModels
import Foundation
import GRDB
import Storage
import Testing
@testable import AppUI

/// What the refreshes of an OPDS source learn of its server while they still read everything.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct QuickRefreshTests {
    /// A server whose root leads to a list of all series in OPDS 1.2, each with a date and a count of its own.
    @MainActor
    private struct Shelf {
        struct Entry {
            var date = 1
            var books = 1
            var count: Int?
        }

        let library: OPDSLibrary
        private(set) var series: [String: Entry]

        init(_ names: [String]) async throws {
            library = try await OPDSLibrary()
            series = Dictionary(uniqueKeysWithValues: names.map { ($0, Entry()) })
            serve()
        }

        /// Gives a series one more book, and its entry another date unless the server keeps quiet about it.
        mutating func addBook(to name: String, movesDate: Bool = true) {
            series[name]?.books += 1
            if movesDate { series[name]?.date += 1 }
            serve()
        }

        /// Takes the last book out of a series.
        mutating func removeBook(from name: String) {
            series[name]?.books -= 1
            serve()
        }

        mutating func setCount(_ count: Int, of name: String) {
            series[name]?.count = count
            serve()
        }

        /// With a list of newest books the root also has a book of its own, which is in no series.
        func serve(dateOfAll: String? = nil, newest: [String]? = nil) {
            let entries = series.sorted { $0.key < $1.key }.map { name, entry in
                """
                <entry><title>\(name)</title><id>\(name)</id><updated>\(dateOfAll ?? date(of: name))</updated>
                 <content>\(entry.count.map { "\($0) books" } ?? "")</content>
                 <link rel="subsection" type="application/atom+xml;profile=opds-catalog" href="/series/\(name)"/></entry>
                """
            }
            var root = [CatalogServer.atomList("All Series", "/opds/series")]
            if let newest {
                root += [CatalogServer.atomList("Recently added", "/opds/new"), CatalogServer.atomBook("loose")]
                library.server["/opds/new"] = CatalogServer.atom(newest.map { CatalogServer.atomBook($0) })
            }
            library.server["/opds"] = CatalogServer.atom(root)
            library.server["/opds/series"] = CatalogServer.atom(entries)
            for (name, entry) in series {
                library.server["/series/\(name)"] = CatalogServer.atom(
                    (1...entry.books).map { CatalogServer.atomBook("\(name)-\($0)") }
                )
            }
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

        /// Reads until the dates are proven.
        mutating func proveDates() async throws {
            try await library.refresh()
            for name in ["a", "b", "c"] {
                addBook(to: name)
                try await library.refresh()
            }
            try #require(signals?.date == .proven)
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
        try await shelf.library.refresh()
        #expect(shelf.signals?.newest == .proven)
        shelf.addBook(to: "b")
        shelf.serve(newest: ["b-2", "a-3", "a-2", "b-1", "a-1", "loose"])
        try await shelf.library.refresh()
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
        let refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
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
            <entry><title>Alpha</title><id>Alpha</id><updated>1970-01-01T00:00:00Z</updated>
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
        case betweenRefreshes, duringTheBooks, duringTheEntries
    }

    @Test("An edit of the source forgets what was proven, also when a refresh is being saved", arguments: Edit.allCases)
    func editForgetsWhatWasProven(edit: Edit) async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        let (environment, source) = (shelf.library.environment, shelf.library.source)
        try await shelf.proveDates()
        #expect(try await shelf.entries().count == 4)
        shelf.addBook(to: "d", movesDate: false)
        var refresh: RefreshUnderWay?
        if edit != .betweenRefreshes {
            let save = try await edit == .duringTheBooks
                ? environment.holdSaves(ofSeries: "d") : environment.holdEntries(of: "d")
            refresh = RefreshUnderWay { [library = shelf.library] in try await library.refresh() }
            await save.reached()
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

    @Test("A refresh asks for as many lists as before, whatever is proven")
    func refreshesStillReadEverything() async throws {
        var shelf = try await Shelf(["a", "b", "c", "d"])
        let server = shelf.library.server
        try await shelf.library.refresh()
        // The list of series is looked at twice, for its dates.
        let paths = server.requests.compactMap { $0.url?.path }
        #expect(paths.sorted() == [
            "/opds", "/opds/series", "/opds/series", "/series/a", "/series/b", "/series/c", "/series/d",
        ])
        for name in ["a", "b", "c"] {
            shelf.addBook(to: name)
            try await shelf.library.refresh()
        }
        #expect(shelf.signals?.best == .date)
        let count = server.requests.count
        try await shelf.library.refresh()
        #expect(server.requests.dropFirst(count).compactMap { $0.url?.path }.sorted() == paths.sorted())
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
