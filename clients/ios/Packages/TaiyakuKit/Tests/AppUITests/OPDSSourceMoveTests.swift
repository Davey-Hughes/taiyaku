import Foundation
import SQLite3
import Testing
import ZIPFoundation
@testable import AppUI
import CoreModels
@testable import DownloadEngine
import OPDSClient
import Storage

/// What becomes of the library when the address of an OPDS source changes whose feeds give its books no
/// identifier, so that the address of a book stands in for one.
@MainActor
struct OPDSSourceMoveTests {
    private static let books = [
        Book(1, "Volume 1", series: "Alpha", author: "Aoki"),
        Book(2, "Volume 2", series: "Alpha", author: "Aoki"),
        Book(3, "Volume 1", series: "Beta"),
        Book(4, "Single"),
        Book(5, "Novel", author: "Baba", isEPUB: true),
        Book(6, "Untouched"),
    ]

    // MARK: - A server that moved

    @Test("After its server moved each book is there once, with all the person had in it", arguments: Move.allCases)
    func serverMoves(move: Move) async throws {
        let library = try await MovingLibrary(move)
        library.server.serve(Self.books, below: move.oldPath)
        try await library.refresh()
        try library.read("Alpha/Volume 1", page: 5)
        try library.read("Alpha/Volume 2", page: 9, isCompleted: true)
        try library.read("Single", page: 3)
        library.environment.saveRegroupBreakpoints(
            [2, 6], volumeID: try library.volume("Alpha/Volume 1").id, editionKey: "default"
        )
        try library.environment.progressStore.saveProgress(ReadingProgress(
            volumeID: try library.volume("Novel").id, editionKey: "default", pageIndex: 0, totalPages: 10,
            bookLocator: BookLocator(chapterIndex: 2, chapterProgress: 0.5, bookProgress: 0.3)
        ))
        try await library.download("Beta/Volume 1")
        let before = try library.contents()
        #expect(before.count == 6)

        let server = try await library.moveServer()
        server.serve(Self.books, below: move.newPath)
        // The later refreshes find each book where the first one left it, and miss none.
        for _ in 1...3 {
            try await library.refresh()
            #expect(try library.contents() == before)
            #expect(library.environment.series.map(\.title).sorted() == ["Alpha", "Beta", "Novel", "Single", "Untouched"])
            let alpha = library.environment.series.first { $0.title == "Alpha" }
            #expect(alpha?.volumeCount == 2)
            #expect(alpha?.unreadCount == 1)
            #expect(library.environment.continueReading.map(\.title).sorted() == ["Novel", "Single", "Volume 1"])
        }

        let newAddress = library.source.baseURL!.absoluteString.dropLast("/opds".count)
        for volume in try library.volumes().values {
            library.environment.openReader(volume: volume)
            let edition = try #require(library.environment.activeReaderSession?.editions.first)
            #expect(edition.remoteURL?.absoluteString.hasPrefix(newAddress) == true)
            #expect(edition.streamMetadata?.readingOrder.first?.url.absoluteString.hasPrefix(newAddress) == true)
            #expect(volume.coverURL?.absoluteString.hasPrefix(newAddress) == true)
        }
        #expect(library.environment.series.allSatisfy { $0.coverURL?.absoluteString.hasPrefix(newAddress) == true })
        #expect(library.environment.refreshNotices(for: .all).isEmpty)
        #expect(library.requestsToTheOldAddressSinceTheMove.isEmpty)
    }

    @Test("A book keeps its place when the server renames it after the move, and when the server moves back")
    func renamedAfterMove() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", series: "Alpha")])
        try await library.refresh()
        try library.read("Alpha/Volume 1", page: 5)
        let oldAddress = library.source.baseURL
        let server = try await library.moveServer()
        server.serve([Book(1, "Volume 1", series: "Alpha")])
        try await library.refresh()

        server.serve([Book(1, "First", series: "Omega")])
        try await library.refresh()
        #expect(try library.contents() == ["Omega/First": Content(page: 5)])

        library.server.serve([Book(1, "First", series: "Omega")])
        try await library.edit(baseURL: oldAddress)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contents() == ["Omega/First": Content(page: 5)])
        }
    }

    @Test("A server that gives identifiers keeps the books it has, though their addresses change")
    func identifiersGiven() async throws {
        let library = try await MovingLibrary()
        // Told apart by identifiers that look like addresses, these are two books.
        library.server.serve([Book(1, "Volume 1", series: "Alpha", identifier: "http://one.local/books/1")])
        try await library.refresh()
        try library.read("Alpha/Volume 1", page: 5)
        let server = try await library.moveServer()
        server.serve([Book(1, "Volume 1", series: "Alpha", identifier: "http://two.local/books/1")])
        try await library.refresh()
        let volumes = try library.environment.catalogStore.fetchVolumes(
            seriesID: try #require(library.environment.series.first).id
        )
        #expect(volumes.map(\.progress?.pageIndex) == [5, nil])
        #expect(volumes.map(\.id) == ["one", "two"].map { "\(library.source.id):vol:http://\($0).local/books/1" })
    }

    @Test("Books whose identifiers are addresses on their server stay the same when it moves", arguments: Move.allCases)
    func identifiersOnTheServer(move: Move) async throws {
        let library = try await MovingLibrary(move)
        func books(at address: String) -> [Book] {
            (1...2).map { Book($0, "Volume \($0)", series: "Alpha", identifier: "\(address)/id/\($0)") }
        }
        let address = try #require(library.source.baseURL).absoluteString.dropLast("/opds".count)
        library.server.serve(books(at: String(address)), below: move.oldPath)
        try await library.refresh()
        try library.read("Alpha/Volume 1", page: 5)
        try await library.download("Alpha/Volume 2")
        let server = try await library.moveServer()
        let newAddress = try #require(library.source.baseURL).absoluteString.dropLast("/opds".count)
        server.serve(books(at: String(newAddress)), below: move.newPath)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contents() == [
                "Alpha/Volume 1": Content(page: 5), "Alpha/Volume 2": Content(hasFile: true),
            ])
            let host = try library.volume("Alpha/Volume 1").editions.first?.remoteURL?.host
            #expect(host == library.source.baseURL?.host)
        }
    }

    @Test("A book keeps its place when its server comes to name it by one address, however it is reached")
    func oneIdentifierForAllAddresses() async throws {
        let library = try await MovingLibrary()
        let firstAddress = library.source.baseURL
        func book(on server: CatalogServer) -> Book {
            Book(1, "Volume 1", series: "Alpha", identifier: "http://\(server.host):25600/id/1")
        }
        library.server.serve([book(on: library.server)])
        try await library.refresh()
        try library.read("Alpha/Volume 1", page: 5)
        try await library.moveServer().serve([book(on: library.newServer)])
        try await library.refresh()
        library.server.serve([book(on: library.newServer)])
        try await library.edit(baseURL: firstAddress)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contents() == ["Alpha/Volume 1": Content(page: 5)])
        }
    }

    @Test("A book whose feed links to its manifest only keeps its place when its server moves")
    func manifestOnly() async throws {
        let library = try await MovingLibrary()
        let feed = CatalogServer.feed(volumes: ["""
            {"metadata":{"title":"Single","numberOfPages":10},
             "links":[{"rel":"self","href":"/books/1/manifest","type":"application/webpub+json"}]}
            """])
        library.server["/opds"] = .feed(feed)
        try await library.refresh()
        try library.read("Single", page: 5)
        try await library.moveServer()["/opds"] = .feed(feed)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contentsByPath() == ["/books/1": Content(page: 5)])
        }
    }

    // MARK: - Another server under the same addresses

    @Test("A book of another server under the same address gets nothing of the person's", arguments: [
        Book(1, "Volume 2", series: "Alpha", author: "Aoki"),
        Book(1, "Volume 1", series: "Beta", author: "Aoki"),
        Book(1, "Volume 1", series: "Alpha", author: "Baba"),
        Book(1, "Volume 1", series: "Alpha", author: "Aoki", isEPUB: true),
        Book(1, "Volume 1", series: "Alpha", position: 2, author: "Aoki"),
        Book(1, "Volume 1", series: "Alpha", author: "Aoki", pageCount: 20),
        Book(1, "Volume 1", author: "Aoki", pageCount: 0),
    ])
    func otherServer(other: Book) async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", series: "Alpha", author: "Aoki")])
        try await library.refresh()
        try library.read("Alpha/Volume 1", page: 5)
        try await library.download("Alpha/Volume 1")
        let old = try library.volume("Alpha/Volume 1")

        try await library.moveServer().serve([other])
        for _ in 1...2 {
            try await library.refresh()
            let volumes = try library.allVolumes()
            #expect(volumes.count == 2)
            let kept = try #require(volumes.first { $0.id == old.id })
            #expect(kept.title == old.title)
            #expect(kept.progress?.pageIndex == 5)
            #expect(library.environment.effectiveEditions(for: kept).first?.downloadState.isCompleted == true)
            let new = try #require(volumes.first { $0.id != old.id })
            #expect(new.title == other.title)
            #expect(new.progress == nil)
            #expect(library.environment.effectiveEditions(for: new).first?.downloadState == .remote)
        }
    }

    @Test("Two books without a title are not taken for the same one")
    func untitled() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, nil)])
        try await library.refresh()
        let old = try #require(try library.allVolumes().first)
        try library.environment.progressStore.saveProgress(
            ReadingProgress(volumeID: old.id, editionKey: "default", pageIndex: 5, totalPages: 10)
        )
        try await library.moveServer().serve([Book(1, nil)])
        try await library.refresh()
        #expect(try library.allVolumes().map(\.progress?.pageIndex).sorted { $0 ?? 0 < $1 ?? 0 } == [nil, 5])
    }

    @Test("A third server under the first address does not get the place of a book that moved away from it", arguments: [
        "Alpha", nil,
    ])
    func otherServerAtTheOldAddress(series: String?) async throws {
        let library = try await MovingLibrary()
        let oldAddress = library.source.baseURL
        let old = Book(1, "Volume 1", series: series)
        let other = Book(1, "Other", series: series)
        library.server.serve([old])
        try await library.refresh()
        try library.read(old.name, page: 5)
        let server = try await library.moveServer()
        server.serve([old])
        try await library.refresh()

        library.server.serve([other])
        try await library.edit(baseURL: oldAddress)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contents() == [old.name: Content(page: 5), other.name: Content()])
        }
        try library.read(other.name, page: 7)
        try await library.open(other, from: library.server)
        #expect(library.environment.activeReaderSession?.initialPage == 7)

        // Back at the second server, the first book is listed again.
        try await library.edit(baseURL: server.url("/opds"))
        try await library.refresh()
        #expect(try library.contents() == [old.name: Content(page: 5), other.name: Content(page: 7)])
        #expect(try library.volume(old.name).editions.first?.remoteURL?.host == server.host)
    }

    @Test("A book that comes to the first address of another one does not take its place")
    func bookAtTheFirstAddressOfAnother() async throws {
        let library = try await MovingLibrary()
        let (first, second) = (Book(1, "First"), Book(1, "Second"))
        let firstAddress = library.source.baseURL
        library.server.serve([first])
        try await library.refresh()
        try library.read("First", page: 5)
        try await library.moveServer().serve([first])
        try await library.refresh()

        let third = CatalogServer()
        third.serve([second])
        try await library.edit(baseURL: third.url("/opds"))
        try await library.refresh()
        try library.read("Second", page: 7)
        library.server.serve([second])
        try await library.edit(baseURL: firstAddress)
        try await library.refresh()
        #expect(try library.contents() == ["First": Content(page: 5), "Second": Content(page: 7)])
    }

    @Test("A title alone does not prove that two books are the same", arguments: [
        (Book(1, "Volume 1", pageCount: 0), Book(1, "Volume 1"), false),
        (Book(1, "Volume 1", pageCount: 0), Book(1, "Volume 1", pageCount: 0), false),
        (Book(1, "Volume 1", series: "Alpha", pageCount: 0), Book(1, "Volume 1", author: "Aoki", pageCount: 0), false),
        (Book(1, "Volume 1", author: "Aoki", pageCount: 0), Book(1, "Volume 1", author: "Aoki", pageCount: 0), true),
        (Book(1, "Volume 1", series: "Alpha", pageCount: 0), Book(1, "Volume 1", series: "Alpha"), true),
        (Book(1, "Volume 1"), Book(1, "Volume 1", author: "Aoki"), true),
    ])
    func titleAlone(stored: Book, other: Book, isSame: Bool) async throws {
        let library = try await MovingLibrary()
        library.server.serve([stored])
        try await library.refresh()
        try library.read(stored.name, page: 5)
        try await library.moveServer().serve([other])
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contentsByPath() == (
                isSame ? ["/books/1": Content(page: 5)] : ["elsewhere:/books/1": Content(page: 5), "/books/1": Content()]
            ))
        }
    }

    @Test("Back at the first address, the catalog browser opens a book at its place before the refresh", arguments: [
        false, true,
    ], [false, true])
    func backAtTheFirstAddress(nameIsTaken: Bool, isEPUB: Bool) async throws {
        let library = try await MovingLibrary()
        let firstAddress = library.source.baseURL
        let book = Book(1, "Single", isEPUB: isEPUB)
        var expected = ["Single": Content(page: 3)]
        if nameIsTaken {
            // The book gets another name than its address, because one that was there before still has that.
            let earlier = Book(1, "Earlier")
            library.server.serve([earlier])
            try await library.refresh()
            try library.read("Earlier", page: 1)
            let second = CatalogServer()
            second.serve([earlier])
            try await library.edit(baseURL: second.url("/opds"))
            try await library.refresh()
            try await library.edit(baseURL: firstAddress)
            expected["Earlier"] = Content(page: 1)
        }
        library.server.serve([book])
        try await library.refresh()
        try library.read("Single", page: 3)
        let server = try await library.moveServer()
        server.serve([book])
        try await library.refresh()
        try await library.edit(baseURL: firstAddress)

        try await library.open(book, from: library.server)
        let session = try #require(library.environment.activeReaderSession)
        #expect(session.initialPage == 3)
        for page in [7, 8] {
            library.environment.saveProgress(
                ReadingProgress(volumeID: session.volume.id, editionKey: "default", pageIndex: page, totalPages: 10),
                sourceID: library.source.id
            )
            try await library.refresh()
            expected["Single"] = Content(page: page)
            #expect(try library.contents() == expected)
        }
        library.environment.finishReaderSession(seriesID: nil)

        // What was read under this address is not the place of the next book to come here.
        try await library.edit(baseURL: server.url("/opds"))
        try await library.refresh()
        library.server.serve([Book(1, "Later")])
        try await library.edit(baseURL: firstAddress)
        try await library.refresh()
        expected["Later"] = Content()
        #expect(try library.contents() == expected)
    }

    @Test("Switching between two addresses keeps the place, also with the server under a path at one of them", arguments: [
        false, true,
    ])
    func twoAddresses(refreshesArePartial: Bool) async throws {
        let library = try await MovingLibrary(.toALowerPath)
        let book = Book(1, "Single")
        let links = refreshesArePartial ? [("Missing", "/missing")] : []
        library.server.serve([book], links: links)
        library.newServer.serve([book], below: "/komga", links: links)
        let addresses = [library.source.baseURL, try #require(URL(string: "https://\(library.newServer.host)/komga/opds"))]
        try await library.refresh()
        for page in 1...6 {
            try library.read("Single", page: page)
            try await library.edit(baseURL: addresses[page % 2])
            try await library.refresh()
            #expect(try library.contents() == ["Single": Content(page: page)])
            #expect(try library.volume("Single").editions.first?.remoteURL?.host == addresses[page % 2]?.host)
        }
    }

    @Test("Back at the first address, the catalog browser downloads a book into the volume it has")
    func downloadedBackAtTheFirstAddress() async throws {
        let library = try await MovingLibrary()
        let firstAddress = library.source.baseURL
        let book = Book(1, "Single")
        library.server.serve([book])
        try await library.refresh()
        try library.read("Single", page: 3)
        try await library.moveServer().serve([book])
        try await library.refresh()
        try await library.edit(baseURL: firstAddress)

        let publication = try await library.publication(of: book, from: library.server)
        try library.environment.enqueueOPDSPublicationDownload(publication, source: library.source)
        library.transport.finish(try #require(library.transport.started.last).id, with: try library.makeCBZ())
        await library.environment.downloadManager.waitForPendingCommits()
        library.environment.reloadFromStore()
        for _ in 1...2 {
            #expect(try library.contentsByPath() == ["/books/1": Content(page: 3, hasFile: true)])
            try await library.refresh()
        }
    }

    @Test("The paths that a server was under are known until the source is deleted, without any password")
    func formerAddresses() async throws {
        let library = try await MovingLibrary(.toAHigherPath)
        func stored() -> [String: [String]] {
            library.defaults.dictionary(forKey: "dev.taiyaku.opdsFormerAddresses.v1") as? [String: [String]] ?? [:]
        }
        let first = "http://\(library.server.host):25600/komga/opds"
        library.server.serve([Book(1, "Single")], below: "/komga")
        library.server["/komga/opds?key=secret"] = library.server["/komga/opds"]
        try await library.edit(baseURL: URL(string: "http://reader:secret@\(library.server.host):25600/komga/opds?key=secret#secret"))
        #expect(stored().isEmpty)
        for _ in 1...2 {
            try await library.refresh()
            #expect(stored() == [library.source.id: [first]])
        }
        try library.read("Single", page: 5)
        // The person mistypes the new address first.
        try await library.edit(baseURL: URL(string: "http://wrong.local/komga/opds"))
        let server = try await library.moveServer()
        #expect(stored() == [library.source.id: [first]])
        server.serve([Book(1, "Single")])
        try library.relaunch()
        try await library.refresh()
        #expect(try library.contentsByPath() == ["/books/1": Content(page: 5)])
        #expect(stored() == [library.source.id: [first, "http://\(server.host):25600/opds"]])
        try library.environment.deleteSource(library.source)
        #expect(stored().isEmpty)
    }

    /// An address that a person enters on the way to the right one.
    struct Detour: Sendable, CustomTestStringConvertible {
        enum Answer {
            case none, nothing, aFailedList
        }

        var isOnTheOldServer = true
        let path: String
        /// What a refresh gets there, or `nil` when the person corrects the address before one.
        var answer: Answer?

        var testDescription: String {
            "\(isOnTheOldServer ? "old" : "wrong")\(path) \(answer as Any)"
        }
    }

    @Test("An address at which no refresh found a book does not keep the books from moving", arguments: [
        (Move.toALowerPath, [Detour(path: "/komga")]),
        (.toALowerPath, [Detour(path: "/komga", answer: Detour.Answer.none)]),
        (.toALowerPath, [Detour(path: "/komga", answer: .nothing)]),
        (.toALowerPath, [Detour(path: "/komga", answer: .aFailedList)]),
        (.toALowerPath, [Detour(isOnTheOldServer: false, path: "/komga", answer: Detour.Answer.none)]),
        (.toALowerPath, [Detour(path: "/komga"), Detour(isOnTheOldServer: false, path: "")]),
        (.toAHigherPath, [Detour(path: "")]),
        (.toAHigherPath, [Detour(path: "", answer: Detour.Answer.none), Detour(isOnTheOldServer: false, path: "/komga")]),
        (.host, [Detour(path: "/komga", answer: Detour.Answer.none)]),
    ], [false, true])
    func detours(way: (move: Move, detours: [Detour]), isFromBefore: Bool) async throws {
        let library = try await MovingLibrary(way.move)
        library.server.serve(Self.books, below: way.move.oldPath)
        try await library.refresh()
        try library.read("Alpha/Volume 1", page: 5)
        try await library.download("Single")
        let before = try library.contents()
        if isFromBefore {
            // The library of an app that kept no addresses.
            library.defaults.removeObject(forKey: "dev.taiyaku.opdsFormerAddresses.v1")
        }
        for detour in way.detours {
            let server = detour.isOnTheOldServer ? library.server : CatalogServer()
            switch detour.answer {
            case nil, .some(.none): server["\(detour.path)/opds"] = nil
            case .nothing: server.serve([], below: detour.path)
            case .aFailedList: server.serve([], below: detour.path, links: [("Books", "/missing")])
            }
            try await library.edit(baseURL: URL(string: "http://\(server.host):25600\(detour.path)/opds"))
            if detour.answer != nil {
                try? await library.refresh()
            }
        }
        try await library.moveServer().serve(Self.books, below: way.move.newPath)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contents() == before)
        }
    }

    @Test("Addresses that a person corrects before the first refresh do not count", arguments: [1, 2])
    func correctedBeforeTheFirstRefresh(corrections: Int) async throws {
        // The first address was "/komga/opds".
        let library = try await MovingLibrary(.toAHigherPath)
        if corrections == 2 {
            try await library.edit(baseURL: URL(string: "http://\(library.server.host):25600/komga/opds/v2"))
        }
        try await library.edit(baseURL: URL(string: "http://\(library.server.host):25600/opds"))
        library.server.serve([Book(1, "Single")])
        try await library.refresh()
        try library.read("Single", page: 5)
        library.newServer.serve([Book(1, "Single")], below: "/komga")
        try await library.edit(baseURL: library.newServer.url("/komga/opds"))
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contentsByPath() == ["/komga/books/1": Content(page: 5)])
        }
    }

    @Test("Books that the links of the catalog have at another port than its own follow it too", arguments: [
        ("", ""), ("/komga", ""), ("", "/komga"),
    ], [false, true])
    func linksToAnotherPort(paths: (old: String, new: String), staysOnTheHost: Bool) async throws {
        let library = try await MovingLibrary()
        let book = Book(1, "Single")
        library.server["\(paths.old)/opds"] = .feed(CatalogServer.feed(
            volumes: [book.entry(below: "http://\(library.server.host):8080\(paths.old)")]
        ))
        try await library.edit(baseURL: URL(string: "http://\(library.server.host):25600\(paths.old)/opds"))
        try await library.refresh()
        library.read(try #require(try library.allVolumes().first), page: 5)
        let server = staysOnTheHost ? library.server : library.newServer
        let address = "https://\(server.host):8443\(paths.new)"
        server["\(paths.new)/opds"] = .feed(CatalogServer.feed(volumes: [book.entry(below: address)]))
        try await library.edit(baseURL: URL(string: "\(address)/opds"))
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contentsByPath() == ["\(paths.new)/books/1": Content(page: 5)])
        }
    }

    @Test("The books follow when a server begins to write its links with another name than the source has")
    func linksWithAnotherName() async throws {
        let library = try await MovingLibrary()
        func serve(on server: CatalogServer) {
            library.server.serve([], links: [("Own", "http://\(server.host):25600/own")])
            server["/own"] = .feed(CatalogServer.feed(volumes: [Self.shared.entry(below: "")]))
        }
        serve(on: library.server)
        try await library.refresh()
        try library.read(Self.shared.name, page: 5)
        serve(on: library.newServer)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contentsByPath() == ["elsewhere:/books/1": Content(page: 5)])
        }
    }

    @Test("Links that a server behind a TLS proxy writes with its old scheme do not keep its books from moving", arguments: [
        false, true,
    ])
    func linksWithTheOldScheme(refreshIsPartial: Bool) async throws {
        let library = try await MovingLibrary(.scheme)
        let lists = [("Own", "http://\(library.server.host):25600/own")] + (refreshIsPartial ? [("Missing", "/missing")] : [])
        library.server.serve([], links: lists)
        library.server["/own"] = .feed(CatalogServer.feed(volumes: [Self.shared.entry(below: "")]))
        try await library.refresh()
        try library.read(Self.shared.name, page: 5)
        try await library.moveServer()
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contentsByPath() == ["/books/1": Content(page: 5)])
        }
    }

    @Test("After the path alone changed nothing is lost, wherever the server moves then", arguments: [
        ["", "/komga"], ["/komga", ""],
    ], [["/komga"], [""], ["/komga", ""], ["", "/komga"]])
    func pathAndThenServer(paths: [String], later: [String]) async throws {
        let library = try await MovingLibrary()
        let book = Book(1, "Single")
        var entries: [Content] = []
        for (path, page) in zip(paths, [5, 7]) {
            library.server.serve([book], below: path)
            try await library.edit(baseURL: URL(string: "http://\(library.server.host):25600\(path)/opds"))
            try await library.refresh()
            let volume = try #require(try library.volumesByPath()["\(path)/books/1"])
            library.read(volume, page: page)
            try await library.put(Self.done, on: volume)
            entries.append(Content(page: page, hasFile: true))
        }
        for path in later {
            let server = CatalogServer()
            server.serve([book], below: path)
            try await library.edit(baseURL: server.url("\(path)/opds"))
            for _ in 1...3 {
                try await library.refresh()
                let contents = try library.allContents()
                #expect(contents.count == 2)
                #expect(entries.allSatisfy(contents.contains))
                #expect(try library.allVolumes().filter { $0.editions.first?.remoteURL?.host == server.host }.count == 1)
            }
        }
    }

    // MARK: - Books whose paths end alike

    private static let english = Book(1, "Volume 1", series: "Berserk", path: "/manga/Berserk/1")
    private static let japanese = Book(1, "Volume 1", series: "Berserk", path: "/ja/manga/Berserk/1")

    /// The volumes of an edition, all with the names they have in every other edition.
    private static func edition(_ numbers: some Sequence<Int>, at path: String) -> [Book] {
        numbers.map { Book($0, "Volume \($0)", series: "Berserk", path: "\(path)/Berserk/\($0)") }
    }

    @Test("Two editions whose paths end alike keep what is theirs when their server moves", arguments: Move.allCases, [
        false, true,
    ])
    func editionsOfOneTitle(move: Move, translationFirst: Bool) async throws {
        let library = try await MovingLibrary(move)
        library.server.serve([Self.english, Self.japanese], below: move.oldPath)
        try await library.refresh()
        let paths = [Self.english, Self.japanese].compactMap(\.path)
        var files: [String] = []
        for (path, page) in zip(paths, [5, 9]) {
            let volume = try #require(try library.volumesByPath()[move.oldPath + path])
            library.read(volume, page: page)
            try await library.put(Self.done, on: volume)
            files.append(try #require(library.environment.effectiveEditions(for: volume).first?.downloadState.localPath))
        }

        let server = try await library.moveServer()
        server.serve(translationFirst ? [Self.japanese, Self.english] : [Self.english, Self.japanese], below: move.newPath)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contentsByPath() == [
                move.newPath + paths[0]: Content(page: 5, hasFile: true),
                move.newPath + paths[1]: Content(page: 9, hasFile: true),
            ])
            let volumes = try library.volumesByPath()
            #expect(paths.map { path in
                volumes[move.newPath + path].flatMap {
                    library.environment.effectiveEditions(for: $0).first?.downloadState.localPath
                }
            } == files)
        }
    }

    @Test("An edition that its server drops does not become one with the translation that is left")
    func editionDropped() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Self.english, Self.japanese])
        try await library.refresh()
        let volumes = try library.volumesByPath()
        library.read(try #require(volumes["/ja/manga/Berserk/1"]), page: 9)
        library.read(try #require(volumes["/manga/Berserk/1"]), page: 5)
        try await library.put(Self.done, on: try #require(volumes["/manga/Berserk/1"]))
        library.server.serve([Self.japanese])
        for _ in 1...3 {
            try await library.refresh()
            #expect(try library.contentsByPath() == [
                "/manga/Berserk/1": Content(page: 5, hasFile: true), "/ja/manga/Berserk/1": Content(page: 9),
            ])
        }
    }

    @Test("A translation that comes with the move does not get the place of the book", arguments: [false, true])
    func newTranslation(translationFirst: Bool) async throws {
        let library = try await MovingLibrary()
        library.server.serve([Self.english])
        try await library.refresh()
        library.read(try #require(try library.allVolumes().first), page: 5)
        let server = try await library.moveServer()
        server.serve(translationFirst ? [Self.japanese, Self.english] : [Self.english, Self.japanese])
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contentsByPath() == [
                "/manga/Berserk/1": Content(page: 5), "/ja/manga/Berserk/1": Content(),
            ])
        }
    }

    @Test("A book goes to neither of two that it can be as well", arguments: [false, true])
    func noTelling(reversed: Bool) async throws {
        let library = try await MovingLibrary()
        library.server.serve([Self.english])
        try await library.refresh()
        library.read(try #require(try library.allVolumes().first), page: 5)
        let books = Self.edition([1], at: "/ja/manga") + Self.edition([1], at: "/en/manga")
        let server = try await library.moveServer()
        server.serve(reversed ? books.reversed() : books)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contentsByPath() == [
                "elsewhere:/manga/Berserk/1": Content(page: 5),
                "/ja/manga/Berserk/1": Content(), "/en/manga/Berserk/1": Content(),
            ])
        }
    }

    @Test("A server that moves and drops half of its books at once gives none of their places to others", arguments: [
        Move.host, .toALowerPath,
    ])
    func halfOfTheBooksDropped(move: Move) async throws {
        let library = try await MovingLibrary(move)
        library.server.serve(Self.edition(1...8, at: "/manga") + Self.edition(1...8, at: "/ja/manga"))
        try await library.refresh()
        for (path, volume) in try library.volumesByPath() {
            library.read(volume, page: Self.page(ofBookAt: path))
        }
        let kept = Self.edition([1, 3, 5, 7], at: "/manga") + Self.edition([2, 3, 4, 8], at: "/ja/manga")
        let server = try await library.moveServer()
        server.serve(kept.reversed(), below: move.newPath)
        for _ in 1...2 {
            try await library.refresh()
            let contents = try library.contentsByPath()
            #expect(contents.count == 16)
            #expect(Set(contents.keys.filter { !$0.hasPrefix("elsewhere:") }) == Set(kept.map { move.newPath + $0.path! }))
            for (path, content) in contents {
                #expect(content == Content(page: Self.page(ofBookAt: path)), "\(path)")
            }
        }
    }

    /// A place for each book of `edition` by which it can be told from the others.
    private static func page(ofBookAt path: String) -> Int {
        let number = Int(path.split(separator: "/").last!)!
        return path.contains("/ja/") || path.contains("/jp/") ? 100 + number : number
    }

    @Test("Two libraries of one server that move to different paths do not get each other's places", arguments: [
        (5, 3), (4, 4), (3, 5), (1, 1),
    ], [
        ("/en/manga", "/jp/manga"), ("/en/manga", "/ja/manga"), ("/manga", "/jp/manga"),
        ("/en/manga", "/new/ja/manga"), ("/new/manga", "/new/jp/manga"),
    ])
    func librariesMoveApart(sizes: (english: Int, japanese: Int), paths: (english: String, japanese: String)) async throws {
        let library = try await MovingLibrary()
        library.server.serve(
            Self.edition(1...sizes.english, at: "/manga") + Self.edition(1...sizes.japanese, at: "/ja/manga")
        )
        try await library.refresh()
        for (path, volume) in try library.volumesByPath() {
            library.read(volume, page: Self.page(ofBookAt: path))
        }
        let server = try await library.moveServer()
        server.serve(
            Self.edition(1...sizes.japanese, at: paths.japanese) + Self.edition(1...sizes.english, at: paths.english)
        )
        for _ in 1...2 {
            try await library.refresh()
            let contents = try library.contentsByPath()
            for (path, content) in contents where content.page != nil {
                #expect(content.page == Self.page(ofBookAt: path), "\(path)")
            }
            #expect(contents.values.compactMap(\.page).count == sizes.english + sizes.japanese)
        }
    }

    @Test("A translation that has gained volumes does not get the places of an edition that is gone")
    func translationTakesOver() async throws {
        let library = try await MovingLibrary()
        library.server.serve(Self.edition(1...5, at: "/manga") + Self.edition([1], at: "/ja/manga"))
        try await library.refresh()
        for (path, volume) in try library.volumesByPath() {
            library.read(volume, page: Self.page(ofBookAt: path))
        }
        let server = try await library.moveServer()
        server.serve(Self.edition(1...5, at: "/ja/manga"))
        for _ in 1...2 {
            try await library.refresh()
            let contents = try library.contentsByPath()
            #expect(contents.count == 10)
            for (path, content) in contents {
                let isNew = path.hasPrefix("/ja/") && !path.hasSuffix("/1")
                #expect(content.page == (isNew ? nil : Self.page(ofBookAt: path)), "\(path)")
            }
        }
    }

    @Test("A translation under the old path of the source and the book itself both keep what is theirs", arguments: [
        ["/en"], ["/en", "/en"],
    ], [(false, false), (false, true), (true, false), (true, true)])
    func translationUnderTheOldPath(
        roots: [String], order: (translationIsReadLast: Bool, bookComesLater: Bool)
    ) async throws {
        let library = try await MovingLibrary()
        let (book, translation) = (Self.english, Self.edition([1], at: "/en/manga")[0])
        func move(to server: CatalogServer, _ root: String, with books: [Book]) async throws {
            server["\(root)/opds"] = .feed(CatalogServer.feed(volumes: books.map { $0.entry(below: "") }))
            try await library.edit(baseURL: server.url("\(root)/opds"))
            try await library.refresh()
        }
        for (index, root) in roots.enumerated() {
            let isLast = index == roots.count - 1
            try await move(to: CatalogServer(), root, with: [translation] + (isLast || !order.bookComesLater ? [book] : []))
        }
        let places = [("/manga/Berserk/1", 3), ("/en/manga/Berserk/1", 7)]
        for (path, page) in order.translationIsReadLast ? places : places.reversed() {
            let volume = try #require(try library.volumesByPath()[path])
            library.read(volume, page: page)
            try await library.put(Self.done, on: volume)
        }
        try await move(to: library.newServer, "", with: [book])
        for _ in 1...3 {
            #expect(try library.contentsByPath() == [
                "/manga/Berserk/1": Content(page: 3, hasFile: true),
                "elsewhere:/en/manga/Berserk/1": Content(page: 7, hasFile: true),
            ])
            try await library.refresh()
        }
    }

    @Test("A translation that came later and the book itself both keep what is theirs")
    func laterTranslationUnderTheOldPath() async throws {
        let library = try await MovingLibrary()
        let (book, translation) = (Self.english, Self.edition([1], at: "/en/manga")[0])
        for (server, root, books) in [
            (library.server, "/en", [book]), (CatalogServer(), "/en", [book, translation]), (library.newServer, "", [book]),
        ] {
            server["\(root)/opds"] = .feed(CatalogServer.feed(volumes: books.map { $0.entry(below: "") }))
            try await library.edit(baseURL: server.url("\(root)/opds"))
            try await library.refresh()
            let volumes = try library.volumesByPath()
            if books.count == 2 {
                library.read(try #require(volumes["/manga/Berserk/1"]), page: 3)
                library.read(try #require(volumes["/en/manga/Berserk/1"]), page: 7)
            }
        }
        for _ in 1...3 {
            #expect(try library.contentsByPath() == [
                "/manga/Berserk/1": Content(page: 3), "elsewhere:/en/manga/Berserk/1": Content(page: 7),
            ])
            try await library.refresh()
        }
    }

    @Test("A book goes to the source's own server, not to one that the catalog links to", arguments: [false, true], [
        false, true,
    ])
    func linkedServerHasTheSameBook(isKnown: Bool, isListedFirst: Bool) async throws {
        let library = try await MovingLibrary()
        let mirror = CatalogServer()
        let book = Book(1, "Volume 1", series: "Alpha")
        mirror.serve([book])
        func serve(on server: CatalogServer, withMirror: Bool) {
            let links = [("Own", "/own")] + (withMirror ? [("Mirror", mirror.url("/opds").absoluteString)] : [])
            server.serve([], links: isListedFirst ? links.reversed() : links)
            server["/own"] = .feed(CatalogServer.feed(volumes: [book.entry(below: "")]))
        }
        serve(on: library.server, withMirror: isKnown)
        try await library.refresh()
        library.read(try #require(try library.volumesByPath()["/books/1"]), page: 5)
        serve(on: try await library.moveServer(), withMirror: true)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contentsByPath() == ["/books/1": Content(page: 5), "elsewhere:/books/1": Content()])
        }
    }

    // MARK: - A change that goes wrong

    @Test("A book whose change cannot be stored stays as it was, and follows with the next refresh")
    func changeCannotBeStored() async throws {
        let library = try await MovingLibrary()
        library.server.serve(Self.books)
        try await library.refresh()
        try library.read("Alpha/Volume 1", page: 5)
        try library.read("Single", page: 3)
        try await library.download("Single")
        let before = try library.contents()
        let rows = try library.rows()

        try await library.moveServer().serve(Self.books)
        try library.execute("""
            CREATE TRIGGER fail BEFORE INSERT ON editions WHEN NEW.remoteURL LIKE '%/5.epub'
            BEGIN SELECT RAISE(ABORT, 'no'); END
            """)
        await #expect(throws: (any Error).self) {
            try await library.refresh()
        }
        #expect(try library.rows() == rows)
        #expect(try library.contents() == before)

        try library.execute("DROP TRIGGER fail")
        try await library.refresh()
        #expect(try library.contents() == before)
    }

    enum Trouble: CaseIterable {
        case rootFails, listFails, cancelled
    }

    @Test("A refresh after the move that fails, is partial or is cancelled leaves every book usable", arguments: Trouble.allCases)
    func refreshGoesWrong(trouble: Trouble) async throws {
        let library = try await MovingLibrary()
        library.server.serve(Self.books)
        try await library.refresh()
        try library.read("Alpha/Volume 1", page: 5)
        try library.read("Beta/Volume 1", page: 2)
        try await library.download("Beta/Volume 1")
        try await library.download("Single")
        let before = try library.contents()

        let server = try await library.moveServer()
        // Alone in a list, a book does not say which series it is in.
        server.serve([Book(1, "Volume 1", author: "Aoki"), Self.books[1]], links: [("More", "/more")])
        let gate = server.hold("/more")
        if trouble == .rootFails {
            server["/opds"] = .status(503)
        }
        let refresh = Task { try await library.refresh() }
        if trouble != .rootFails {
            await gate.reached()
            if trouble == .cancelled {
                try await library.edit(baseURL: library.source.baseURL)
            }
            gate.open()
        }
        _ = await refresh.result

        #expect(try library.contents() == before)
        for name in ["Beta/Volume 1", "Single"] {
            library.environment.openReader(volume: try library.volume(name))
            let edition = try #require(library.environment.activeReaderSession?.editions.first)
            let path = try #require(edition.downloadState.localPath)
            #expect(FileManager.default.fileExists(atPath: path))
        }

        server.serve(Self.books)
        try await library.refresh()
        #expect(try library.contents() == before)
    }

    // MARK: - Downloads

    @Test("A downloaded file opens, shows its cover, counts as storage and goes with its download")
    func downloadedFile() async throws {
        let library = try await MovingLibrary()
        library.server.serve(Self.books)
        try await library.refresh()
        try await library.download("Single")
        let size = library.environment.totalDownloadedBytes()
        #expect(size > 0)
        try await library.moveServer().serve(Self.books)
        try await library.refresh()

        try library.relaunch()
        let volume = try library.volume("Single")
        let edition = try #require(library.environment.effectiveEditions(for: volume).first)
        let path = try #require(edition.downloadState.localPath)
        let provider = try #require(library.environment.makePageProvider(for: volume, edition: edition))
        #expect(try await provider.pageData(at: 0) == MovingLibrary.png)
        let cover = try #require(library.environment.preferredCoverURL(for: volume))
        #expect(cover.isFileURL)
        #expect(library.environment.totalDownloadedBytes() == size)

        try library.environment.deleteDownload(sourceID: library.source.id, volumeID: volume.id, editionKey: "default")
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(!FileManager.default.fileExists(atPath: cover.path))
        #expect(library.environment.totalDownloadedBytes() == 0)
        #expect(try library.filesInDownloads().isEmpty)
    }

    @Test("A download that runs during the change stops, and ends up with its book once it is resumed", arguments: [false, true])
    func runningDownload(endsWhileTheAppIsNotRunning: Bool) async throws {
        let library = try await MovingLibrary()
        library.server.serve(Self.books)
        try await library.refresh()
        let id = try library.startDownload("Single")
        try await library.moveServer().serve(Self.books)
        try await library.refresh()
        let stopped = try #require(library.environment.downloadManager.record(for: id))
        #expect(stopped.state == .paused)
        try library.environment.resumeDownload(record: stopped)

        if endsWhileTheAppIsNotRunning {
            try library.relaunch(withRunningDownloads: [id])
        }
        library.transport.finish(id, with: try library.makeCBZ())
        await library.environment.downloadManager.waitForPendingCommits()
        library.environment.reloadFromStore()
        let contents = try library.contents()
        #expect(contents.count == 6)
        #expect(contents["Single"] == Content(hasFile: true))
        #expect(library.environment.downloadManager.downloads.count == 1)
    }

    @Test("A download that has not ended is fetched from the new address, from its start", arguments: [false, true])
    func unfinishedDownloads(feedGivesIdentifiers: Bool) async throws {
        let library = try await MovingLibrary()
        let books = feedGivesIdentifiers ? Self.books.map { book in
            Book(
                book.number, book.title, series: book.series, author: book.author, isEPUB: book.isEPUB,
                identifier: "urn:uuid:\(book.number)"
            )
        } : Self.books
        library.server.serve(books)
        try await library.refresh()
        let manager = library.environment.downloadManager
        let paused = try library.startDownload("Alpha/Volume 1")
        try manager.pause(id: paused)
        let failed = try library.startDownload("Alpha/Volume 2")
        library.transport.fail(failed)
        let running = [try library.startDownload("Beta/Volume 1"), try library.startDownload("Single")]
        let queued = try library.startDownload("Novel")
        #expect(library.transport.started.map(\.id) == [paused, failed] + running)

        let server = try await library.moveServer()
        server.serve(books)
        try await library.refresh()
        #expect(library.transport.started.count == 4)
        try library.environment.retryDownload(record: try #require(manager.record(for: failed)))
        for id in [paused, queued] + running {
            let record = try #require(manager.record(for: id))
            #expect(record.state == .paused)
            try library.environment.resumeDownload(record: record)
            // Makes room for the next.
            library.transport.fail(id)
        }
        let restarted = library.transport.started.dropFirst(4)
        #expect(Set(restarted.map(\.id)) == Set([paused, failed, queued] + running))
        for request in restarted {
            #expect(request.remoteURL.host == server.host)
            #expect(request.resumeData == nil)
            #expect(request.authHeader?.origin.host == server.host)
        }

        try library.relaunch()
        #expect(library.environment.downloadManager.record(for: paused)?.remoteURL?.host == server.host)
    }

    @Test("The app goes on while the downloads of many books get their new address")
    func manyDownloads() async throws {
        let library = try await MovingLibrary()
        let books = (1...100).map { Book($0, "Book \($0)") }
        library.server.serve(books)
        try await library.refresh()
        for volume in try library.allVolumes() {
            try library.environment.enqueueDownload(volume: volume, editions: volume.editions)
        }
        let server = try await library.moveServer()
        server.serve(books)
        let manager = library.environment.downloadManager
        var counts: Set<Int> = []
        let app = Task { @MainActor in
            while !Task.isCancelled {
                counts.insert(manager.downloads.values.count { $0.remoteURL?.host == server.host })
                await Task.yield()
            }
        }
        try await library.refresh()
        app.cancel()
        #expect(manager.downloads.values.count { $0.remoteURL?.host == server.host } == 100)
        #expect(counts.contains { (1..<100).contains($0) })
    }

    /// `SourceEditTests` has the transfers that run during the change, on the real transport.
    @Test("A transfer that is paused before the change does not go on at the old address", arguments: [false, true])
    func pausedAroundTheMove(resumeDataIsLate: Bool) async throws {
        let library = try await MovingLibrary()
        library.server.serve(Self.books)
        try await library.refresh()
        let id = try library.startDownload("Single")
        library.transport.holdsResumeData = resumeDataIsLate
        try library.environment.downloadManager.pause(id: id)
        let server = try await library.moveServer()
        server.serve(Self.books)
        try await library.refresh()
        library.transport.holdsResumeData = false
        try library.environment.resumeDownload(record: try #require(library.environment.downloadManager.record(for: id)))
        let request = try #require(library.transport.started.last)
        #expect(library.transport.started.count == 2)
        #expect(request.remoteURL.host == server.host)
        #expect(request.resumeData == nil)

        // From here on it is an ordinary download again.
        try library.environment.downloadManager.pause(id: id)
        try library.environment.resumeDownload(record: try #require(library.environment.downloadManager.record(for: id)))
        #expect(library.transport.started.last?.resumeData != nil)
    }

    // MARK: - An open reader

    @Test("A reader that is open during the change goes on saving to its book", arguments: [false, true])
    func openReader(openedFromTheCatalogBrowser: Bool) async throws {
        let library = try await MovingLibrary()
        let single = Self.books[3]
        library.server.serve(Self.books)
        try await library.refresh()
        try library.read("Single", page: 3)
        let server = try await library.moveServer()
        server.serve(Self.books)
        if openedFromTheCatalogBrowser {
            try await library.open(single, from: server)
        } else {
            library.environment.openReader(volume: try library.volume("Single"))
        }
        let session = try #require(library.environment.activeReaderSession)
        func turn(to page: Int) {
            library.environment.saveProgress(
                ReadingProgress(volumeID: session.volume.id, editionKey: "default", pageIndex: page, totalPages: 10),
                sourceID: library.source.id, seriesID: session.volume.seriesID
            )
        }
        turn(to: 4)
        try await library.refresh()
        #expect(try library.contents()["Single"] == Content(page: 4))
        turn(to: 6)
        library.environment.saveRegroupBreakpoints([2], volumeID: session.volume.id, editionKey: "default")
        library.environment.finishReaderSession(seriesID: session.volume.seriesID)
        for _ in 1...2 {
            #expect(try library.contents()["Single"] == Content(page: 6, breakpoints: [2]))
            #expect(try library.contents().count == 6)
            try await library.refresh()
        }
        library.environment.clearRegroupBreakpoints(volumeID: session.volume.id, editionKey: "default")
        #expect(try library.contents()["Single"] == Content(page: 6))
    }

    @Test("The catalog browser opens a book that moved at its place, and downloads it into the same one")
    func catalogBrowser() async throws {
        let library = try await MovingLibrary()
        library.server.serve(Self.books)
        try await library.refresh()
        try library.read("Single", page: 3)
        try library.read("Alpha/Volume 1", page: 4)
        let server = try await library.moveServer()
        server.serve(Self.books)
        try await library.refresh()

        try await library.open(Self.books[4], from: server)
        #expect(library.environment.activeReaderSession?.volume.id == (try library.volume("Novel").id))
        try await library.open(Self.books[3], from: server)
        #expect(library.environment.activeReaderSession?.initialPage == 3)
        for (book, page, renamed) in [
            (Self.books[3], 3, Book(4, "Renamed")), (Self.books[0], 4, Book(1, "First", series: "Alpha", author: "Aoki")),
        ] {
            let publication = try await library.publication(of: book, from: server)
            try library.environment.enqueueOPDSPublicationDownload(publication, source: library.source)
            library.transport.finish(try #require(library.transport.started.last).id, with: try library.makeCBZ())
            await library.environment.downloadManager.waitForPendingCommits()
            #expect(try library.contents().count == 6)
            #expect(try library.contents()[book.name] == Content(page: page, hasFile: true))

            // The library still knows which entry is which.
            server.serve(Self.books.filter { $0.number != book.number } + [renamed])
            try await library.refresh()
            #expect(try library.contents().count == 6)
            #expect(try library.contents()[renamed.name] == Content(page: page, hasFile: true))
            server.serve(Self.books)
            try await library.refresh()
        }
        #expect(library.environment.series.count == 5)
    }

    @Test("A manifest is kept with its book, but does not lead it back when it arrives after the change", arguments: [
        false, true,
    ])
    func manifest(arrivesAfterTheMove: Bool) async throws {
        let library = try await MovingLibrary()
        let listed = Book(1, "Volume 1", series: "Alpha", pageCount: 0)
        library.server.serve([listed])
        library.server["/manifest"] = .feed(Book(1, "Volume 1").entry(below: ""))
        try await library.refresh()
        let volume = try library.volume("Alpha/Volume 1")
        var edition = try #require(volume.editions.first)
        edition.streamMetadata = OPDSStreamMetadata(manifestURL: library.server.url("/manifest"))
        let gate = library.server.hold("/manifest")
        let hydration = Task { [edition] in
            try await library.environment.hydrateOPDSManifest(for: volume, edition: edition)
        }
        await gate.reached()
        if arrivesAfterTheMove {
            try await library.moveServer().serve([listed])
            try await library.refresh()
        }
        gate.open()
        _ = try await hydration.value

        let stored = try #require(try library.volume("Alpha/Volume 1").editions.first)
        #expect(stored.remoteURL?.host == library.source.baseURL?.host)
        if arrivesAfterTheMove {
            #expect(stored.pageCount == 0)
            #expect(stored.streamMetadata == nil)
            library.newServer.serve([Book(1, "Renamed", series: "Alpha", pageCount: 0)])
            try await library.refresh()
            #expect(try library.contentsByPath() == ["/books/1": Content()])
        } else {
            #expect(stored.pageCount == 10)
            #expect(stored.streamMetadata?.readingOrder.count == 1)
        }
    }

    // MARK: - A library that has a book under both addresses

    struct Twins: Sendable, CustomTestStringConvertible {
        /// The place under each address, and when the person was there.
        var old: (page: Int, at: Double)?
        var new: (page: Int, at: Double)?
        var oldDownload: DownloadState?
        var newDownload: DownloadState?
        var expected: Content

        var testDescription: String {
            "\(old?.page as Any) \(new?.page as Any) \(oldDownload as Any) \(newDownload as Any)"
        }
    }

    private nonisolated static let done = DownloadState.completed(localPath: "", byteSize: 1)

    @Test("A book that is there under both addresses becomes one, with the later place and a download", arguments: [
        Twins(old: (5, 1), new: (3, 2), expected: Content(page: 3, breakpoints: [3])),
        Twins(old: (5, 2), new: (3, 1), expected: Content(page: 5, breakpoints: [5])),
        Twins(old: (5, 2), expected: Content(page: 5, breakpoints: [5])),
        Twins(new: (3, 1), expected: Content(page: 3, breakpoints: [3])),
        Twins(old: (5, 1), new: (3, 2), oldDownload: done, expected: Content(page: 3, breakpoints: [3], hasFile: true)),
        Twins(old: (5, 2), new: (3, 1), newDownload: done, expected: Content(page: 5, breakpoints: [5], hasFile: true)),
        Twins(old: (5, 2), oldDownload: done, newDownload: done, expected: Content(page: 5, breakpoints: [5], hasFile: true)),
        Twins(oldDownload: done, newDownload: .failed(reason: "No"), expected: Content(hasFile: true)),
        Twins(oldDownload: .paused, newDownload: done, expected: Content(hasFile: true)),
    ])
    func bothAddresses(twins: Twins) async throws {
        // After a complete refresh and after one that is not.
        for (book, links) in [
            (Book(1, "Volume 1", series: "Alpha"), []), (Book(1, "Volume 1", series: "Alpha"), [("Missing", "/missing")]),
            (Book(1, "Single"), []), (Book(1, "Single"), [("Missing", "/missing")]),
        ] {
            let library = try await MovingLibrary()
            let other = Book(2, "Other")
            library.server.serve([book, other])
            try await library.refresh()
            let old = try library.volume(book.name)
            let server = try await library.moveServer()
            server.serve([book, other], links: links)
            let new = try library.addTwin(of: old, on: server)
            for (volume, place, download) in [(old, twins.old, twins.oldDownload), (new, twins.new, twins.newDownload)] {
                if let place {
                    try library.environment.progressStore.saveProgress(ReadingProgress(
                        volumeID: volume.id, editionKey: "default", pageIndex: place.page, totalPages: 10,
                        updatedAt: Date(timeIntervalSince1970: place.at)
                    ))
                    try library.environment.readerLayoutStore.saveBreakpoints(
                        [place.page], volumeID: volume.id, editionKey: "default",
                        updatedAt: Date(timeIntervalSince1970: place.at)
                    )
                }
                if let download {
                    try await library.put(download, on: volume)
                }
            }
            try library.relaunch()

            var seriesIDs: Set<String>?
            for _ in 1...2 {
                try await library.refresh()
                #expect(try library.contents() == [book.name: twins.expected, "Other": Content()])
                #expect(library.environment.series.count == 2)
                #expect(Set(library.environment.series.map(\.id)) == seriesIDs ?? Set(library.environment.series.map(\.id)))
                seriesIDs = Set(library.environment.series.map(\.id))
                #expect(library.environment.series.allSatisfy { $0.volumeCount == 1 })
                #expect(try library.filesInDownloads().count == (twins.expected.hasFile ? 2 : 0))
                let downloads = library.environment.downloadManager.downloads.values.filter { $0.state != .remote }
                #expect(downloads.count == (twins.expected.hasFile ? 1 : 0))
                #expect(try library.volume(book.name).editions.first?.remoteURL?.host == server.host)
            }
        }
    }

    @Test("A book that became one with its twin stays apart from what another server has under the twin's address")
    func otherServerAtTheTwinsAddress() async throws {
        let library = try await MovingLibrary()
        let book = Book(1, "Single")
        library.server.serve([book])
        try await library.refresh()
        let server = try await library.moveServer()
        server.serve([book])
        try library.addTwin(of: try library.volume("Single"), on: server)
        let twinsAddress = library.source.baseURL
        // The one with the download stays, in the series of the other.
        try await library.put(Self.done, on: try #require(try library.allVolumes().first {
            $0.editions.first?.remoteURL?.host == library.server.host
        }))
        try await library.refresh()

        let third = CatalogServer()
        third.serve([book])
        try await library.edit(baseURL: third.url("/opds"))
        try await library.refresh()
        server.serve([Book(1, "Other")])
        try await library.edit(baseURL: twinsAddress)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contents() == ["Single": Content(hasFile: true), "Other": Content()])
            #expect(library.environment.series.map(\.title).sorted() == ["Other", "Single"])
        }
    }

    @Test("Two entries of one server at different addresses stay two books")
    func sameBookListedTwice() async throws {
        let library = try await MovingLibrary()
        let mirror = CatalogServer()
        library.server.serve([Book(1, "Volume 1", series: "Alpha")], links: [("Mirror", mirror.url("/opds").absoluteString)])
        mirror.serve([Book(1, "Volume 1", series: "Alpha")])
        for _ in 1...3 {
            try await library.refresh()
            #expect(try library.allVolumes().count == 2)
        }
    }

    @Test("A list that fails does not hand the places of its books to the same ones on a linked server")
    func mirrorWhileAListFails() async throws {
        let library = try await MovingLibrary()
        let mirror = CatalogServer()
        let book = Book(1, "Volume 1", series: "Alpha")
        func serve(listFails: Bool) {
            library.server.serve([], links: [("Own", "/own"), ("Mirror", mirror.url("/opds").absoluteString)])
            library.server["/own"] = listFails ? .status(500) : .feed(CatalogServer.feed(volumes: [book.entry(below: "")]))
        }
        serve(listFails: false)
        mirror.serve([])
        try await library.refresh()
        try library.read("Alpha/Volume 1", page: 5)
        serve(listFails: true)
        mirror.serve([book])
        try await library.refresh()
        serve(listFails: false)
        try await library.refresh()
        let own = try library.allVolumes().first { $0.editions.first?.remoteURL?.host == library.server.host }
        #expect(own?.progress?.pageIndex == 5)
    }

    // MARK: - A linked server that has the same books

    private nonisolated static let shared = Book(1, "Volume 1", series: "Alpha")

    /// What a linked server can do while it stays where it is.
    enum Outage: CaseIterable {
        case unauthorized, forbidden, serverError, notFound, timeOut, webPage
        /// It has more lists than a refresh reads, and the book is in one of the others.
        case tooManyLists
        case lacksTheBook, listsNothing, linkIsGone, listWithTheLinkFails
    }

    @Test("While a linked server is out, its books and the same ones of the source's own keep what is theirs", arguments:
        Outage.allCases, [false, true])
    func linkedServerIsOut(outage: Outage, hasDownloads: Bool) async throws {
        let library = try await MovingLibrary()
        let linked = CatalogServer()
        let more = Book(9, "Volume 9", series: "Alpha")
        func serve(_ outage: Outage?) {
            let link = [("Friends", linked.url("/opds").absoluteString)]
            library.server.serve([], links: [("Own", "/own"), ("Links", "/links")])
            library.server["/own"] = .feed(CatalogServer.feed(volumes: [Self.shared.entry(below: "")]))
            library.server["/links"] = .feed(CatalogServer.feed(volumes: [], links: outage == .linkIsGone ? [] : link))
            switch outage {
            case .unauthorized: linked["/opds"] = .status(401)
            case .forbidden: linked["/opds"] = .status(403)
            case .serverError: linked["/opds"] = .status(500)
            case .notFound: linked["/opds"] = .failure(.cannotFindHost)
            case .timeOut: linked["/opds"] = .failure(.timedOut)
            case .webPage: linked["/opds"] = .page("<html><body>Sign in</body></html>", type: "text/html")
            case .tooManyLists: linked.serve([], links: (1...250).map { ("List \($0)", "/list/\($0)") })
            case .lacksTheBook: linked.serve([more])
            case .listsNothing: linked.serve([])
            case .listWithTheLinkFails: library.server["/links"] = .status(500)
            case .linkIsGone, nil: linked.serve([Self.shared, more])
            }
        }
        for number in 1...250 {
            linked["/list/\(number)"] = .feed(CatalogServer.feed(volumes: []))
        }
        serve(nil)
        try await library.refresh()
        let servers: KeyValuePairs = ["own": library.server, "linked": linked]
        library.read(try library.entry("own Volume 1", on: servers), page: 3)
        library.read(try library.entry("linked Volume 1", on: servers), page: 7)
        library.read(try library.entry("linked Volume 9", on: servers), page: 9)
        if hasDownloads {
            for name in ["own Volume 1", "linked Volume 1"] {
                try await library.put(Self.done, on: try library.entry(name, on: servers))
            }
        }
        let before = try library.entries(on: servers).mapValues(library.content)
        #expect(before.count == 3)
        serve(outage)
        for _ in 1...3 {
            try await library.refresh()
            #expect(try library.entries(on: servers).mapValues(library.content) == before)
        }
        serve(nil)
        try await library.refresh()
        #expect(try library.entries(on: servers).mapValues(library.content) == before)
        #expect(try library.filesInDownloads().count == (hasDownloads ? 4 : 0))
    }

    @Test("A book that the source's own list lacks for a while does not become that of a linked server", arguments: [
        [], [Book(2, "Volume 2", series: "Alpha")],
    ], [nil, 7])
    func ownListLacksTheBook(rest: [Book], linkedPage: Int?) async throws {
        let library = try await MovingLibrary()
        let linked = CatalogServer()
        linked.serve([Self.shared])
        library.serve([Self.shared] + rest, linkingTo: [linked])
        try await library.refresh()
        let servers: KeyValuePairs = ["own": library.server, "linked": linked]
        library.read(try library.entry("own Volume 1", on: servers), page: 5)
        if let linkedPage {
            library.read(try library.entry("linked Volume 1", on: servers), page: linkedPage)
        }
        let before = try library.entries(on: servers).mapValues(library.content)
        library.serve(rest, linkingTo: [linked])
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.entries(on: servers).mapValues(library.content) == before)
        }
        library.serve([Self.shared] + rest, linkingTo: [linked])
        try await library.refresh()
        #expect(try library.entries(on: servers).mapValues(library.content) == before)
    }

    @Test("After the source moved, a book whose list fails there does not become that of a linked server", arguments: [
        false, true,
    ])
    func ownListFailsAfterTheMove(nothingElseIsThere: Bool) async throws {
        let library = try await MovingLibrary()
        let linked = CatalogServer()
        let other = Book(2, "Volume 2", series: "Beta")
        library.serve(nothingElseIsThere ? [Self.shared] : [other, Self.shared], linkingTo: [linked])
        linked.serve([])
        try await library.refresh()
        let servers: KeyValuePairs = ["old": library.server, "new": library.newServer, "linked": linked]
        library.read(try library.entry("old Volume 1", on: servers), page: 6)
        linked.serve([Self.shared])
        try await library.moveServer()
        func serve(listFails: Bool) {
            library.serve(nothingElseIsThere ? [] : [other], linkingTo: [linked], more: [("More", "/more")])
            library.newServer["/more"] = listFails
                ? .status(500) : .feed(CatalogServer.feed(volumes: [Self.shared.entry(below: "")]))
        }
        serve(listFails: true)
        for _ in 1...2 {
            try await library.refresh()
            let entries = try library.entries(on: servers).mapValues(library.content)
            #expect(entries["old Volume 1"] == Content(page: 6))
            #expect(entries["linked Volume 1"] == Content())
        }
        serve(listFails: false)
        for _ in 1...2 {
            try await library.refresh()
            let entries = try library.entries(on: servers).mapValues(library.content)
            #expect(entries["old Volume 1"] == nil)
            #expect(entries["new Volume 1"] == Content(page: 6))
            #expect(entries["linked Volume 1"] == Content())
        }
    }

    @Test("Of two linked servers with the same books neither gets what the person has at the other", arguments: [
        CatalogServer.Answer.status(401), nil,
    ], [false, true])
    func twoLinkedServers(answer: CatalogServer.Answer?, sourceMoves: Bool) async throws {
        let library = try await MovingLibrary()
        let (first, second) = (CatalogServer(), CatalogServer())
        for server in [first, second] {
            server.serve([Self.shared])
        }
        library.serve([], linkingTo: [first, second])
        try await library.refresh()
        let servers: KeyValuePairs = ["first": first, "second": second]
        library.read(try library.entry("first Volume 1", on: servers), page: 3)
        library.read(try library.entry("second Volume 1", on: servers), page: 7)
        let before = try library.entries(on: servers).mapValues(library.content)
        if sourceMoves {
            try await library.moveServer()
        }
        // One refuses, or the catalog no longer links to it.
        second["/opds"] = answer
        library.serve([], linkingTo: answer == nil ? [first] : [first, second])
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.entries(on: servers).mapValues(library.content) == before)
        }
        second.serve([Self.shared])
        library.serve([], linkingTo: [first, second])
        try await library.refresh()
        #expect(try library.entries(on: servers).mapValues(library.content) == before)
    }

    @Test("A source that moves without its link to a server with the same books keeps the places of its own")
    func sourceMovesWithoutTheLink() async throws {
        let library = try await MovingLibrary()
        let linked = CatalogServer()
        linked.serve([Self.shared])
        library.serve([Self.shared], linkingTo: [linked])
        try await library.refresh()
        let servers: KeyValuePairs = ["old": library.server, "new": library.newServer, "linked": linked]
        library.read(try library.entry("old Volume 1", on: servers), page: 3)
        library.read(try library.entry("linked Volume 1", on: servers), page: 7)
        for name in ["old Volume 1", "linked Volume 1"] {
            try await library.put(Self.done, on: try library.entry(name, on: servers))
        }
        try await library.moveServer()
        library.serve([Self.shared], linkingTo: [])
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.entries(on: servers).mapValues(library.content) == [
                "new Volume 1": Content(page: 3, hasFile: true), "linked Volume 1": Content(page: 7, hasFile: true),
            ])
        }
    }

    @Test("A source that was at the address of a server it links to now leaves that one its books")
    func sourceWasAtTheLinkedServer() async throws {
        let library = try await MovingLibrary()
        library.serve([Self.shared], linkingTo: [])
        try await library.refresh()
        let (linked, servers) = (library.server, ["linked": library.server, "own": library.newServer] as KeyValuePairs)
        library.read(try library.entry("linked Volume 1", on: servers), page: 7)
        try await library.moveServer()
        library.serve([Self.shared], linkingTo: [linked])
        try await library.refresh()
        library.read(try library.entry("own Volume 1", on: servers), page: 3)
        let before = try library.entries(on: servers).mapValues(library.content)
        #expect(before == ["linked Volume 1": Content(page: 7), "own Volume 1": Content(page: 3)])
        let feed = linked["/opds"]
        for answer in [.status(401), .feed(CatalogServer.feed(volumes: [])), feed] {
            linked["/opds"] = answer
            try await library.refresh()
            #expect(try library.entries(on: servers).mapValues(library.content) == before)
        }
    }

    @Test("When a source gets the address of a server it linked to, each book that both had becomes one")
    func sourceMovesToTheLinkedServer() async throws {
        let library = try await MovingLibrary()
        let more = Book(9, "Volume 9", series: "Alpha")
        library.newServer.serve([Self.shared, more])
        library.serve([Self.shared, more], linkingTo: [library.newServer])
        try await library.refresh()
        let servers: KeyValuePairs = ["first": library.server, "second": library.newServer]
        library.read(try library.entry("second Volume 1", on: servers), page: 7)
        try await Task.sleep(for: .milliseconds(5))
        library.read(try library.entry("first Volume 1", on: servers), page: 3)
        library.read(try library.entry("first Volume 9", on: servers), page: 9)
        try await library.moveServer()
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.entries(on: servers).mapValues(library.content) == [
                "second Volume 1": Content(page: 3), "second Volume 9": Content(page: 9),
            ])
        }
    }

    @Test("The books of a linked server go with it when the catalog gives another address for it", arguments: [false, true])
    func linkedServerMoves(refreshesArePartial: Bool) async throws {
        let library = try await MovingLibrary()
        let (linked, new) = (CatalogServer(), CatalogServer())
        for server in [linked, new] {
            server.serve([Self.shared])
        }
        let missing = refreshesArePartial ? [("Missing", "/missing")] : []
        library.serve([Book(2, "Single")], linkingTo: [linked], more: missing)
        try await library.refresh()
        let servers: KeyValuePairs = ["own": library.server, "linked": linked, "new": new]
        library.read(try library.entry("linked Volume 1", on: servers), page: 7)
        library.serve([Book(2, "Single")], linkingTo: [new], more: missing)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.entries(on: servers).mapValues(library.content) == [
                "own Single": Content(), "new Volume 1": Content(page: 7),
            ])
        }
    }

    @Test("Of two that are one book, the one that is open stays until it is closed", arguments: [
        (false, false), (false, true), (true, false), (true, true),
    ])
    func twinIsOpen(oldIsOpen: Bool, otherHasDownload: Bool) async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Single"), Book(2, "Other")])
        try await library.refresh()
        let old = try library.volume("Single")
        let server = try await library.moveServer()
        server.serve([Book(1, "Single"), Book(2, "Other")])
        let new = try library.addTwin(of: old, on: server)
        let (open, other) = oldIsOpen ? (old, new) : (new, old)
        if otherHasDownload {
            try await library.put(Self.done, on: other)
        }
        library.environment.openReader(volume: open)
        try await library.refresh()
        #expect(try library.allVolumes().count == (otherHasDownload ? 3 : 2))
        if !otherHasDownload {
            // The one that stayed was found, so this is the first refresh that misses it.
            let session = library.environment.activeReaderSession
            library.environment.activeReaderSession = nil
            server.serve([Book(2, "Other")])
            try await library.refresh()
            library.environment.activeReaderSession = session
            server.serve([Book(1, "Single"), Book(2, "Other")])
        }
        library.environment.saveProgress(
            ReadingProgress(volumeID: open.id, editionKey: "default", pageIndex: 6, totalPages: 10),
            sourceID: library.source.id, seriesID: open.seriesID
        )
        library.environment.finishReaderSession(seriesID: open.seriesID)
        try await library.refresh()
        #expect(try library.contents() == ["Single": Content(page: 6, hasFile: otherHasDownload), "Other": Content()])
    }

    @Test("The screen shows one book once its two have become one, also when the refresh then fails")
    func failureAfterJoining() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Single")])
        try await library.refresh()
        let server = try await library.moveServer()
        server.serve([Book(1, "Single")])
        let old = try library.volume("Single")
        try library.addTwin(of: old, on: server)
        try await library.put(Self.done, on: old)
        try library.execute("""
            CREATE TRIGGER fail BEFORE UPDATE OF remoteURL ON downloads BEGIN SELECT RAISE(ABORT, 'no'); END
            """)
        await #expect(throws: (any Error).self) {
            try await library.refresh()
        }
        #expect(library.environment.series.count == 1)
        #expect(try library.contents() == ["Single": Content(hasFile: true)])
    }

    @Test("The screens show no book that is gone when only some could become one with their twins")
    func failureWhileJoining() async throws {
        let library = try await MovingLibrary()
        let books = (1...30).map { Book($0, "Book \($0)") }
        library.server.serve(books)
        try await library.refresh()
        let server = try await library.moveServer()
        server.serve(books)
        for volume in try library.allVolumes() {
            try library.addTwin(of: volume, on: server)
        }
        try library.execute("""
            CREATE TRIGGER fail BEFORE DELETE ON volumes WHEN OLD.title = 'Book 30' BEGIN SELECT RAISE(ABORT, 'no'); END
            """)
        await #expect(throws: (any Error).self) {
            try await library.refresh()
        }
        #expect(library.environment.series.count == 40)
        #expect(try library.allVolumes().count == 40)
    }

    @Test("A book that is there under three addresses becomes one too", arguments: [0, 1, 2])
    func threeAddresses(withDownload: Int) async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Single")])
        try await library.refresh()
        let first = try library.volume("Single")
        let second = CatalogServer()
        second.serve([Book(2, "Other")])
        try await library.edit(baseURL: URL(string: "http://\(second.host):25600/opds"))
        try await library.refresh()
        let server = try await library.moveServer()
        server.serve([Book(1, "Single"), Book(2, "Other")])
        let volumes = try [first] + [second, server].map { try library.addTwin(of: first, on: $0) }
        try await library.put(Self.done, on: volumes[withDownload])
        for (index, volume) in volumes.enumerated() {
            try library.environment.progressStore.saveProgress(ReadingProgress(
                volumeID: volume.id, editionKey: "default", pageIndex: index + 1, totalPages: 10,
                updatedAt: Date(timeIntervalSince1970: Double(10 - index))
            ))
        }
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contents() == ["Single": Content(page: 1, hasFile: true), "Other": Content()])
            #expect(library.environment.series.count == 2)
        }
    }

    // MARK: - What a refresh missed

    @Test("A book that moved goes only after two complete refreshes missed it at the new address")
    func missesAfterTheMove() async throws {
        let library = try await MovingLibrary()
        library.server.serve(Self.books)
        try await library.refresh()
        library.server.serve(Array(Self.books.dropLast()))
        try await library.refresh()

        let server = try await library.moveServer()
        server.serve(Self.books)
        try await library.refresh()
        server.serve(Array(Self.books.dropLast()))
        try await library.refresh()
        #expect(try library.contents().count == 6)
        try await library.refresh()
        #expect(try library.contents().count == 5)
    }
}

// MARK: - Helpers

/// How a server's address changes.
enum Move: CaseIterable {
    case host, port, scheme, toALowerPath, toAHigherPath

    var oldPath: String { self == .toAHigherPath ? "/komga" : "" }
    var newPath: String { self == .toALowerPath ? "/komga" : "" }

    func newAddress(host: String, newHost: String) -> String {
        switch self {
        case .host: "http://\(newHost):25600"
        case .port: "http://\(host):8080"
        case .scheme: "https://\(host):25600"
        case .toALowerPath: "https://\(newHost)/komga"
        case .toAHigherPath: "http://\(newHost):25600"
        }
    }
}

/// A book that its feed names only by its address, unless it has an identifier.
struct Book: Sendable {
    let number: Int
    let title: String?
    let series: String?
    let seriesIdentifier: String?
    let position: Int
    let author: String?
    let isEPUB: Bool
    let pageCount: Int
    let identifier: String?
    /// Where the book is below that of the server, if it has no number there.
    let path: String?

    init(
        _ number: Int, _ title: String?, series: String? = nil, seriesIdentifier: String? = nil, position: Int? = nil,
        author: String? = nil, isEPUB: Bool = false, pageCount: Int = 10, identifier: String? = nil, path: String? = nil
    ) {
        self.number = number
        self.title = title
        self.series = series
        self.seriesIdentifier = seriesIdentifier
        self.position = position ?? number
        self.author = author
        self.isEPUB = isEPUB
        self.pageCount = pageCount
        self.identifier = identifier
        self.path = path
    }

    var name: String {
        [series, title].compactMap { $0 }.joined(separator: "/")
    }

    func entry(below path: String) -> String {
        let (book, file) = (self.path ?? "/books/\(number)", self.path ?? "/\(number)")
        let pages = pageCount == 0 ? "" : #"{"href":"\#(path)/pages/\#(number)/1.png","type":"image/png"}"#
        let seriesIdentifier = seriesIdentifier.map { #""identifier":"\#($0)","# } ?? ""
        let metadata = [
            identifier.map { #""identifier":"\#($0)""# },
            title.map { #""title":"\#($0)""# },
            author.map { #""author":"\#($0)""# },
            series.map { #""belongsTo":{"series":{\#(seriesIdentifier)"name":"\#($0)","position":\#(position)}}"# },
            pageCount == 0 ? nil : #""numberOfPages":\#(pageCount)"#,
        ].compactMap { $0 }.joined(separator: ",")
        let format = isEPUB ? ("epub", "application/epub+zip") : ("cbz", "application/vnd.comicbook+zip")
        return """
        {"metadata":{\(metadata)},
         "links":[{"rel":"self","href":"\(path)\(book)/manifest","type":"application/opds-publication+json"},
          {"rel":"http://opds-spec.org/acquisition","href":"\(path)/files\(file).\(format.0)","type":"\(format.1)"}],
         "images":[{"href":"\(path)/covers/\(number).png","type":"image/png"}],
         "readingOrder":[\(pages)]}
        """
    }
}

extension CatalogServer {
    func serve(_ books: [Book], below path: String = "", links: [(String, String)] = []) {
        self["\(path)/opds"] = .feed(Self.feed(volumes: books.map { $0.entry(below: path) }, links: links))
    }
}

/// What a person has in a book.
struct Content: Equatable, Sendable {
    var page: Int?
    var isCompleted = false
    var chapter: Int?
    var breakpoints: Set<Int>?
    var hasFile = false
}

/// An app with its library on disk and one OPDS source, whose server can move.
@MainActor
final class MovingLibrary {
    let move: Move
    let server = CatalogServer()
    let newServer = CatalogServer()
    private(set) var environment: AppEnvironment
    private(set) var source: Source
    private(set) var transport = StubTransport()
    private let directory: URL
    let defaults: UserDefaults
    private let suiteName = "taiyaku.test.\(UUID().uuidString)"
    private let credentials = InMemoryCredentialProvider()
    private let readingLock: ReadingLock
    private var requestCountAtTheMove = 0

    private var databaseURL: URL { directory.appendingPathComponent("taiyaku.sqlite") }
    private var downloads: URL { directory.appendingPathComponent("Downloads", isDirectory: true) }

    init(_ move: Move = .host, readingLock: ReadingLock = .open) async throws {
        self.move = move
        self.readingLock = readingLock
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        defaults = InMemoryUserDefaults(suiteName: suiteName)
        environment = try Self.launch(
            in: directory, defaults: defaults, credentials: credentials, transport: transport, readingLock: readingLock
        )
        source = try await environment.saveSource(
            kind: .opds, name: "Komga", baseURL: URL(string: "http://\(server.host):25600\(move.oldPath)/opds"),
            sourceCredentials: .basic(username: "reader", password: "hunter2")
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func launch(
        in directory: URL, defaults: UserDefaults, credentials: InMemoryCredentialProvider, transport: StubTransport,
        readingLock: ReadingLock
    ) throws -> AppEnvironment {
        let database = try DatabaseManager.onDisk(url: directory.appendingPathComponent("taiyaku.sqlite"))
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: database),
            transport: transport,
            downloadsDirectory: directory.appendingPathComponent("Downloads", isDirectory: true),
            authHeaderProvider: { sourceID in
                let source = try? CatalogStore(database: database).fetchSources().first { $0.id == sourceID }
                let stored = source?.authRef.flatMap { try? credentials.credentials(for: $0) }
                return SourceAuthorization(headerValue: stored?.authorizationHeaderValue, sourceURL: source?.baseURL)
            }
        )
        return AppEnvironment(
            database: database, downloadManager: manager, credentials: credentials,
            localStorageDirectory: directory.appendingPathComponent("LocalLibrary", isDirectory: true),
            epubCacheDirectory: directory.appendingPathComponent("EPUBCache", isDirectory: true),
            userDefaults: defaults, urlSession: CatalogServer.session(), readingLock: readingLock
        )
    }

    /// The system still has the downloads whose IDs are given.
    func relaunch(withRunningDownloads ids: [String] = []) throws {
        // An app that ends does not go on writing in the background.
        try environment.database.dbQueue.close()
        transport = StubTransport(running: ids)
        environment = try Self.launch(
            in: directory, defaults: defaults, credentials: credentials, transport: transport, readingLock: readingLock
        )
    }

    func refresh() async throws {
        try await environment.refreshSource(source)
    }

    // MARK: The source

    /// The address of the source changes as `move` says. Returns the server that is there.
    @discardableResult
    func moveServer() async throws -> CatalogServer {
        let address = move.newAddress(host: server.host, newHost: newServer.host)
        requestCountAtTheMove = server.requests.count
        try await edit(baseURL: URL(string: "\(address)/opds"))
        return [.port, .scheme].contains(move) ? server : newServer
    }

    func edit(baseURL: URL?, browsesLive: Bool? = nil) async throws {
        source = try await environment.saveSource(
            existingID: source.id, kind: .opds, name: source.name, baseURL: baseURL,
            sourceCredentials: nil, replaceCredentials: false, browsesLive: browsesLive
        )
    }

    var requestsToTheOldAddressSinceTheMove: [URLRequest] {
        server.requests.dropFirst(requestCountAtTheMove).filter { request in
            request.url!.absoluteString.hasPrefix("http://\(server.host):25600/")
        }
    }

    func publication(of book: Book, from server: CatalogServer) async throws -> OPDSPublication {
        let feed = try await environment.makeOPDSAdapter().detectAndFetchFeed(
            url: try #require(source.baseURL), authHeader: environment.authHeader(for: source)
        ).feed
        return try #require(feed.publications.first { $0.title == book.title })
    }

    /// Opens a book as the catalog browser does.
    func open(_ book: Book, from server: CatalogServer) async throws {
        try await environment.openOPDSPublication(try await publication(of: book, from: server), source: source)
    }

    // MARK: The library

    func allVolumes() throws -> [Volume] {
        try environment.series.flatMap {
            try environment.catalogStore.fetchVolumes(seriesID: $0.id, includeEPUB: true)
        }
    }

    /// The volumes by the name of their series and their own. Fails when two have the same.
    func volumes() throws -> [String: Volume] {
        let named = try environment.series.flatMap { series in
            try environment.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true).map { volume in
                (series.itemKind == .book ? volume.title : "\(series.title)/\(volume.title)", volume)
            }
        }
        #expect(Set(named.map(\.0)).count == named.count, "\(named.map(\.0).sorted())")
        return Dictionary(named, uniquingKeysWith: { first, _ in first })
    }

    func volume(_ name: String) throws -> Volume {
        try #require(try volumes()[name])
    }

    func contents() throws -> [String: Content] {
        try volumes().mapValues(content)
    }

    /// The volumes by the path under which the catalog lists them, after "elsewhere:" when that is not on the source's
    /// own server.
    func volumesByPath() throws -> [String: Volume] {
        let volumes = try allVolumes().map { volume in
            let listing = try #require(volume.editions.first).id.dropFirst("\(source.id):vol:".count).dropLast(":default".count)
            let url = try #require(URL(string: String(listing)))
            let isThere = try WebOrigin(url) == WebOrigin(#require(source.baseURL))
            return ((isThere ? "" : "elsewhere:") + url.deletingLastPathComponent().path, volume)
        }
        return Dictionary(uniqueKeysWithValues: volumes)
    }

    func allContents() throws -> [Content] {
        try allVolumes().map(content)
    }

    func contentsByPath() throws -> [String: Content] {
        try volumesByPath().mapValues(content)
    }

    /// The server the source has now lists these books, and links to the others.
    func serve(_ books: [Book], linkingTo linked: [CatalogServer], more: [(String, String)] = []) {
        let server = [server, newServer].first { $0.host == source.baseURL?.host }
        server?.serve([], links: [("Own", "/own")] + more + linked.map { ($0.host, "http://\($0.host):25600/opds") })
        server?["/own"] = .feed(CatalogServer.feed(volumes: books.map { $0.entry(below: "") }))
    }

    /// The volumes by the name of the server that lists them and their own. Fails when two have the same.
    func entries(on servers: KeyValuePairs<String, CatalogServer>) throws -> [String: Volume] {
        let named = try allVolumes().map { volume in
            let listing = try #require(volume.editions.first).id
            return (try #require(servers.first { listing.contains($0.value.host) }).key + " " + volume.title, volume)
        }
        #expect(Set(named.map(\.0)).count == named.count, "\(named.map(\.0).sorted())")
        return Dictionary(named, uniquingKeysWith: { first, _ in first })
    }

    func entry(_ name: String, on servers: KeyValuePairs<String, CatalogServer>) throws -> Volume {
        try #require(try entries(on: servers)[name])
    }

    func content(of volume: Volume) -> Content {
        let state = environment.effectiveEditions(for: volume).first?.downloadState
        return Content(
            page: volume.progress?.pageIndex,
            isCompleted: volume.progress?.isCompleted ?? false,
            chapter: volume.progress?.bookLocator?.chapterIndex,
            breakpoints: environment.regroupBreakpoints(forVolumeID: volume.id, editionKey: "default"),
            hasFile: state?.localPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        )
    }

    func read(_ name: String, page: Int, isCompleted: Bool = false) throws {
        read(try volume(name), page: page, isCompleted: isCompleted)
    }

    func read(_ volume: Volume, page: Int, isCompleted: Bool = false) {
        environment.saveProgress(
            ReadingProgress(
                volumeID: volume.id, editionKey: "default", pageIndex: page, totalPages: 10, isCompleted: isCompleted
            ),
            sourceID: source.id, seriesID: volume.seriesID, refreshUI: true
        )
    }

    /// Stores the volume once more, the way a refresh does that takes its new address for another book.
    @discardableResult
    func addTwin(of volume: Volume, on twinServer: CatalogServer) throws -> Volume {
        func moved(_ text: String) -> String {
            text.replacingOccurrences(of: server.host, with: twinServer.host)
        }
        let edition = try #require(volume.editions.first)
        let series = try #require(environment.series.first { $0.id == volume.seriesID })
        let twin = Volume(
            id: moved(volume.id), sourceID: volume.sourceID, seriesID: moved(volume.seriesID), title: volume.title,
            volumeNumber: volume.volumeNumber, mediaKind: volume.mediaKind,
            editions: [Edition(
                id: moved(edition.id), key: edition.key, label: edition.label, pageCount: edition.pageCount,
                isDefault: true, mediaKind: edition.mediaKind, volumeID: moved(volume.id),
                remoteURL: edition.remoteURL.flatMap { URL(string: moved($0.absoluteString)) }
            )]
        )
        try environment.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(
                id: moved(series.id), sourceID: source.id, title: series.title, volumeCount: 1,
                itemKind: series.itemKind, standaloneVolumeID: series.standaloneVolumeID.map(moved)
            )],
            volumes: [twin], pruneMissing: false
        )
        environment.reloadFromStore()
        return twin
    }

    // MARK: Downloads

    func startDownload(_ name: String) throws -> String {
        let volume = try volume(name)
        try environment.enqueueDownload(volume: volume, editions: volume.editions)
        return DownloadManager.downloadID(sourceID: source.id, volumeID: volume.id, editionKey: "default")
    }

    func download(_ name: String) async throws {
        let id = try startDownload(name)
        transport.finish(id, with: try makeCBZ())
        await environment.downloadManager.waitForPendingCommits()
        environment.reloadFromStore()
    }

    func put(_ state: DownloadState, on volume: Volume) async throws {
        try environment.enqueueDownload(volume: volume, editions: volume.editions)
        let id = DownloadManager.downloadID(sourceID: source.id, volumeID: volume.id, editionKey: "default")
        switch state {
        case .completed:
            transport.finish(id, with: try makeCBZ())
            await environment.downloadManager.waitForPendingCommits()
        case .paused:
            try environment.downloadManager.pause(id: id)
        default:
            transport.fail(id)
        }
        environment.reloadFromStore()
    }

    func filesInDownloads() throws -> [String] {
        let files = FileManager.default.enumerator(at: downloads, includingPropertiesForKeys: [.isRegularFileKey])
        return try (files?.allObjects as? [URL] ?? [])
            .filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
            .map(\.path)
    }

    func makeCBZ() throws -> URL {
        let url = directory.appendingPathComponent("\(UUID().uuidString).cbz")
        let archive = try Archive(url: url, accessMode: .create)
        let png = Self.png
        try archive.addEntry(with: "001.png", type: .file, uncompressedSize: Int64(png.count)) { position, size in
            png.subdata(in: Int(position)..<Int(position) + size)
        }
        return url
    }

    static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
    )!

    // MARK: The database

    private func openDatabase() -> OpaquePointer? {
        var handle: OpaquePointer?
        #expect(sqlite3_open(databaseURL.path, &handle) == SQLITE_OK)
        // The app writes in the background too.
        sqlite3_busy_timeout(handle, 5_000)
        return handle
    }

    func execute(_ sql: String) throws {
        let handle = openDatabase()
        defer { sqlite3_close(handle) }
        #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(handle)))")
    }

    /// All rows of the tables that hold the ID of a volume.
    func rows() throws -> [String] {
        let handle = openDatabase()
        defer { sqlite3_close(handle) }
        var rows: [String] = []
        for table in ["series", "volumes", "editions", "reading_progress", "regroup_breakpoints", "downloads"] {
            var statement: OpaquePointer?
            #expect(sqlite3_prepare_v2(handle, "SELECT * FROM \(table) ORDER BY 1, 2, 3", -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            while sqlite3_step(statement) == SQLITE_ROW {
                let values = (0..<sqlite3_column_count(statement)).map { column in
                    sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "NULL"
                }
                rows.append(([table] + values).joined(separator: "|"))
            }
        }
        return rows
    }
}

/// Downloads that end when the test says so.
final class StubTransport: DownloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (DownloadTransportEvent) -> Void)?
    private var requests: [DownloadRequest] = []
    private var heldResumeData: [@Sendable (Data?) -> Void] = []
    private let running: [String]

    /// Gives the resume data of a paused download out only once this is false again.
    var holdsResumeData = false {
        didSet {
            guard !holdsResumeData else { return }
            heldResumeData.forEach(sendResumeData)
            heldResumeData = []
        }
    }

    var isHoldingResumeData: Bool { !heldResumeData.isEmpty }

    init(running: [String] = []) {
        self.running = running
    }

    var started: [DownloadRequest] {
        lock.withLock { requests }
    }

    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {
        completion(running)
    }

    func startDownload(_ request: DownloadRequest) {
        lock.withLock { requests.append(request) }
    }

    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {
        if holdsResumeData {
            heldResumeData.append(completion)
        } else {
            sendResumeData(to: completion)
        }
    }

    private func sendResumeData(to completion: @Sendable (Data?) -> Void) {
        completion(Data("the address before, with its password".utf8))
    }

    func cancelDownload(id: String) {}

    func finish(_ id: String, with file: URL) {
        send { .finished(id: id, attempt: $0, temporaryFileURL: file, statusCode: 200) }(id)
    }

    func fail(_ id: String) {
        send { .failed(id: id, attempt: $0, reason: "No route to host", resumeData: nil) }(id)
    }

    private func send(_ event: @escaping (UInt64) -> DownloadTransportEvent) -> (String) -> Void {
        { [self] id in
            let (handler, attempt) = lock.withLock { (handler, requests.last { $0.id == id }?.attempt ?? 0) }
            handler?(event(attempt))
        }
    }
}
