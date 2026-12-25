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
        #expect(layout.opdsSections[0].allRowTitle == "All in Example Komga")
        #expect(layout.opdsSections[0].isCollapsible == true)
        #expect(layout.opdsSections[0].libraries == [komgaComics, komgaManga])
        #expect(layout.opdsSections[0].defaultIsExpanded == true)
        #expect(layout.otherSources.map(\.id) == [single.id, flat.id, local.id])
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

    @Test func compactScopeChipsCollapseMultiLibraryOPDSIntoOneMenuChip() {
        let komga = Source(id: "komga", kind: .opds, name: "Example Komga")
        let single = Source(id: "stump", kind: .opds, name: "Stump")
        let flat = Source(id: "calibre", kind: .opds, name: "Calibre")
        let komgaLibraries = (0..<13).map { index in
            CoreModels.OPDSLibrary(
                sourceID: komga.id,
                remoteKey: "lib-\(index)",
                name: index == 0 ? "Comics" : "Library \(index)",
                sortOrder: index
            )
        }
        let stumpOnly = CoreModels.OPDSLibrary(sourceID: single.id, remoteKey: "only", name: "Main", sortOrder: 0)
        let comics = komgaLibraries[0]

        let allChips = CompactScopeModel.build(
            sources: [komga, single, flat],
            taiyakuLibrariesBySourceID: [:],
            taiyakuGroupsBySourceID: [:],
            opdsLibrariesBySourceID: [
                komga.id: komgaLibraries,
                single.id: [stumpOnly],
            ],
            activeScope: .all
        )

        #expect(allChips.map(\.id) == ["scope:all", "scope:opds:komga", "scope:source:stump", "scope:source:calibre"])
        let komgaChip = allChips[1]
        #expect(komgaChip.title == "Example Komga")
        #expect(komgaChip.menuOptions.count == 14)
        #expect(komgaChip.menuOptions[0].title == "All in Example Komga")
        #expect(komgaChip.menuOptions[0].scope == .source(sourceID: komga.id))
        #expect(komgaChip.menuOptions[1].title == "Comics")
        #expect(komgaChip.menuOptions[1].scope == .opdsLibrary(sourceID: komga.id, libraryID: comics.id))
        #expect(komgaChip.isSelected(for: .all) == false)
        #expect(komgaChip.isSelected(for: .source(sourceID: komga.id)) == true)
        #expect(komgaChip.isSelected(for: .opdsLibrary(sourceID: komga.id, libraryID: comics.id)) == true)

        #expect(allChips[2].menuOptions.isEmpty)
        #expect(allChips[3].menuOptions.isEmpty)

        let selectedChips = CompactScopeModel.build(
            sources: [komga, single, flat],
            taiyakuLibrariesBySourceID: [:],
            taiyakuGroupsBySourceID: [:],
            opdsLibrariesBySourceID: [
                komga.id: komgaLibraries,
                single.id: [stumpOnly],
            ],
            activeScope: .opdsLibrary(sourceID: komga.id, libraryID: comics.id)
        )
        #expect(selectedChips[1].title == "Example Komga · Comics")
        #expect(selectedChips[1].isSelected(for: .opdsLibrary(sourceID: komga.id, libraryID: comics.id)) == true)
    }

    @Test func chipsFollowTheArrangement() {
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let server = Self.arranged(home.id, [
            .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
            .group(LibraryArrangementGroup(id: 9, name: "Later", libraries: [])),
            .library(15),
            .group(LibraryArrangementGroup(id: 8, name: "Ebooks", libraries: [13])),
            .library(14),
            .library(16),
        ])

        let chips = Self.chips([home], [server])

        #expect(chips.map(\.title) == ["All", "Manga", "comics", "Ebooks", "Light Novels", "Poetry"])
        #expect(chips[1].systemImage == "rectangle.stack.fill")
        #expect(chips[1].scope == .taiyakuGroup(sourceID: home.id, groupID: "home:group:7"))
        #expect(chips[1].menuOptions.map(\.title) == ["All in Manga", "Volumes", "Raw"])
        #expect(chips[1].menuOptions.map(\.scope) == [
            .taiyakuGroup(sourceID: home.id, groupID: "home:group:7"),
            .taiyakuLibrary(sourceID: home.id, libraryID: "home:library:11"),
            .taiyakuLibrary(sourceID: home.id, libraryID: "home:library:12"),
        ])
        #expect(chips[2].menuOptions.isEmpty)
        #expect(chips[3].menuOptions.map(\.title) == ["All in Ebooks", "Literature"])
    }

    @Test func everyLibraryAndGroupIsReachable() {
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let away = Source(id: "away", kind: .taiyaku, name: "Away")
        let servers = [home, away].map { source in
            Self.arranged(source.id, [
                .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
                .library(15),
                .group(LibraryArrangementGroup(id: 8, name: "Ebooks", libraries: [13])),
                .library(14),
                .library(16),
            ])
        }

        // A menu chip is reached through its options, any other by its own scope.
        let reachable = Self.chips([home, away], servers).flatMap { chip in
            chip.menuOptions.isEmpty ? [chip.scope] : chip.menuOptions.map(\.scope)
        }

        var expected: [LibraryScope] = [.all, .source(sourceID: home.id), .source(sourceID: away.id)]
        for server in servers {
            expected += server.groups.map { .taiyakuGroup(sourceID: $0.sourceID, groupID: $0.id) }
            expected += server.libraries.map { .taiyakuLibrary(sourceID: $0.sourceID, libraryID: $0.id) }
        }
        #expect(reachable.count == expected.count)
        #expect(Set(reachable) == Set(expected))
    }

    @Test func aServerBesideOtherSourcesHasAChipForAllOfIt() {
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let away = Source(id: "away", kind: .taiyaku, name: "Away")
        let local = Source(id: "local", kind: .local, name: "On Device")
        let homeServer = Self.arranged(home.id, [
            .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
            .library(15),
        ])
        // All of a server with one library is that library.
        let awayServer = Self.arranged(away.id, [.library(16)])

        let chips = Self.chips([home, away, local], [homeServer, awayServer])
        #expect(chips.map(\.title) == ["All", "Home", "Manga", "comics", "Poetry", "On Device"])
        #expect(chips[1].scope == .source(sourceID: home.id))
        #expect(chips[1].menuOptions.isEmpty)

        // All of the only source is All.
        #expect(Self.chips([home], [homeServer]).map(\.title) == ["All", "Manga", "comics"])
    }

    @Test func aServersChipHasTheIconOfItsSearchResults() {
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let local = Source(id: "local", kind: .local, name: "On Device")
        let server = Self.arranged(home.id, [.library(15), .library(16)])

        let chips = Self.chips([home, local], [server])

        #expect(chips.map(\.title) == ["All", "Home", "comics", "Poetry", "On Device"])
        #expect(chips[1].systemImage == CompactScopeModel.icon(for: .taiyaku))
        #expect(chips[4].systemImage == CompactScopeModel.icon(for: .local))
    }

    @Test func aServersChipDiffersFromItsLibrarysOfTheSameName() {
        let comics = Source(id: "comics", kind: .taiyaku, name: "comics")
        let local = Source(id: "local", kind: .local, name: "On Device")
        let server = Self.arranged(comics.id, [.library(15), .library(16)])

        let chips = Self.chips([comics, local], [server])

        #expect(chips.map(\.title) == ["All", "comics", "comics", "Poetry", "On Device"])
        #expect(chips[1].systemImage != chips[2].systemImage)
        #expect(chips.map { $0.spokenTitle ?? $0.title } == ["All", "comics, all libraries", "comics", "Poetry", "On Device"])
    }

    @Test func everyPageLightsOneChip() {
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let small = Source(id: "small", kind: .taiyaku, name: "Small")
        let grouped = Source(id: "grouped", kind: .taiyaku, name: "Grouped")
        let new = Source(id: "new", kind: .taiyaku, name: "New")
        let feed = Source(id: "feed", kind: .opds, name: "Comics Feed")
        let shelf = Source(id: "shelf", kind: .opds, name: "Shelf")
        let local = Source(id: "local", kind: .local, name: "On Device")
        let sources = [home, small, grouped, new, feed, shelf, local]
        let servers = [
            Self.arranged(home.id, [
                .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
                .library(15),
            ]),
            Self.arranged(small.id, [.library(16)]),
            Self.arranged(grouped.id, [.group(LibraryArrangementGroup(id: 7, name: "Ebooks", libraries: [13]))]),
        ]
        let opdsLibraries = [(feed, "comics"), (feed, "zines"), (shelf, "main")].map { source, key in
            CoreModels.OPDSLibrary(sourceID: source.id, remoteKey: key, name: key.capitalized, sortOrder: 0)
        }

        var pages: [LibraryScope] = [.all]
        pages += sources.map { .source(sourceID: $0.id) }
        pages += servers.flatMap(\.groups).map { .taiyakuGroup(sourceID: $0.sourceID, groupID: $0.id) }
        pages += servers.flatMap(\.libraries).map { .taiyakuLibrary(sourceID: $0.sourceID, libraryID: $0.id) }
        pages += opdsLibraries.map { .opdsLibrary(sourceID: $0.sourceID, libraryID: $0.id) }

        for page in pages {
            let lit = Self.chips(sources, servers, opdsLibraries: opdsLibraries, active: page)
                .filter { $0.isSelected(for: page) }
            #expect(lit.count == 1, "\(page): \(lit.map(\.title))")
        }
    }

    @Test func aGroupsChipNamesItsOpenLibrary() {
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let server = Self.arranged(home.id, [
            .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
            .library(15),
            .group(LibraryArrangementGroup(id: 8, name: "Ebooks", libraries: [13])),
        ])
        let raw = LibraryScope.taiyakuLibrary(sourceID: home.id, libraryID: "home:library:12")
        let manga = LibraryScope.taiyakuGroup(sourceID: home.id, groupID: "home:group:7")
        let comics = LibraryScope.taiyakuLibrary(sourceID: home.id, libraryID: "home:library:15")

        let inRaw = Self.chips([home], [server], active: raw)
        #expect(inRaw.map(\.title) == ["All", "Manga · Raw", "comics", "Ebooks"])
        #expect(inRaw.map { $0.isSelected(for: raw) } == [false, true, false, false])

        // The parts of a title, so that a narrow chip can cut the group's name before what follows it.
        #expect(inRaw[1].groupTitle == CompactScopeModel.GroupTitle(name: "Manga", rest: " · Raw"))
        #expect(inRaw.map { $0.groupTitle != nil } == [false, true, false, true])

        let inManga = Self.chips([home], [server], active: manga)
        #expect(inManga[1].groupTitle == CompactScopeModel.GroupTitle(name: "Manga", rest: ""))
        #expect(inManga.map(\.title) == ["All", "Manga", "comics", "Ebooks"])
        #expect(inManga.map { $0.isSelected(for: manga) } == [false, true, false, false])

        let inComics = Self.chips([home], [server], active: comics)
        #expect(inComics.map { $0.isSelected(for: comics) } == [false, false, true, false])
    }

    @Test func sharedGroupNamesSayTheirServer() {
        let home = Source(id: "home", kind: .taiyaku, name: "Home")
        let away = Source(id: "away", kind: .taiyaku, name: "Away")
        let homeServer = Self.arranged(home.id, [
            .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
            .group(LibraryArrangementGroup(id: 8, name: "Poetry", libraries: [13])),
            .group(LibraryArrangementGroup(id: 9, name: "Ebooks", libraries: [14])),
        ])
        let awayServer = Self.arranged(away.id, [
            .group(LibraryArrangementGroup(id: 7, name: "manga", libraries: [11])),
            .library(16),
        ])
        let raw = LibraryScope.taiyakuLibrary(sourceID: home.id, libraryID: "home:library:12")

        let chips = Self.chips([home, away], [homeServer, awayServer], active: raw)

        #expect(chips.map(\.title) == [
            "All", "Home", "Manga · Raw (Home)", "Poetry (Home)", "Ebooks", "Away", "manga (Away)", "Poetry (Away)",
        ])
        #expect(chips[2].groupTitle == CompactScopeModel.GroupTitle(name: "Manga", rest: " · Raw (Home)"))
        #expect(chips[6].groupTitle == CompactScopeModel.GroupTitle(name: "manga", rest: " (Away)"))
        // The menu is already under its chip's server.
        #expect(chips[2].menuOptions.map(\.title) == ["All in Manga", "Volumes", "Raw"])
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
