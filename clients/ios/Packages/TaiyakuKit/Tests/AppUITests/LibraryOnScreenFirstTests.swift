import CoreModels
import Foundation
import Testing
@testable import AppUI

/// The library that is chosen in Library comes first in a refresh of its OPDS source, and changes nothing else.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct LibraryOnScreenFirstTests {
    @Test("A refresh reads the chosen library first, and asks for each list once", arguments: [false, true])
    func chosenLibraryFirst(isAutomatic: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, library.server)
        server.listThreeLibraries()
        try await library.refresh()
        #expect(server.librariesRead() == ["Manga", "Novels", "Comics"])
        let paths = server.paths()

        environment.selectedLibraryScope = try environment.scope(ofLibrary: "Comics", in: library.source)
        if isAutomatic {
            // The choice stays while another tab is open.
            environment.selectedTab = .settings
            try await library.comeBack(now: Date() + 24 * 3600)
        } else {
            await environment.refreshCurrentScope()
        }
        #expect(server.librariesRead(after: paths.count) == ["Comics", "Manga", "Novels"])
        #expect(server.paths(after: paths.count).sorted() == paths.sorted())
    }

    @Test("A library that is chosen during a refresh comes after the one that is being read")
    func changeDuringARefresh() async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, library.server)
        server.listThreeLibraries()
        try await library.refresh()
        let count = server.requests.count

        let gate = server.hold("/libraries/Manga/series")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.selectedLibraryScope = try environment.scope(ofLibrary: "Comics", in: library.source)
        gate.open()
        try await refresh.end().get()
        #expect(server.librariesRead(after: count) == ["Manga", "Comics", "Novels"])
        let paths = server.paths(after: count)
        let comics = try #require(paths.firstIndex(of: "/libraries/Comics/series"))
        #expect(Set(paths[..<comics]).isSuperset(of: ["/series/m1", "/series/m2"]))
    }

    @Test("A source that is edited or deleted ends its refresh with a library chosen too", arguments: [false, true])
    func changeOfTheSource(isDeleted: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, server, source) = (library.environment, library.server, library.source)
        server.listThreeLibraries()
        try await library.refresh()
        let comics = try environment.scope(ofLibrary: "Comics", in: source)
        environment.selectedLibraryScope = comics
        let count = server.requests.count

        let gate = server.hold("/series/c1")
        defer { gate.open() }
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        if isDeleted {
            try environment.deleteSource(source)
        } else {
            _ = try await environment.saveSource(
                existingID: source.id, kind: .opds, name: "Renamed", baseURL: server.url("/opds"),
                sourceCredentials: nil
            )
        }
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(server.librariesRead(after: count) == ["Comics"])
        #expect(environment.selectedLibraryScope == (isDeleted ? .all : comics))
        #expect(library.seriesTitles == (isDeleted ? [] : ["c1", "c2", "m1", "m2", "n1"]))
        guard !isDeleted else { return }

        gate.open()
        let countAtTheEdit = server.requests.count
        try await library.refresh()
        #expect(server.librariesRead(after: countAtTheEdit) == ["Comics", "Manga", "Novels"])
    }

    /// What is shown in Library when no library of the source is.
    enum OtherScope: CaseIterable {
        case all, source, libraryOfAnotherSource, searchOfAll
    }

    @Test("Without a chosen library of the source the order is that of the catalog", arguments: OtherScope.allCases)
    func otherScopes(scope: OtherScope) async throws {
        let library = try await OPDSLibrary()
        let (environment, server, source) = (library.environment, library.server, library.source)
        server.listThreeLibraries()
        try await library.refresh()
        let paths = server.paths()
        switch scope {
        case .all:
            environment.selectedLibraryScope = .all
        case .source:
            environment.selectedLibraryScope = .source(sourceID: source.id)
        case .libraryOfAnotherSource:
            let otherServer = CatalogServer()
            otherServer.listThreeLibraries()
            let other = try await environment.saveSource(
                kind: .opds, name: "Other", baseURL: otherServer.url("/opds"), sourceCredentials: nil
            )
            try await environment.refreshSource(other)
            environment.selectedLibraryScope = try environment.scope(ofLibrary: "Comics", in: other)
        case .searchOfAll:
            environment.selectedLibraryScope = try environment.scope(ofLibrary: "Comics", in: source)
            environment.librarySearchText = "m"
            environment.searchAllLibraries = true
        }
        // The crawl passes over an ID that it does not know, so the requests cannot show that of another source.
        #expect(environment.libraryToReadFirst(ofSourceID: source.id) == nil)
        try await library.refresh()
        #expect(server.librariesRead(after: paths.count) == ["Manga", "Novels", "Comics"])
        #expect(server.paths(after: paths.count).sorted() == paths.sorted())
    }

    @Test("Books that the server dropped go after two refreshes that read the chosen library first")
    func removesAfterTwoReads() async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, library.server)
        server.listThreeLibraries()
        try await library.refresh()
        environment.selectedLibraryScope = try environment.scope(ofLibrary: "Comics", in: library.source)

        // One from the library that is read early, and one from a library after it.
        server.listThreeLibraries(without: ["c2", "m2"])
        for titles in [["c1", "c2", "m1", "m2", "n1"], ["c1", "m1", "n1"]] {
            let count = server.requests.count
            try await library.refresh()
            #expect(server.librariesRead(after: count) == ["Comics", "Manga", "Novels"])
            #expect(library.seriesTitles == titles)
            #expect(environment.opdsRefreshRecords[library.source.id]?.lateInARow == 0)
        }
    }

    @Test("Every row is as after refreshes in the order of the catalog", arguments: [false, true])
    func sameRows(isFirstRead: Bool) async throws {
        let (chosen, plain) = (try await MovingLibrary(), try await MovingLibrary())
        let (environment, server) = (chosen.environment, chosen.server)
        server.listTwoLibraries()
        for library in [chosen, plain] {
            library.environment.opdsCrawlPatience = .withoutPauses
            library.environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
        }
        try await plain.edit(baseURL: chosen.source.baseURL)

        if isFirstRead {
            let cutOff = server.hold("/series/Last")
            let first = RefreshUnderWay { try await chosen.refresh() }
            try await eventually("The batches are not shown") {
                environment.series.map(\.title).sorted() == ["Alpha", "Beta", "Shared"]
            }
            environment.cancelRefresh(of: chosen.source)
            let result = try await first.end()
            #expect(throws: CancellationError.self) { try result.get() }
            cutOff.open()
        } else {
            try await chosen.refresh()
            try await plain.refresh()
        }

        // One list that each library names in its own way, so that the order can show in the name of its series. It is
        // new now, because a batch leaves a book that is stored already in its series.
        server["/libraries/manga/series"] = .feed(
            CatalogServer.navigation(["Alpha", "Shared"], links: [("Extra", "/extra")])
        )
        server["/libraries/comics/series"] = .feed(
            CatalogServer.navigation(["Shared", "Beta", "Last"], links: [("Bonus", "/extra")])
        )
        server["/extra"] = .feed(CatalogServer.volumes(["extra-1"]))
        try await plain.refresh()

        environment.selectedLibraryScope = try environment.scope(ofLibrary: "Comics", in: chosen.source)
        let count = server.requests.count
        let gate = server.hold("/libraries/manga/series")
        defer { gate.open() }
        let refresh = RefreshUnderWay { try await chosen.refresh() }
        await gate.reached()
        if isFirstRead {
            // A batch stores it under the name that Comics has for it, and the final save moves its book.
            try await eventually("The series is not shown as Comics names it") {
                environment.series.map(\.title).sorted() == ["Alpha", "Beta", "Bonus", "Shared"]
            }
        } else {
            #expect(environment.firstReadBatches[chosen.source.id] == nil)
        }
        gate.open()
        try await refresh.end().get()
        #expect(server.librariesRead(after: count) == ["comics", "manga"])

        #expect(environment.series.map(\.title).sorted() == ["Alpha", "Beta", "Extra", "Last", "Shared", "Single"])
        let helper = FirstReadTests()
        let (rows, expected) = (try await helper.rowsOfTheCrawl(in: chosen), try await helper.rowsOfTheCrawl(in: plain))
        for (table, rowsInOrder) in expected {
            #expect(!rowsInOrder.isEmpty, "\(table)")
            #expect(rows[table] == rowsInOrder, "\(table)")
        }
    }

    // MARK: - The libraries of a first read

    @Test("The first batch brings all libraries of the source, and one that is chosen then is read next")
    func librariesOfAFirstRead() async throws {
        let library = try await OPDSLibrary()
        let (environment, server, source) = (library.environment, library.server, library.source)
        let (refresh, gate) = try await library.beginFirstRead()
        defer { gate.open() }
        #expect(environment.opdsLibraries(for: source.id).map(\.name) == ["Manga", "Novels", "Comics"])
        #expect(try environment.libraryPage(ofLibrary: "Manga", in: source).filteredSeries.map(\.title) == ["m1"])

        environment.selectedLibraryScope = try environment.scope(ofLibrary: "Comics", in: source)
        let empty = try environment.libraryPage(ofLibrary: "Comics", in: source)
        #expect(empty.filteredSeries.isEmpty)
        // An empty page has the line of each source that is being read there.
        let sourcesBeingRead = environment.sourcesBeingRead(in: environment.displayedLibraryScope)
        #expect(sourcesBeingRead == [source])
        #expect(empty.emptyState?.whileReading(sourcesBeingRead.map(\.name)) == .readingSources(names: ["Komga"]))

        let libraries = environment.opdsLibraries
        gate.open()
        try await refresh.end().get()
        #expect(server.librariesRead() == ["Manga", "Comics", "Novels"])
        #expect(environment.opdsLibraries == libraries)
        #expect(try environment.libraryPage(ofLibrary: "Comics", in: source).filteredSeries.map(\.title) == ["c1", "c2"])
    }

    @Test("After a cancelled first read a library that was not read yet stays, and the next read fills it")
    func cancelledWithAnEmptyLibrary() async throws {
        let library = try await OPDSLibrary()
        let (environment, server, source) = (library.environment, library.server, library.source)
        let (first, gate) = try await library.beginFirstRead()
        defer { gate.open() }
        let comics = try environment.scope(ofLibrary: "Comics", in: source)
        environment.selectedLibraryScope = comics

        environment.cancelRefresh(of: source)
        let result = try await first.end()
        #expect(throws: CancellationError.self) { try result.get() }
        // Nothing but what is stored is there after a launch.
        environment.reloadFromStore()
        #expect(environment.opdsLibraries(for: source.id).map(\.name) == ["Manga", "Novels", "Comics"])
        #expect(environment.selectedLibraryScope == comics)
        #expect(try environment.libraryPage(ofLibrary: "Comics", in: source).filteredSeries.isEmpty)

        gate.open()
        let count = server.requests.count
        try await library.refresh()
        #expect(server.librariesRead(after: count) == ["Comics", "Manga", "Novels"])
        #expect(try environment.libraryPage(ofLibrary: "Comics", in: source).filteredSeries.map(\.title) == ["c1", "c2"])
    }
}

private extension OPDSLibrary {
    /// Begins the first read of three libraries, and returns once its first batch is shown, that of the first
    /// series. The second one is held back until the gate opens.
    func beginFirstRead() async throws -> (refresh: RefreshUnderWay, gate: CatalogServer.Gate) {
        environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
        server.listThreeLibraries()
        let gate = server.hold("/series/m2")
        let refresh = RefreshUnderWay { try await self.refresh() }
        try await eventually("The first batch is not shown") { seriesTitles == ["m1"] }
        return (refresh, gate)
    }
}

private extension AppEnvironment {
    /// The scope that Library has for a stored library, as its rows and chips give it.
    func scope(ofLibrary name: String, in source: Source) throws -> LibraryScope {
        let library = try #require(opdsLibraries(for: source.id).first { $0.name == name })
        return .opdsLibrary(sourceID: source.id, libraryID: library.id)
    }

    /// What Library shows of a stored library.
    func libraryPage(ofLibrary name: String, in source: Source) throws -> LibraryBrowseSnapshot {
        LibraryBrowseSnapshot.build(
            environment: self, scope: try scope(ofLibrary: name, in: source), statusFilter: .all, mediaFilter: .all,
            canRefreshScope: true
        )
    }
}

private extension CatalogServer {
    /// Answers with a catalog of three libraries, whose series have one book each.
    func listThreeLibraries(without dropped: Set<String> = []) {
        let libraries = [("Manga", ["m1", "m2"]), ("Novels", ["n1"]), ("Comics", ["c1", "c2"])]
        self["/opds"] = .feed(Self.navigation([], links: [("Libraries", "/libraries")]))
        self["/libraries"] = .feed(Self.navigation([], links: libraries.map { ($0.0, "/libraries/\($0.0)") }))
        for (name, series) in libraries {
            self["/libraries/\(name)"] = .feed(Self.navigation([], links: [("Series", "/libraries/\(name)/series")]))
            self["/libraries/\(name)/series"] = .feed(Self.navigation(series.filter { !dropped.contains($0) }))
            for one in series { self["/series/\(one)"] = .feed(Self.volumes(["\(one)-1"])) }
        }
    }

    /// The paths that were asked for after the first `count` requests.
    func paths(after count: Int = 0) -> [String] {
        requests.dropFirst(count).compactMap { $0.url?.path }
    }

    /// The libraries in the order in which they were read. The lists of the libraries themselves do not show it,
    /// because they are asked for ahead. The list of series below one is asked for only when that library is read,
    /// and after all lists of the library before it.
    func librariesRead(after count: Int = 0) -> [String] {
        paths(after: count).compactMap { path in
            let parts = path.split(separator: "/")
            return parts.count == 3 && parts[0] == "libraries" && parts[2] == "series" ? String(parts[1]) : nil
        }
    }
}
