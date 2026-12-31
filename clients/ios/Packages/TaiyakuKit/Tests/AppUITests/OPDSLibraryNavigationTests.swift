import Foundation
import Testing
@testable import AppUI
import CoreModels
import Storage

@MainActor
struct OPDSLibraryNavigationTests {
    @Test func sidebarGroupsMultiLibraryOPDSAndFlattensSingleOrZeroLibrarySources() {
        let multi = Source(id: "komga", kind: .opds, name: "Example Komga")
        let single = Source(id: "stump", kind: .opds, name: "Stump")
        let flat = Source(id: "calibre", kind: .opds, name: "Calibre")
        let local = Source(id: "local", kind: .local, name: "On Device")
        let taiyaku = Source(id: "taiyaku", kind: .taiyaku, name: "Home Server")

        let komgaComics = CoreModels.OPDSLibrary(sourceID: multi.id, remoteKey: "comics", name: "Comics", sortOrder: 0)
        let komgaManga = CoreModels.OPDSLibrary(sourceID: multi.id, remoteKey: "manga", name: "Manga", sortOrder: 1)
        let stumpOnly = CoreModels.OPDSLibrary(sourceID: single.id, remoteKey: "only", name: "Main", sortOrder: 0)
        let taiyakuManga = TaiyakuLibrary(id: "taiyaku:library:1", sourceID: taiyaku.id, remoteID: 1, name: "Manga")

        let layout = SidebarLayoutModel.build(
            sources: [taiyaku, multi, single, flat, local],
            taiyakuLibrariesBySourceID: [taiyaku.id: [taiyakuManga]],
            taiyakuGroupsBySourceID: [:],
            opdsLibrariesBySourceID: [
                multi.id: [komgaComics, komgaManga],
                single.id: [stumpOnly],
            ]
        )

        #expect(layout.mergesSingleTaiyakuSectionIntoRoot == false)
        #expect(layout.taiyakuSections.map(\.source.id) == [taiyaku.id])
        #expect(layout.opdsSections.count == 1)
        #expect(layout.opdsSections[0].source.id == multi.id)
        #expect(layout.opdsSections[0].isCollapsible == true)
        #expect(layout.opdsSections[0].libraries == [komgaComics, komgaManga])
        #expect(layout.opdsSections[0].defaultIsExpanded == true)
        #expect(layout.otherSources.map(\.id) == [single.id, flat.id, local.id])
    }

    @Test("A live source has a row and a chip without libraries")
    func liveSourceHasNoLibraries() {
        let live = Source(id: "live", kind: .opds, name: "Some Server", browsesLive: true)
        let other = Source(id: "calibre", kind: .opds, name: "Calibre")
        let libraries = Self.opdsLibraries(of: live, ["Comics", "Manga"])

        let layout = SidebarLayoutModel.build(
            sources: [live, other],
            taiyakuLibrariesBySourceID: [:],
            taiyakuGroupsBySourceID: [:],
            opdsLibrariesBySourceID: [live.id: libraries]
        )
        #expect(layout.opdsSections.isEmpty)
        #expect(layout.otherSources == [live, other])

        for sources in [[live, other], [live]] {
            let chips = Self.chips(sources, [], opdsLibraries: libraries, active: .source(sourceID: live.id))
            #expect(chips.map(\.scope) == [.all] + sources.map { .source(sourceID: $0.id) })
            #expect(chips.first { $0.name == live.name }?.menuOptions.isEmpty == true)
        }
    }

    @Test func sidebarExpansionDefaultsCollapseOnlyForLargeMultiSourceSetupsAndPersists() async throws {
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)

        let database = try DatabaseManager.inMemory()
        let environment = AppEnvironment(database: database, userDefaults: defaults)
        let komga = Source(id: "komga", kind: .opds, name: "Example Komga")
        let sixLibraries = (0..<6).map { index in
            CoreModels.OPDSLibrary(
                sourceID: komga.id,
                remoteKey: "lib-\(index)",
                name: "Library \(index)",
                sortOrder: index
            )
        }
        let fiveLibraries = Array(sixLibraries.prefix(5))

        // Six libraries with one source default to expanded.
        try environment.catalogStore.upsertSources([komga])
        try await environment.catalogStore.addCrawled(
            series: [],
            volumes: [],
            sourceID: komga.id,
            isComplete: true,
            libraries: sixLibraries
        )
        environment.reloadFromStore()
        #expect(environment.isSidebarSectionExpanded(for: komga.id) == true)

        // Five libraries with two sources still default to expanded.
        let second = Source(id: "local", kind: .local, name: "On Device")
        try environment.catalogStore.upsertSources([komga, second])
        #expect(SidebarLayoutModel.defaultOPDSExpansionState(libraryCount: fiveLibraries.count, sourceCount: 2) == true)

        // Six libraries with two sources default to collapsed in both the layout model and environment.
        let multiSourceLayout = SidebarLayoutModel.build(
            sources: [komga, second],
            taiyakuLibrariesBySourceID: [:],
            taiyakuGroupsBySourceID: [:],
            opdsLibrariesBySourceID: [komga.id: sixLibraries]
        )
        #expect(multiSourceLayout.opdsSections.first?.defaultIsExpanded == false)
        environment.reloadFromStore()
        #expect(environment.isSidebarSectionExpanded(for: komga.id) == false)

        // Explicit toggle persists across AppEnvironment instances sharing UserDefaults.
        environment.setSidebarSectionExpanded(true, for: komga.id)
        let key = "taiyaku.opdsSidebarExpanded.\(komga.id)"
        #expect(defaults.object(forKey: key) as? Bool == true)
        #expect(environment.isSidebarSectionExpanded(for: komga.id) == true)

        let reloaded = AppEnvironment(database: database, userDefaults: defaults)
        #expect(reloaded.isSidebarSectionExpanded(for: komga.id) == true)

        reloaded.setSidebarSectionExpanded(false, for: komga.id)
        #expect(defaults.object(forKey: key) as? Bool == false)
        #expect(reloaded.isSidebarSectionExpanded(for: komga.id) == false)
    }

    @Test func aTaiyakuServersSectionStartsOpenAndIsRememberedUntilItIsDeleted() throws {
        let defaults = InMemoryUserDefaults(suiteName: "taiyaku.test")
        // Collapsed by a build that kept this for OPDS sources alone.
        defaults.set(false, forKey: "taiyaku.opdsSidebarExpanded.feed")
        let database = try DatabaseManager.inMemory()
        let environment = AppEnvironment(database: database, userDefaults: defaults)
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let feed = Source(id: "feed", kind: .opds, name: "Comics Feed")
        try environment.catalogStore.upsertSources([home, feed])
        // As many as leave the section of an OPDS source collapsed at first.
        try Self.store(Self.arranged(home.id, [11, 12, 13, 14, 15, 16].map { .library($0) }), of: home, in: environment)
        environment.reloadFromStore()
        #expect(environment.taiyakuLibraries(for: home.id).count == 6)

        #expect(environment.isSidebarSectionExpanded(for: home.id))
        #expect(!environment.isSidebarSectionExpanded(for: feed.id))

        environment.setSidebarSectionExpanded(false, for: home.id)
        let relaunched = AppEnvironment(database: database, userDefaults: defaults)
        relaunched.reloadFromStore()
        #expect(!relaunched.isSidebarSectionExpanded(for: home.id))

        try relaunched.deleteSource(home)
        #expect(defaults.object(forKey: AppEnvironment.sidebarExpandedDefaultsKey(for: home.id)) == nil)
        try relaunched.catalogStore.upsertSources([home, feed])
        relaunched.reloadFromStore()
        #expect(relaunched.isSidebarSectionExpanded(for: home.id))
        #expect(!relaunched.isSidebarSectionExpanded(for: feed.id))
    }

    @Test func theOnlyServersPageIsAllLibraries() throws {
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(), userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test")
        )
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let feed = Source(id: "feed", kind: .opds, name: "Comics Feed")
        let page = LibraryScope.source(sourceID: home.id)
        try environment.catalogStore.upsertSources([home])
        environment.reloadFromStore()
        environment.selectedLibraryScope = page
        environment.librarySearchText = "shared"
        environment.reloadFromStore()
        // Before its first refresh it is one of the other sources, with a row and a chip.
        #expect(environment.selectedLibraryScope == page)

        try Self.store(Self.arranged(home.id, [.library(11), .library(12)]), of: home, in: environment)
        environment.reloadFromStore()
        #expect(environment.selectedDestination == .library(.all))
        #expect(environment.librarySearchText == "shared")

        try environment.catalogStore.upsertSources([home, feed])
        environment.reloadFromStore()
        environment.selectedLibraryScope = page
        environment.reloadFromStore()
        #expect(environment.selectedDestination == .library(page))

        try environment.deleteSource(feed)
        #expect(environment.selectedDestination == .library(.all))
        #expect(environment.librarySearchText == "shared")
    }

    @Test func completeCrawlRemovingLibraryFallsBackToSourcePartialCrawlKeepsSelectionAndDeleteFallsBackToAll() async throws {
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)

        let server = CatalogServer()
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: defaults,
            urlSession: CatalogServer.session()
        )
        let source = try await environment.saveSource(
            kind: .opds,
            name: "Example Komga",
            baseURL: server.url("/opds/v2/catalog"),
            sourceCredentials: .basic(username: "reader", password: "secret")
        )

        server["/opds/v2/catalog"] = .feed(Self.librariesHub(entries: [
            ("Comics", "/opds/v2/libraries/comics"),
            ("Manga", "/opds/v2/libraries/manga"),
        ]))
        server["/opds/v2/libraries/comics"] = .feed(Self.seriesFeed(title: "Comics", items: [
            ("Saga", "/opds/v2/series/saga"),
        ]))
        server["/opds/v2/libraries/manga"] = .feed(Self.seriesFeed(title: "Manga", items: [
            ("One Piece", "/opds/v2/series/one-piece"),
        ]))
        server["/opds/v2/series/saga"] = .feed(Self.booksFeed(seriesTitle: "Saga", seriesID: "series-saga", bookID: "saga-1", bookTitle: "Saga 1"))
        server["/opds/v2/series/one-piece"] = .feed(Self.booksFeed(seriesTitle: "One Piece", seriesID: "series-op", bookID: "op-1", bookTitle: "One Piece 1"))

        try await environment.refreshSource(source)

        let initialLibraries = environment.opdsLibraries(for: source.id)
        #expect(initialLibraries.map(\.name) == ["Comics", "Manga"])
        let comics = try #require(initialLibraries.first { $0.name == "Comics" })
        let manga = try #require(initialLibraries.first { $0.name == "Manga" })
        #expect(environment.opdsLibrary(id: manga.id) == manga)

        environment.selectedDestination = .library(.opdsLibrary(sourceID: source.id, libraryID: manga.id))
        #expect(environment.selectedLibraryScope == .opdsLibrary(sourceID: source.id, libraryID: manga.id))

        // Partial crawl failure keeps existing libraries and active .opdsLibrary selection intact.
        server["/opds/v2/libraries/manga"] = .status(500)
        try await environment.refreshSource(source)
        #expect(environment.opdsLibraries(for: source.id).map(\.id) == [comics.id, manga.id])
        #expect(environment.selectedDestination == .library(.opdsLibrary(sourceID: source.id, libraryID: manga.id)))

        // Two consecutive complete crawls without Manga confirm its volumes are gone, remove Manga,
        // and fall back to .library(.source(sourceID:)).
        server["/opds/v2/catalog"] = .feed(Self.librariesHub(entries: [
            ("Comics", "/opds/v2/libraries/comics"),
        ]))
        try await environment.refreshSource(source)
        #expect(environment.opdsLibraries(for: source.id).map(\.id) == [comics.id, manga.id])
        #expect(environment.selectedDestination == .library(.opdsLibrary(sourceID: source.id, libraryID: manga.id)))

        try await environment.refreshSource(source)
        #expect(environment.opdsLibraries(for: source.id).map(\.id) == [comics.id])
        #expect(environment.selectedDestination == .library(.source(sourceID: source.id)))

        // Deleting the source falls back from an active .opdsLibrary scope to .library(.all)
        // and clears the persisted sidebar collapse state and in-memory override.
        let expandedKey = AppEnvironment.sidebarExpandedDefaultsKey(for: source.id)
        environment.setSidebarSectionExpanded(false, for: source.id)
        #expect(defaults.object(forKey: expandedKey) as? Bool == false)
        environment.selectedDestination = .library(.opdsLibrary(sourceID: source.id, libraryID: comics.id))
        try environment.deleteSource(source)
        #expect(environment.selectedDestination == .library(.all))
        #expect(defaults.object(forKey: expandedKey) == nil)
        #expect(environment.isSidebarSectionExpanded(for: source.id) == true)
    }

    /// The sidebar has no row for a source's only library, just one for the source.
    @Test func aSourcesRowStandsForItsOnlyLibraryAndTheOpenPageStays() async throws {
        let server = CatalogServer()
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)"),
            urlSession: CatalogServer.session()
        )
        let source = try await environment.saveSource(
            kind: .opds,
            name: "Example Komga",
            baseURL: server.url("/opds/v2/catalog"),
            sourceCredentials: .basic(username: "reader", password: "secret")
        )
        let entries = [
            (title: "Comics", href: "/opds/v2/libraries/comics"),
            (title: "Manga", href: "/opds/v2/libraries/manga"),
        ]
        server["/opds/v2/catalog"] = .feed(Self.librariesHub(entries: entries))
        server["/opds/v2/libraries/comics"] = .feed(Self.seriesFeed(title: "Comics", items: [
            ("Saga", "/opds/v2/series/saga"),
        ]))
        server["/opds/v2/libraries/manga"] = .feed(Self.seriesFeed(title: "Manga", items: [
            ("One Piece", "/opds/v2/series/one-piece"),
        ]))
        server["/opds/v2/series/saga"] = .feed(Self.booksFeed(seriesTitle: "Saga", seriesID: "series-saga", bookID: "saga-1", bookTitle: "Saga 1"))
        server["/opds/v2/series/one-piece"] = .feed(Self.booksFeed(seriesTitle: "One Piece", seriesID: "series-op", bookID: "op-1", bookTitle: "One Piece 1"))
        try await environment.refreshSource(source)

        let comics = try #require(environment.opdsLibraries(for: source.id).first { $0.name == "Comics" })
        let library = SidebarDestination.library(.opdsLibrary(sourceID: source.id, libraryID: comics.id))
        environment.selectedDestination = library
        environment.searchAllLibraries = true

        // Manga goes with the second complete crawl without it.
        server["/opds/v2/catalog"] = .feed(Self.librariesHub(entries: Array(entries.prefix(1))))
        try await environment.refreshSource(source)
        #expect(environment.opdsLibraries(for: source.id).count == 2)
        #expect(environment.selectedSidebarRow == library)

        try await environment.refreshSource(source)
        #expect(environment.opdsLibraries(for: source.id).map(\.id) == [comics.id])
        #expect(environment.selectedSidebarRow == .library(.source(sourceID: source.id)))
        #expect(environment.selectedDestination == library)
        #expect(environment.searchAllLibraries)
    }

    @Test func chipsFollowTheArrangement() {
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let local = Source(id: "local", kind: .local, name: "On Device")
        // Raw before Volumes, so that neither the names nor the ids give the order.
        let server = Self.arranged(home.id, [
            .library(16),
            .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [12, 11])),
            .group(LibraryArrangementGroup(id: 9, name: "Later", libraries: [])),
            .library(15),
            .group(LibraryArrangementGroup(id: 8, name: "Ebooks", libraries: [14, 13])),
        ])
        let names = ["Poetry", "Raw", "Volumes", "comics", "Light Novels", "Literature"]
        let pages = [16, 12, 11, 15, 14, 13].map {
            LibraryScope.taiyakuLibrary(sourceID: home.id, libraryID: "home:library:\($0)")
        }

        let alone = Self.chips([home], [server])
        #expect(alone.map(\.title) == ["All"] + names)
        #expect(alone.dropFirst().map(\.scope) == pages)
        // Nothing on a chip says that its library is in a group.
        #expect(Set(alone.dropFirst().map(\.systemImage)).count == 1)

        let menu = Self.chips([home, local], [server])[1].menuOptions
        #expect(menu.map(\.title) == ["All in Home"] + names)
        #expect(menu.map(\.scope) == [.source(sourceID: home.id)] + pages)
    }

    @Test func theRowIsTheSameOnEveryPageButForTheLitTitle() {
        let row = SeveralSources()
        let names = row.sources.map(\.name)
        for (page, lit, title) in [
            (.all, 0, "All"),
            (.source(sourceID: "home"), 1, "Home"),
            // The sidebar opens a group, and the row has no sign of it.
            (.taiyakuGroup(sourceID: "home", groupID: "home:group:7"), 1, "Home"),
            (.taiyakuLibrary(sourceID: "home", libraryID: "home:library:12"), 1, "Home · Raw"),
            (.taiyakuLibrary(sourceID: "home", libraryID: "home:library:15"), 1, "Home · comics"),
            (.source(sourceID: "feed"), 2, "Comics Feed"),
            (row.feedLibrary(1), 2, "Comics Feed · Zines"),
            (.source(sourceID: "small"), 3, "Small"),
            (.taiyakuLibrary(sourceID: "small", libraryID: "small:library:16"), 3, "Small"),
            (.source(sourceID: "shelf"), 4, "Shelf"),
            (row.shelfLibrary, 4, "Shelf"),
            (.source(sourceID: "new"), 5, "New"),
            (.source(sourceID: "local"), 6, "On Device"),
        ] as [(LibraryScope, Int, String)] {
            let chips = row.chips(on: page)
            var titles = ["All"] + names
            titles[lit] = title
            #expect(chips.map(\.title) == titles, "\(page)")
            #expect(chips.indices.filter { chips[$0].isLit } == [lit], "\(page)")
            // Each stays one view as its title changes.
            #expect(chips.map(\.id) == row.chips(on: .all).map(\.id), "\(page)")
        }
        #expect(row.chips(on: .all).map(\.systemImage) == ["square.grid.2x2"] + row.sources.map {
            CompactScopeModel.icon(for: $0.kind)
        })
    }

    @Test func everyPageLightsOneChip() {
        let row = SeveralSources()
        for page in row.pages + row.groups {
            let chips = row.chips(on: page)
            #expect(chips.filter(\.isLit).count == 1, "\(page): \(chips.filter(\.isLit).map(\.title))")
            #expect(chips.allSatisfy { $0.titleWidthLimit == 220 }, "\(page)")
        }

        for source in row.sources {
            func lit(on page: LibraryScope) -> [String] {
                row.chips(on: page, of: source).filter(\.isLit).map(\.title)
            }
            for page in row.pages where page == .all || page.sourceID == source.id {
                #expect(lit(on: page).count == 1, "\(page) alone: \(lit(on: page))")
            }
            // All would be wrong in a search of the group.
            for page in row.groups where page.sourceID == source.id {
                #expect(lit(on: page).isEmpty, "\(page) alone: \(lit(on: page))")
            }
        }
    }

    @Test func everyLibraryIsReachableFromEveryPage() {
        let row = SeveralSources()
        for page in row.pages + row.groups {
            let chips = row.chips(on: page)
            let everySource = row.sources.map { LibraryScope.source(sourceID: $0.id) }
            #expect(chips[0].menuOptions.map(\.scope) == [.all] + everySource, "\(page)")
            // A plain chip opens its source, which has the books of its only library.
            let reached = chips.flatMap { $0.menuOptions.isEmpty ? [$0.scope] : $0.menuOptions.map(\.scope) }
            let only: Set<LibraryScope> = [
                .taiyakuLibrary(sourceID: "small", libraryID: "small:library:16"), row.shelfLibrary,
            ]
            #expect(Set(reached) == Set(row.pages).subtracting(only), "\(page)")
        }
    }

    @Test func aSourceOfSeveralLibrariesIsAMenuOfThem() {
        let row = SeveralSources()
        for page in row.pages + row.groups {
            let chips = row.chips(on: page)
            #expect(chips.map { $0.menuOptions.map(\.title) } == [
                ["All Libraries", "Home", "Comics Feed", "Small", "Shelf", "New", "On Device"],
                ["All in Home", "Volumes", "Raw", "comics"],
                ["All in Comics Feed", "Comics", "Zines"],
                [], [], [], [],
            ], "\(page)")
            #expect(chips.map(\.scope) == [.all] + row.sources.map { .source(sourceID: $0.id) }, "\(page)")
        }
    }

    @Test func aMenusCheckmarkIsAtTheOpenPage() {
        let row = SeveralSources()
        for (page, first, own) in [
            (.all, "All Libraries", []),
            (.source(sourceID: "home"), "Home", ["All in Home"]),
            (.taiyakuLibrary(sourceID: "home", libraryID: "home:library:12"), "Home", ["Raw"]),
            // No option stands for a group.
            (.taiyakuGroup(sourceID: "home", groupID: "home:group:7"), "Home", []),
            (.source(sourceID: "feed"), "Comics Feed", ["All in Comics Feed"]),
            (row.feedLibrary(1), "Comics Feed", ["Zines"]),
            (row.shelfLibrary, "Shelf", []),
            (.source(sourceID: "local"), "On Device", []),
        ] as [(LibraryScope, String, [String])] {
            let checked = row.chips(on: page).map { $0.menuOptions.filter(\.isChecked).map(\.title) }
            #expect(checked[0] == [first], "\(page)")
            #expect(checked.dropFirst().flatMap { $0 } == own, "\(page)")
        }
    }

    @Test func voiceOverIsToldOfTheMenusAndTheOpenLibrary() {
        let row = SeveralSources()
        func spoken(_ page: LibraryScope) -> [String?] {
            row.chips(on: page).map(\.spokenTitle)
        }

        #expect(spoken(.all) == [
            "All Libraries, source menu", "Home, library menu", "Comics Feed, library menu", "Small, all libraries",
            nil, "New, all libraries", nil,
        ])
        #expect(spoken(.taiyakuLibrary(sourceID: "home", libraryID: "home:library:12"))[1] == "Home, Raw, library menu")
        #expect(spoken(row.feedLibrary(1))[2] == "Comics Feed, Zines, library menu")
    }

    @Test func oneSourceHasNoMenu() {
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let feed = Source(id: "feed", kind: .opds, name: "Comics Feed")
        let server = Self.arranged(home.id, [
            .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
            .library(15),
        ])
        let raw = LibraryScope.taiyakuLibrary(sourceID: home.id, libraryID: "home:library:12")
        let feedLibraries = Self.opdsLibraries(of: feed, ["Comics", "Zines"])
        let zines = LibraryScope.opdsLibrary(sourceID: feed.id, libraryID: feedLibraries[1].id)
        let all = LibraryScope.source(sourceID: home.id)
        let small = Self.arranged(home.id, [.library(16)])

        for (chips, titles, lit) in [
            (Self.chips([home], [server]), ["All", "Volumes", "Raw", "comics"], "All"),
            (Self.chips([home], [server], active: raw), ["All", "Volumes", "Raw", "comics"], "Raw"),
            (Self.chips([home], [server], active: all), ["All", "Volumes", "Raw", "comics"], "All"),
            (Self.chips([home], []), ["All", "Home"], "All"),
            // All of a server with one library is that library.
            (Self.chips([home], [small], active: all), ["All", "Poetry"], "Poetry"),
            (Self.chips([feed], [], opdsLibraries: feedLibraries), ["All", "Comics", "Zines"], "All"),
            (Self.chips([feed], [], opdsLibraries: feedLibraries, active: zines), ["All", "Comics", "Zines"], "Zines"),
            // One library can be left, with its page still open.
            (Self.chips([feed], [], opdsLibraries: [feedLibraries[1]], active: zines), ["All", "Comics Feed"],
             "Comics Feed"),
            (Self.chips([feed], []), ["All", "Comics Feed"], "All"),
        ] as [([CompactScopeModel.Chip], [String], String)] {
            #expect(chips.map(\.title) == titles)
            #expect(chips.filter(\.isLit).map(\.title) == [lit], "\(titles)")
            #expect(chips.allSatisfy { $0.menuOptions.isEmpty }, "\(titles)")
            #expect(chips[0].spokenTitle == nil, "\(titles)")
            // All Libraries, its name in a search, is never cut.
            #expect(chips.map(\.titleWidthLimit) == [nil] + titles.dropFirst().map { _ in 220 }, "\(titles)")
        }
        #expect(Self.chips([home], [])[1].spokenTitle == "Home, all libraries")
    }

    @Test func onlyAllLibrariesWidensASearch() {
        let row = SeveralSources()
        let raw = LibraryScope.taiyakuLibrary(sourceID: "home", libraryID: "home:library:12")
        /// The choices in the row that widen a search of `page`. The others leave the page.
        func widening(on page: LibraryScope, isSearching: Bool = true) -> [String] {
            row.chips(on: page).flatMap(\.menuOptions).filter {
                CompactScopeModel.widensSearch(choosing: $0.scope, isSearching: isSearching, selected: page)
            }.map(\.title)
        }

        #expect(widening(on: raw) == ["All Libraries"])
        #expect(widening(on: .source(sourceID: "home")) == ["All Libraries"])
        // Nothing is wider than everything, and without a search All Libraries is a page to open.
        #expect(widening(on: .all).isEmpty)
        #expect(widening(on: raw, isSearching: false).isEmpty)
    }

    /// A source of each kind of chip: a server with a group, a feed of two libraries, a server and a feed of one, a
    /// server with none yet, and the imports.
    @MainActor
    private struct SeveralSources {
        let sources = [
            Source(id: "home", kind: .taiyaku, name: "Home"),
            Source(id: "feed", kind: .opds, name: "Comics Feed"),
            Source(id: "small", kind: .taiyaku, name: "Small"),
            Source(id: "shelf", kind: .opds, name: "Shelf"),
            Source(id: "new", kind: .taiyaku, name: "New"),
            Source(id: "local", kind: .local, name: "On Device"),
        ]
        let servers = [
            arranged("home", [
                .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
                .library(15),
            ]),
            arranged("small", [.group(LibraryArrangementGroup(id: 7, name: "Ebooks", libraries: [16]))]),
        ]
        let opdsLibraries: [CoreModels.OPDSLibrary]

        init() {
            opdsLibraries = OPDSLibraryNavigationTests.opdsLibraries(of: sources[1], ["Comics", "Zines"])
                + OPDSLibraryNavigationTests.opdsLibraries(of: sources[3], ["Main"])
        }

        /// Every page but the groups'.
        var pages: [LibraryScope] {
            [.all] + sources.map { .source(sourceID: $0.id) }
                + servers.flatMap(\.libraries).map { .taiyakuLibrary(sourceID: $0.sourceID, libraryID: $0.id) }
                + opdsLibraries.map { .opdsLibrary(sourceID: $0.sourceID, libraryID: $0.id) }
        }

        var groups: [LibraryScope] {
            servers.flatMap(\.groups).map { .taiyakuGroup(sourceID: $0.sourceID, groupID: $0.id) }
        }

        var shelfLibrary: LibraryScope { feedLibrary(2) }

        func feedLibrary(_ index: Int) -> LibraryScope {
            .opdsLibrary(sourceID: opdsLibraries[index].sourceID, libraryID: opdsLibraries[index].id)
        }

        /// The row with all of the sources, or with `source` alone.
        func chips(on page: LibraryScope, of source: Source? = nil) -> [CompactScopeModel.Chip] {
            OPDSLibraryNavigationTests.chips(
                source.map { [$0] } ?? sources, servers, opdsLibraries: opdsLibraries, active: page
            )
        }
    }

    private struct ArrangedLibraries {
        let libraries: [TaiyakuLibrary]
        let groups: [TaiyakuLibraryGroup]
    }

    /// The libraries of docs/contracts/library-arrangement.json that `items` places, stored as a refresh stores them.
    private static func arranged(_ sourceID: String, _ items: [LibraryArrangementItem]) -> ArrangedLibraries {
        let names = [11: "Volumes", 12: "Raw", 13: "Literature", 14: "Light Novels", 15: "comics", 16: "Poetry"]
        let rows = LibraryArrangementRows(items: items, sourceID: sourceID, knownLibraries: Set(names.keys))
        let libraries = rows.places.map { remoteID, place in
            TaiyakuLibrary(
                id: "\(sourceID):library:\(remoteID)",
                sourceID: sourceID,
                remoteID: remoteID,
                name: names[remoteID] ?? "",
                sortOrder: place.sortOrder,
                groupID: place.groupID
            )
        }
        return ArrangedLibraries(libraries: libraries, groups: rows.groups)
    }

    private static func opdsLibraries(of source: Source, _ names: [String]) -> [CoreModels.OPDSLibrary] {
        names.enumerated().map { index, name in
            CoreModels.OPDSLibrary(sourceID: source.id, remoteKey: name.lowercased(), name: name, sortOrder: index)
        }
    }

    private static func chips(
        _ sources: [Source],
        _ servers: [ArrangedLibraries],
        opdsLibraries: [CoreModels.OPDSLibrary] = [],
        active: LibraryScope = .all
    ) -> [CompactScopeModel.Chip] {
        CompactScopeModel.build(
            sources: sources,
            taiyakuLibrariesBySourceID: Dictionary(grouping: servers.flatMap(\.libraries), by: \.sourceID),
            taiyakuGroupsBySourceID: Dictionary(grouping: servers.flatMap(\.groups), by: \.sourceID),
            opdsLibrariesBySourceID: Dictionary(grouping: opdsLibraries, by: \.sourceID),
            activeScope: active
        )
    }

    /// Stores what a refresh of `source` that found these libraries stores.
    private static func store(_ server: ArrangedLibraries, of source: Source, in environment: AppEnvironment) throws {
        try environment.catalogStore.upsertTaiyakuLibraries(
            sourceID: source.id, libraries: server.libraries, seriesMemberships: [], volumeMemberships: []
        )
    }

    private static func librariesHub(entries: [(title: String, href: String)]) -> String {
        let navigation = entries.map { entry in
            #"{"title":"\#(entry.title)","href":"\#(entry.href)","type":"application/opds+json"}"#
        }.joined(separator: ",")
        return """
        {
          "metadata": { "title": "Catalog" },
          "links": [
            { "rel": "self", "href": "/opds/v2/catalog", "type": "application/opds+json" },
            { "rel": "start", "href": "/opds/v2/catalog", "type": "application/opds+json" }
          ],
          "groups": [
            {
              "metadata": { "title": "Libraries" },
              "navigation": [\(navigation)]
            }
          ]
        }
        """
    }

    private static func seriesFeed(title: String, items: [(title: String, href: String)]) -> String {
        let navigation = items.map { item in
            #"{"title":"\#(item.title)","href":"\#(item.href)","type":"application/opds+json"}"#
        }.joined(separator: ",")
        return """
        {
          "metadata": { "title": "\(title)" },
          "navigation": [\(navigation)]
        }
        """
    }

    private static func booksFeed(seriesTitle: String, seriesID: String, bookID: String, bookTitle: String) -> String {
        """
        {
          "metadata": { "title": "\(seriesTitle)" },
          "publications": [
            {
              "metadata": {
                "identifier": "\(bookID)",
                "title": "\(bookTitle)",
                "belongsTo": { "series": { "name": "\(seriesTitle)", "identifier": "\(seriesID)", "position": 1 } }
              },
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/books/\(bookID).cbz", "type": "application/vnd.comicbook+zip" }
              ]
            }
          ]
        }
        """
    }
}
