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
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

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
        #expect(environment.isOPDSSidebarSectionExpanded(for: komga.id) == true)

        // Five libraries with two sources still default to expanded.
        let second = Source(id: "local", kind: .local, name: "On Device")
        try environment.catalogStore.upsertSources([komga, second])
        #expect(SidebarLayoutModel.defaultOPDSExpansionState(libraryCount: fiveLibraries.count, sourceCount: 2) == true)

        // Six libraries with two sources default to collapsed in both the layout model and environment.
        let multiSourceLayout = SidebarLayoutModel.build(
            sources: [komga, second],
            taiyakuLibrariesBySourceID: [:],
            opdsLibrariesBySourceID: [komga.id: sixLibraries]
        )
        #expect(multiSourceLayout.opdsSections.first?.defaultIsExpanded == false)
        environment.reloadFromStore()
        #expect(environment.isOPDSSidebarSectionExpanded(for: komga.id) == false)

        // Explicit toggle persists across AppEnvironment instances sharing UserDefaults.
        environment.setOPDSSidebarSectionExpanded(true, for: komga.id)
        let key = "taiyaku.opdsSidebarExpanded.\(komga.id)"
        #expect(defaults.object(forKey: key) as? Bool == true)
        #expect(environment.isOPDSSidebarSectionExpanded(for: komga.id) == true)

        let reloaded = AppEnvironment(database: database, userDefaults: defaults)
        #expect(reloaded.isOPDSSidebarSectionExpanded(for: komga.id) == true)

        reloaded.setOPDSSidebarSectionExpanded(false, for: komga.id)
        #expect(defaults.object(forKey: key) as? Bool == false)
        #expect(reloaded.isOPDSSidebarSectionExpanded(for: komga.id) == false)
    }

    @Test func completeCrawlRemovingLibraryFallsBackToSourcePartialCrawlKeepsSelectionAndDeleteFallsBackToAll() async throws {
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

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
        let expandedKey = AppEnvironment.opdsSidebarExpandedDefaultsKey(for: source.id)
        environment.setOPDSSidebarSectionExpanded(false, for: source.id)
        #expect(defaults.object(forKey: expandedKey) as? Bool == false)
        environment.selectedDestination = .library(.opdsLibrary(sourceID: source.id, libraryID: comics.id))
        try environment.deleteSource(source)
        #expect(environment.selectedDestination == .library(.all))
        #expect(defaults.object(forKey: expandedKey) == nil)
        #expect(environment.isOPDSSidebarSectionExpanded(for: source.id) == true)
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
            opdsLibrariesBySourceID: [
                komga.id: komgaLibraries,
                single.id: [stumpOnly],
            ],
            selectedLibraryScope: .all,
            activeScope: .all,
            searching: false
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
            opdsLibrariesBySourceID: [
                komga.id: komgaLibraries,
                single.id: [stumpOnly],
            ],
            selectedLibraryScope: .opdsLibrary(sourceID: komga.id, libraryID: comics.id),
            activeScope: .opdsLibrary(sourceID: komga.id, libraryID: comics.id),
            searching: false
        )
        #expect(selectedChips[1].title == "Example Komga · Comics")
        #expect(selectedChips[1].isSelected(for: .opdsLibrary(sourceID: komga.id, libraryID: comics.id)) == true)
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
