import Foundation
import Testing
@testable import AppUI
import CoreModels
import OPDSClient
import Storage
import TaiyakuAPI

@MainActor
struct LibrarySearchTests {
    @Test func sourceRowsKeepLargeResultsSeparateWhenAnotherSourceArrives() throws {
        let server = Source(id: "a", kind: .taiyaku, name: "Server")
        let local = Source(id: "b", kind: .local, name: "On Device")
        let catalog = Source(id: "c", kind: .opds, name: "Komga")
        let sources = [server, local, catalog]
        let titles = (0..<500).map { Series(id: "c:\($0)", sourceID: "c", title: "Forest \($0)") }
        var result = LibrarySearch.Presentation(items: titles, isSearching: true)
        let cached = try #require(result.sourceRows(scope: .all, sources: sources))
        #expect(cached.map(\.source.name) == ["Komga"])
        #expect(cached.first?.items == titles)

        let duplicate = Series(id: "a:1", sourceID: "a", title: "Forest 0")
        let book = Series(id: "a:2", sourceID: "a", title: "Forest Guide", itemKind: .book)
        result.items.insert(duplicate, at: 1)
        result.items.append(book)
        let rows = try #require(result.sourceRows(scope: .all, sources: sources))
        #expect(rows.map(\.id) == ["a", "c"])
        #expect(rows.first?.items == [duplicate, book])
        #expect(rows.last?.items == titles)
    }

    @Test func sourceRowsLeaveSingleSourceAndScopedSearchInTheGrid() {
        let server = Source(id: "a", kind: .taiyaku, name: "Server")
        let local = Source(id: "b", kind: .local, name: "On Device")
        let result = LibrarySearch.Presentation(items: [Series(id: "a:1", sourceID: "a", title: "Forest")])
        #expect(result.sourceRows(scope: .all, sources: [server]) == nil)
        #expect(result.sourceRows(scope: .source(sourceID: "a"), sources: [server, local]) == nil)
        #expect(result.sourceRows(scope: .taiyakuLibrary(sourceID: "a", libraryID: "manga"), sources: [server, local]) == nil)
        #expect(result.sourceRows(scope: .opdsLibrary(sourceID: "a", libraryID: "comics"), sources: [server, local]) == nil)
    }

    @Test func allLibrariesIdentifiesSameTitleResultsByTheirOwnSource() throws {
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test")
        )
        let server = Source(id: "first", kind: .taiyaku, name: "Reading Room Taiyaku")
        let catalog = Source(id: "second", kind: .opds, name: "Reading Room Komga")
        let series = Series(id: "first:series:1", sourceID: "first", title: "Forest", volumeCount: 13)
        let other = Series(id: "second:series:1", sourceID: "second", title: "Forest", volumeCount: 1)
        let book = Series(id: "second:book:2", sourceID: "second", title: "Forest Guide", itemKind: .book)

        try environment.catalogStore.upsertSources([server])
        environment.reloadFromStore()
        environment.librarySearchText = "forest"
        #expect(environment.gridSource(for: series) == nil)

        try environment.catalogStore.upsertSources([server, catalog])
        environment.reloadFromStore()
        #expect(environment.gridSource(for: series)?.name == "Reading Room Taiyaku")
        #expect(environment.gridSource(for: other)?.name == "Reading Room Komga")
        #expect(environment.gridSource(for: book)?.name == "Reading Room Komga")

        environment.selectedLibraryScope = .source(sourceID: "first")
        #expect(environment.gridSource(for: series) == nil)
        environment.searchAllLibraries = true
        #expect(environment.gridSource(for: series) == server)
        #expect(environment.gridSource(for: other) == catalog)
        environment.librarySearchText = ""
        #expect(environment.gridSource(for: series) == nil)
    }

    @Test func expandingSearchKeepsTheBrowsingLibraryAndResetsOnClearOrNavigation() throws {
        let fixture = try Fixture()
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test")
        )
        environment.selectedLibraryScope = fixture.narrowed
        environment.librarySearchText = "Forest"
        let original = environment.librarySearchRequest
        let scoped = try #require(try fixture.lookup(original.scope))
        #expect(scoped.targets.map(\.libraryID) == [7])
        #expect(scoped.localMatches(query: original.query).isEmpty)

        environment.searchAllLibraries = true
        let expanded = environment.librarySearchRequest
        let all = try #require(try fixture.lookup(expanded.scope))
        #expect(expanded.query == "Forest")
        #expect(all.targets.map(\.sourceID) == ["first", "second"])
        #expect(all.targets.allSatisfy { $0.libraryID == nil })
        #expect(all.localMatches(query: expanded.query) == ["local:forest"])
        #expect(environment.selectedDestination == .library(fixture.narrowed))

        environment.librarySearchText = "Forest Journal"
        #expect(environment.librarySearchRequest.scope == .all)
        environment.searchAllLibraries = false
        #expect(environment.librarySearchRequest.scope == fixture.narrowed)
        #expect(environment.librarySearchRequest.query == "Forest Journal")

        environment.searchAllLibraries = true
        environment.librarySearchText = "  "
        environment.librarySearchText = "Forest"
        #expect(environment.librarySearchRequest == original)

        environment.searchAllLibraries = true
        environment.selectedDestination = .library(.source(sourceID: "second"))
        #expect(environment.librarySearchRequest.scope == .source(sourceID: "second"))
        #expect(environment.librarySearchRequest.query == "Forest")
    }

    @Test func switchingLibrariesKeepsDetailStackIdentity() {
        let all = SidebarDestination.library(.all)
        let library = SidebarDestination.library(.taiyakuLibrary(sourceID: "first", libraryID: "7"))
        let source = SidebarDestination.library(.source(sourceID: "second"))

        #expect(all.detailStackID == .library)
        #expect(library.detailStackID == all.detailStackID)
        #expect(source.detailStackID == all.detailStackID)
        #expect(SidebarDestination.downloads.detailStackID == .downloads)
        #expect(SidebarDestination.sources.detailStackID == .sources)
        #expect(SidebarDestination.settings.detailStackID == .settings)
    }

    @Test func searchBarSyncRestoresBlankFieldOnMountAndClearsOnlySyncedText() {
        #expect(
            LibrarySearchBarSync.targetText(
                query: "Forest",
                displayedText: nil,
                isEditing: false,
                lastSyncedText: nil
            ) == "Forest"
        )
        #expect(
            LibrarySearchBarSync.targetText(
                query: "Forest",
                displayedText: "",
                isEditing: false,
                lastSyncedText: nil
            ) == "Forest"
        )
        #expect(
            LibrarySearchBarSync.targetText(
                query: "Forest",
                displayedText: "Forest",
                isEditing: false,
                lastSyncedText: nil
            ) == nil
        )
        #expect(
            LibrarySearchBarSync.targetText(
                query: "Forest",
                displayedText: "",
                isEditing: true,
                lastSyncedText: nil
            ) == nil
        )
        #expect(
            LibrarySearchBarSync.targetText(
                query: "",
                displayedText: "Forest",
                isEditing: false,
                lastSyncedText: "Forest"
            ) == ""
        )
        #expect(
            LibrarySearchBarSync.targetText(
                query: "",
                displayedText: "Other",
                isEditing: false,
                lastSyncedText: "Forest"
            ) == nil
        )
        #expect(
            LibrarySearchBarSync.targetText(
                query: "",
                displayedText: "Forest",
                isEditing: true,
                hasMarkedText: false,
                lastSyncedText: "Forest"
            ) == ""
        )
        #expect(
            LibrarySearchBarSync.targetText(
                query: "",
                displayedText: "Forest",
                isEditing: true,
                hasMarkedText: true,
                lastSyncedText: "Forest"
            ) == nil
        )
        #expect(
            LibrarySearchBarSync.targetText(
                query: "",
                displayedText: "",
                isEditing: false,
                lastSyncedText: nil
            ) == nil
        )
    }

    @Test func switchingBetweenLibrariesReusesCachedSearchResultsWithoutRefetching() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let libraryA = fixture.narrowed
        let libraryB = LibraryScope.source(sourceID: "second")
        let requestA = LibrarySearch.Request(query: "Alternate title", scope: libraryA, dataVersion: 0)
        let requestB = LibrarySearch.Request(query: "Alternate title", scope: libraryB, dataVersion: 0)

        actor FetchCounter {
            var counts: [String: Int] = [:]
            func record(_ target: LibrarySearchLookup.Target) {
                let key = "\(target.sourceID):\(target.libraryID.map(String.init) ?? "all")"
                counts[key, default: 0] += 1
            }
            func total() -> Int { counts.values.reduce(0, +) }
        }
        let counter = FetchCounter()

        await search.run(requestA, load: { try fixture.lookup(requestA.scope) }) { target, _ in
            await counter.record(target)
            return TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [], searchVersion: 2)
        }
        #expect(search.presentation(for: requestA).items.map(\.id) == ["first:series:1"])
        #expect(await counter.total() == 1)

        await search.run(requestB, load: { try fixture.lookup(requestB.scope) }) { target, _ in
            await counter.record(target)
            return TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [], searchVersion: 2)
        }
        #expect(search.presentation(for: requestB).items.map(\.id) == ["second:series:1"])
        #expect(await counter.total() == 2)

        // Switching back to Library A serves cached results immediately without refetching.
        let instantA = search.presentation(for: requestA)
        #expect(!instantA.isSearching)
        #expect(instantA.items.map(\.id) == ["first:series:1"])
        await search.run(requestA, load: { try fixture.lookup(requestA.scope) }) { target, _ in
            await counter.record(target)
            return TaiyakuLibraryGridDTO(series: [], unfiled: [], searchVersion: 2)
        }
        #expect(await counter.total() == 2)
        #expect(search.presentation(for: requestA).items.map(\.id) == ["first:series:1"])

        // Switching back to Library B also reuses its cache.
        let instantB = search.presentation(for: requestB)
        #expect(!instantB.isSearching)
        #expect(instantB.items.map(\.id) == ["second:series:1"])
        await search.run(requestB, load: { try fixture.lookup(requestB.scope) }) { target, _ in
            await counter.record(target)
            return TaiyakuLibraryGridDTO(series: [], unfiled: [], searchVersion: 2)
        }
        #expect(await counter.total() == 2)

        // Refreshing membership invalidates cached entries.
        let refreshedA = LibrarySearch.Request(query: "Alternate title", scope: libraryA, dataVersion: 1, membershipVersion: 1)
        #expect(search.presentation(for: refreshedA).isSearching)
        await search.run(refreshedA, load: { try fixture.lookup(refreshedA.scope) }) { target, _ in
            await counter.record(target)
            return TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [], searchVersion: 2)
        }
        #expect(await counter.total() == 3)

        // Clearing search clears cached entries so a later search fetches fresh results.
        let cleared = LibrarySearch.Request(query: "", scope: libraryA, dataVersion: 1, membershipVersion: 1)
        await search.run(cleared, load: { try fixture.lookup(cleared.scope) }) { target, _ in
            await counter.record(target)
            return nil
        }
        #expect(search.presentation(for: refreshedA).isSearching)
        await search.run(refreshedA, load: { try fixture.lookup(refreshedA.scope) }) { target, _ in
            await counter.record(target)
            return TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [], searchVersion: 2)
        }
        #expect(await counter.total() == 4)
    }

    @Test func incompleteOrDeniedSearchIsNotCachedAcrossLibrarySwitches() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let libraryA = fixture.narrowed
        let libraryB = LibraryScope.source(sourceID: "second")
        let requestA = LibrarySearch.Request(query: "Alternate title", scope: libraryA, dataVersion: 0)
        let requestB = LibrarySearch.Request(query: "Alternate title", scope: libraryB, dataVersion: 0)

        // Timed-out Library A search must not be cached.
        await search.run(requestA, load: { try fixture.lookup(requestA.scope) }) { _, _ in
            throw URLError(.timedOut)
        }
        #expect(search.presentation(for: requestA).isIncomplete)

        await search.run(requestB, load: { try fixture.lookup(requestB.scope) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [], searchVersion: 2)
        }
        #expect(search.presentation(for: requestA).isSearching)

        // Complete Library A search is cached, then a denied revalidation must evict it.
        await search.run(requestA, load: { try fixture.lookup(requestA.scope) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [], searchVersion: 2)
        }
        #expect(search.presentation(for: requestA).items.map(\.id) == ["first:series:1"])

        await search.run(requestA, load: { try fixture.lookup(requestA.scope) }) { _, _ in
            throw TaiyakuAPIError.unauthorized
        }
        #expect(search.presentation(for: requestA).items.isEmpty)

        await search.run(requestB, load: { try fixture.lookup(requestB.scope) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [], searchVersion: 2)
        }
        #expect(search.presentation(for: requestA).isSearching)
        #expect(search.presentation(for: requestA).items.isEmpty)
    }

    @Test(arguments: ["Bride of the Forest", "The Lantern Chapter"])
    func serverMatchesUseScopedCatalogIdentityAndCounts(query: String) async throws {
        let fixture = try Fixture()
        let request = LibrarySearch.Request(query: query, scope: fixture.narrowed, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)

        await search.run(request, load: { try fixture.lookup(request.scope) }) { target, text in
            #expect(text == query)
            #expect(target.sourceID == "first")
            #expect(target.libraryID == 7)
            let matching = Self.hit(1)
            return TaiyakuLibraryGridDTO(
                series: [matching, matching, Self.hit(2), Self.hit(999)],
                unfiled: [Self.unfiled, Self.unfiled]
            )
        }

        let result = search.presentation(for: request)
        #expect(!result.isSearching)
        #expect(!result.isIncomplete)
        #expect(result.items.map(\.id) == ["first:series:1", "first:unfiled:one-shot"])
        #expect(result.items.map(\.title) == ["Canonical", "A standalone"])
        #expect(result.items.map(\.volumeCount) == [2, 1])
        #expect(result.items.last?.standaloneVolumeID == "first:work:one-shot")
        #expect(try fixture.store.fetchSeries(sourceID: "first", includeEPUBOnly: true).count == 4)
    }

    @Test func collidingRemoteIDsDoNotMatchAcrossSourcesAndFailuresKeepOtherHits() async throws {
        let fixture = try Fixture()
        let request = LibrarySearch.Request(query: "Forest", scope: .all, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)

        await search.run(request, load: { try fixture.lookup(request.scope) }) { target, _ in
            #expect(target.libraryID == nil)
            switch target.sourceID {
            case "first": return TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [])
            case "second": throw URLError(.notConnectedToInternet)
            default:
                Issue.record("Unexpected search target: \(target.sourceID)")
                return nil
            }
        }

        let result = search.presentation(for: request)
        #expect(result.isIncomplete)
        #expect(!result.isSearching)
        #expect(Set(result.items.map(\.id)) == ["first:series:1", "local:forest"])
    }

    @Test(arguments: [false, true])
    func completeSearchReplacesOnlyItsOwnCachedHitsInEitherResponseOrder(emptyArrivesFirst: Bool) async throws {
        let fixture = try Fixture()
        for sourceID in ["first", "second"] {
            try fixture.store.upsertCatalog(sourceID: sourceID, series: [
                Series(id: "\(sourceID):series:2", sourceID: sourceID, title: "Forest Journal")
            ], volumes: [], pruneMissing: false)
        }
        let request = LibrarySearch.Request(query: "Forest", scope: .all, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)
        let first = SuspendedResponse()
        let second = SuspendedResponse()
        let empty = TaiyakuLibraryGridDTO(series: [], unfiled: [], searchVersion: 2)
        let matching = TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [], searchVersion: 2)
        let task = Task {
            await search.run(request, load: { try fixture.lookup(.all) }) { target, _ in
                await (target.sourceID == "first" ? first : second).wait()
            }
        }
        await first.waitUntilRequested()
        await second.waitUntilRequested()
        #expect(Set(search.presentation(for: request).items.map(\.id)) == [
            "first:series:2", "second:series:2", "local:forest"
        ])

        if emptyArrivesFirst {
            await first.finish(with: empty)
        } else {
            await second.finish(with: matching)
        }
        let interimIDs: Set<String> = emptyArrivesFirst
            ? ["second:series:2", "local:forest"]
            : ["first:series:2", "second:series:1", "local:forest"]
        let deadline = ContinuousClock.now + .seconds(2)
        while Set(search.presentation(for: request).items.map(\.id)) != interimIDs, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(search.presentation(for: request).isSearching)
        #expect(Set(search.presentation(for: request).items.map(\.id)) == interimIDs)

        if emptyArrivesFirst {
            await second.finish(with: matching)
        } else {
            await first.finish(with: empty)
        }
        await task.value
        let result = search.presentation(for: request)
        #expect(Set(result.items.map(\.id)) == ["second:series:1", "local:forest"])
        #expect(!result.isSearching)
        #expect(!result.isIncomplete)
        #expect(!result.hasUncachedMatches)
    }

    @Test(arguments: [nil, 1, 3] as [Int?])
    func olderOrUnknownVersionsKeepCachedHitsDuringCompleteSearch(version: Int?) async throws {
        let fixture = try Fixture()
        for sourceID in ["first", "second"] {
            try fixture.store.upsertCatalog(sourceID: sourceID, series: [
                Series(id: "\(sourceID):series:2", sourceID: sourceID, title: "Forest Journal")
            ], volumes: [], pruneMissing: false)
        }
        let request = LibrarySearch.Request(query: "Forest", scope: .all, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)
        let empty = TaiyakuLibraryGridDTO(series: [], unfiled: [], searchVersion: 2)
        let legacy = TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [], searchVersion: version)
        await search.run(request, load: { try fixture.lookup(.all) }) { target, _ in
            target.sourceID == "first" ? empty : legacy
        }
        let result = search.presentation(for: request)
        #expect(Set(result.items.map(\.id)) == ["second:series:1", "second:series:2", "local:forest"])
        #expect(!result.isIncomplete)
    }

    @Test(arguments: [URLError(.timedOut) as any Error & Sendable, TaiyakuAPIError.unauthorized, TaiyakuAPIError.httpStatus(403, "Forbidden")])
    func completeSearchRevalidationKeepsPreviousHitsUntilFallback(error: any Error & Sendable) async throws {
        let fixture = try Fixture()
        try fixture.store.upsertCatalog(sourceID: "first", series: [
            Series(id: "first:series:2", sourceID: "first", title: "Forest Journal")
        ], volumes: [], pruneMissing: false)
        let scope = LibraryScope.source(sourceID: "first")
        let before = LibrarySearch.Request(query: "Forest", scope: scope, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)
        let matching = TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [], searchVersion: 2)
        await search.run(before, load: { try fixture.lookup(scope) }) { _, _ in matching }
        #expect(search.presentation(for: before).items.map(\.id) == ["first:series:1"])

        let updated = LibrarySearch.Request(query: before.query, scope: scope, dataVersion: 1)
        let response = SuspendedResponse()
        let task = Task {
            await search.run(updated, load: { try fixture.lookup(scope) }) { _, _ in
                _ = await response.wait()
                throw error
            }
        }
        await response.waitUntilRequested()
        #expect(search.presentation(for: updated).items.map(\.id) == ["first:series:1"])
        await response.finish(with: nil)
        await task.value

        let result = search.presentation(for: updated)
        let expected: Set<String> = error is URLError ? ["first:series:1", "first:series:2"] : ["first:series:2"]
        #expect(Set(result.items.map(\.id)) == expected)
        #expect(result.isIncomplete)
    }

    @Test(arguments: [TaiyakuAPIError.unauthorized, .httpStatus(403, "Forbidden")], [false, true])
    func deniedRevalidationDropsOnlyThatSourcesRemoteHits(denial: TaiyakuAPIError, otherTimesOut: Bool) async throws {
        let fixture = try Fixture()
        try fixture.store.upsertCatalog(sourceID: "first", series: [
            Series(id: "first:series:2", sourceID: "first", title: "Forest Journal")
        ], volumes: [], pruneMissing: false)
        let request = LibrarySearch.Request(query: "Forest", scope: .all, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)
        await search.run(request, load: { try fixture.lookup(request.scope) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [Self.hit(1), Self.hit(2)], unfiled: [])
        }
        #expect(Set(search.presentation(for: request).items.map(\.id)) == [
            "first:series:1", "first:series:2", "second:series:1", "local:forest"
        ])

        await search.run(request, load: { try fixture.lookup(request.scope) }) { target, _ in
            if target.sourceID == "first" { throw denial }
            if otherTimesOut { throw URLError(.timedOut) }
            return TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [])
        }
        let expected: Set<String> = ["first:series:2", "second:series:1", "local:forest"]
        let result = search.presentation(for: request)
        #expect(Set(result.items.map(\.id)) == expected)
        #expect(result.isIncomplete)
        #expect(!result.isSearching)

        await search.run(request, load: { try fixture.lookup(request.scope) }) { _, _ in
            throw URLError(.timedOut)
        }
        #expect(Set(search.presentation(for: request).items.map(\.id)) == expected)
    }

    @Test(arguments: [nil, 2] as [Int?])
    func uncachedMatchesOfferRefreshAlongsideOtherSourceRows(searchVersion: Int?) async throws {
        let fixture = try Fixture()
        let request = LibrarySearch.Request(query: "forest", scope: .all, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)
        await search.run(request, load: { try fixture.lookup(.all) }) { target, _ in
            TaiyakuLibraryGridDTO(
                series: target.sourceID == "first" ? [Self.hit(999)] : [], unfiled: [], searchVersion: searchVersion
            )
        }
        let result = search.presentation(for: request)
        #expect(result.items.map(\.id) == ["local:forest"])
        #expect(result.showsInlineRefresh)
        #expect(result.emptyState() == nil)

        await search.run(request, load: { try fixture.lookup(.all) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [], unfiled: [], searchVersion: searchVersion)
        }
        #expect(!search.presentation(for: request).showsInlineRefresh)
    }

    @Test(arguments: [nil, 2] as [Int?])
    func uncachedServerMatchOffersRefreshUntilTheCatalogContainsIt(searchVersion: Int?) async throws {
        let fixture = try Fixture()
        let scope = LibraryScope.source(sourceID: "first")
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "New alternate title", scope: scope, dataVersion: 0)
        await search.run(request, load: { try fixture.lookup(scope) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [Self.hit(999)], unfiled: [], searchVersion: searchVersion)
        }
        let empty = search.presentation(for: request)
        #expect(empty.items.isEmpty)
        #expect(!empty.showsInlineRefresh)
        #expect(empty.emptyState() == .searchNeedsRefresh)

        try fixture.store.upsertCatalog(sourceID: "first", series: [
            Series(id: "first:series:999", sourceID: "first", title: "Newly indexed")
        ], volumes: [])
        let refreshed = LibrarySearch.Request(query: request.query, scope: scope, dataVersion: 1, membershipVersion: 1)
        let response = SuspendedResponse()
        let recheck = Task {
            await search.run(refreshed, load: { try fixture.lookup(scope) }) { _, _ in
                await response.wait()
            }
        }
        await response.waitUntilRequested()
        #expect(search.presentation(for: refreshed).items.map(\.title) == ["Newly indexed"])
        await response.finish(with: TaiyakuLibraryGridDTO(series: [Self.hit(999)], unfiled: [], searchVersion: searchVersion))
        await recheck.value
        let result = search.presentation(for: refreshed)
        #expect(result.items.map(\.title) == ["Newly indexed"])
        #expect(result.emptyState() == nil)

        await search.run(refreshed, load: { try fixture.lookup(scope) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [], unfiled: [], searchVersion: searchVersion)
        }
        #expect(search.presentation(for: refreshed).emptyState() == .searchNoMatches(query: refreshed.query))
    }

    @Test(arguments: [("opds", "cafe"), ("opds", "elodie"), ("opds", "habana"), ("opds", "noemie"),
                      ("local", "forest"), ("local", "joao"), ("local", "river"), ("local", "alicia")])
    func cachedSeriesAndVolumeMetadataMatchLocalAndOPDS(sourceID: String, query: String) async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let scope: LibraryScope = .source(sourceID: sourceID)
        let request = LibrarySearch.Request(query: " \(query)\n", scope: scope, dataVersion: 0)
        await search.run(request, load: { try fixture.lookup(scope) }) { _, _ in
            Issue.record("Local and OPDS search must use the cached catalog")
            return nil
        }
        #expect(search.presentation(for: request).items.map(\.id) == [sourceID == "opds" ? "opds:series" : "local:forest"])
        #expect(!search.presentation(for: request).isIncomplete)
    }

    @Test(arguments: ["hidden volume", "hidden author", "scoped author", "visible volume"])
    func narrowedSearchUsesOnlyScopedVolumeMetadata(query: String) async throws {
        let fixture = try Fixture()
        let request = LibrarySearch.Request(query: query, scope: fixture.narrowed, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)
        await search.run(request, load: { try fixture.lookup(request.scope) }) { _, _ in nil }

        let result = search.presentation(for: request)
        #expect(result.isIncomplete)
        let expected = query.hasPrefix("hidden") ? [] : ["first:series:1"]
        #expect(result.items.map(\.id) == expected)
    }

    @Test func narrowedSearchDoesNotFallBackToSiblingSeriesAuthor() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let scope = fixture.narrowed
        let browsed = try fixture.store.fetchSeries(sourceID: "first", taiyakuLibraryID: "first:library:7", includeEPUBOnly: true)
        #expect(browsed.first?.author == "Sibling Cover Author")

        let hidden = LibrarySearch.Request(query: "Sibling Cover Author", scope: scope, dataVersion: 0)
        await search.run(hidden, load: { try fixture.lookup(scope) }) { _, _ in nil }
        #expect(search.presentation(for: hidden).items.isEmpty)

        let sibling = LibrarySearch.Request(
            query: "Sibling Cover Author",
            scope: .taiyakuLibrary(sourceID: "first", libraryID: "first:library:8"),
            dataVersion: 0
        )
        await search.run(sibling, load: { try fixture.lookup(sibling.scope) }) { _, _ in nil }
        #expect(search.presentation(for: sibling).items.map(\.id) == ["first:series:1"])
    }

    @Test func searchReusesCatalogUntilScopeOrVersionChanges() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)

        func matches(_ query: String, scope: LibraryScope, version: Int) async -> [String] {
            let request = LibrarySearch.Request(query: query, scope: scope, dataVersion: version)
            await search.run(request, load: {
                #expect(!Thread.isMainThread)
                return try fixture.lookup(scope)
            }) { _, _ in TaiyakuLibraryGridDTO(series: [], unfiled: []) }
            return search.presentation(for: request).items.map(\.id)
        }
        let local = LibraryScope.source(sourceID: "local")
        #expect(await matches("forest", scope: local, version: 0) == ["local:forest"])

        try fixture.store.upsertCatalog(sourceID: "local", series: [
            Series(id: "local:forest", sourceID: "local", title: "Desert"),
        ], volumes: [])
        #expect(await matches("fores", scope: local, version: 0) == ["local:forest"])
        #expect(await matches("desert", scope: local, version: 1) == ["local:forest"])
        #expect(await matches("cafe", scope: .all, version: 1) == ["opds:series"])
    }

    @Test func unresolvedScopesAndWhitespaceNeverBroadenSearch() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        for scope: LibraryScope in [
            .source(sourceID: "absent"),
            .taiyakuLibrary(sourceID: "first", libraryID: "first:library:999"),
            .taiyakuLibrary(sourceID: "second", libraryID: "first:library:7"),
            .taiyakuLibrary(sourceID: "opds", libraryID: "first:library:7"),
            .taiyakuGroup(sourceID: "first", groupID: "first:group:9"),
            .taiyakuGroup(sourceID: "second", groupID: "first:group:7"),
        ] {
            let request = LibrarySearch.Request(query: "Canonical", scope: scope, dataVersion: 0)
            await search.run(request, load: { try fixture.lookup(scope) }) { _, _ in
                Issue.record("An unresolved scope must not send a request")
                return nil
            }
            #expect(search.presentation(for: request).items.isEmpty)
            #expect(!search.presentation(for: request).isSearching)
        }
        let blank = LibrarySearch.Request(query: " \n\t ", scope: .all, dataVersion: 0)
        await search.run(blank, load: {
            Issue.record("Whitespace must not read the catalog")
            return try fixture.lookup(.all)
        }) { _, _ in
            Issue.record("Whitespace must not send a request")
            return nil
        }
        #expect(blank.query.isEmpty)
        #expect(!search.presentation(for: blank).isSearching)
    }

    @Test(arguments: ["clear", "query", "scope", "refresh"])
    func lateResponsesCannotReplaceCurrentResults(change: String) async throws {
        let fixture = try Fixture()
        let response = SuspendedResponse()
        let search = LibrarySearch(debounce: .zero)
        let old = LibrarySearch.Request(query: "old", scope: fixture.narrowed, dataVersion: 0)
        let task = Task {
            await search.run(old, load: { try fixture.lookup(old.scope) }) { _, _ in
                await response.wait()
            }
        }
        await response.waitUntilRequested()
        #expect(search.presentation(for: old).isSearching)
        let current = LibrarySearch.Request(
            query: change == "clear" ? "" : change == "query" ? "new" : "old",
            scope: change == "scope" ? .source(sourceID: "second") : old.scope,
            dataVersion: change == "refresh" ? 1 : 0
        )
        #expect(search.presentation(for: current).items.isEmpty)
        #expect(search.presentation(for: current).isSearching == (change != "clear"))
        await search.run(current, load: { try fixture.lookup(current.scope) }) { target, _ in
            #expect(target.sourceID == (change == "scope" ? "second" : "first"))
            #expect(target.libraryID == (change == "scope" ? nil : 7))
            return TaiyakuLibraryGridDTO(series: change == "scope" ? [Self.hit(1)] : [], unfiled: [])
        }
        await response.finish(with: TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: []))
        await task.value

        let result = search.presentation(for: current)
        #expect(!result.isSearching)
        #expect(result.items.map(\.id) == (change == "scope" ? ["second:series:1"] : []))
    }

    @Test func replacingCredentialsDropsDisplayedRemoteHitsForTheSameSource() async throws {
        let suite = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults
        )
        let url = try #require(URL(string: "https://example.test"))
        let source = try await environment.saveSource(kind: .taiyaku, name: "Server", baseURL: url, sourceCredentials: .apiKey("old"))
        let id = "\(source.id):series:1"
        let store = environment.catalogStore
        try store.upsertCatalog(sourceID: source.id, series: [
            Series(id: id, sourceID: source.id, title: "Canonical")
        ], volumes: [])
        environment.reloadFromStore()
        environment.librarySearchText = "Alternate title"
        let search = environment.librarySearch
        let original = environment.librarySearchRequest
        await search.run(original, load: {
            try LibrarySearchLookup(scope: original.scope, sources: [source], libraries: [], catalog: store)
        }) { _, _ in TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: []) }
        #expect(search.presentation(for: original).items.map(\.id) == [id])

        let updated = try await environment.saveSource(
            existingID: source.id, kind: .taiyaku, name: "Server", baseURL: url, sourceCredentials: .apiKey("new")
        )
        #expect(updated == source)
        let current = environment.librarySearchRequest
        await search.run(current, load: {
            try LibrarySearchLookup(scope: current.scope, sources: [updated], libraries: [], catalog: store)
        }) { _, _ in throw URLError(.notConnectedToInternet) }
        #expect(search.presentation(for: current).items.isEmpty)
    }

    @Test func cachedRowsStayVisibleDuringDetailRecheckButNotMembershipChanges() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let original = LibrarySearch.Request(query: "cafe", scope: .all, dataVersion: 0)
        await search.run(original, load: { try fixture.lookup(.all) }) { target, _ in
            TaiyakuLibraryGridDTO(series: target.sourceID == "first" ? [Self.hit(1)] : [], unfiled: [])
        }
        let hydrated = LibrarySearch.Request(query: "cafe", scope: .all, dataVersion: 1)
        let pending = search.presentation(for: hydrated)
        #expect(pending.isSearching)
        #expect(Set(pending.items.map(\.id)) == ["first:series:1", "opds:series"])
        let refreshed = LibrarySearch.Request(query: "cafe", scope: .all, dataVersion: 1, membershipVersion: 1)
        #expect(search.presentation(for: refreshed).items.isEmpty)
    }

    /// A server's hits here have titles that the device does not match.
    @Test func eachServersHitsJoinTheDevicesOwnAsTheyCome() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "cafe", scope: .all, dataVersion: 0)
        await search.run(before, load: { try fixture.lookup(.all) }) { target, _ in
            TaiyakuLibraryGridDTO(series: target.sourceID == "first" ? [Self.hit(1)] : [], unfiled: [])
        }
        let next = LibrarySearch.Request(query: "forest", scope: .all, dataVersion: 1)
        let response = SuspendedResponse()
        let task = Task {
            await search.run(next, load: { try fixture.lookup(.all) }) { target, _ in
                target.sourceID == "first"
                    ? await response.wait() : TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [])
            }
        }
        await response.waitUntilRequested()
        try await eventually("The other server's hit does not come") {
            Set(search.presentation(for: next).items.map(\.id)) == ["second:series:1", "local:forest"]
        }
        let pending = search.presentation(for: next)
        #expect(pending.isSearching)
        #expect(pending.query == "forest")

        await response.finish(with: TaiyakuLibraryGridDTO(series: [Self.hit(3)], unfiled: []))
        await task.value
        let result = search.presentation(for: next)
        #expect(!result.isSearching)
        #expect(result.query == "forest")
        #expect(Set(result.items.map(\.id)) == ["first:series:3", "second:series:1", "local:forest"])
    }

    @Test(.timeLimit(.minutes(1)))
    func theDevicesOwnHitsDoNotWaitForAServer() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "cafe", scope: .all, dataVersion: 0)
        await search.run(before, load: { try fixture.lookup(.all) }) { target, _ in
            TaiyakuLibraryGridDTO(series: target.sourceID == "first" ? [Self.hit(1)] : [], unfiled: [])
        }
        let next = LibrarySearch.Request(query: "forest", scope: .all, dataVersion: 0)
        let response = SuspendedResponse()
        let task = Task {
            await search.run(next, load: { try fixture.lookup(.all) }) { target, _ in
                target.sourceID == "first" ? await response.wait() : nil
            }
        }
        await response.waitUntilRequested()
        #expect(search.presentation(for: next).query == "forest")
        #expect(search.presentation(for: next).isSearching)
        // What a server found for the query before is no hit for this one.
        #expect(search.presentation(for: next).items.map(\.id) == ["local:forest"])
        task.cancel()
        await response.finish(with: nil)
        await task.value
    }

    /// The first server finds a title that the device does not match, so only its answer can fill that source's row.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aRowThatOnlyItsServerCanFillStandsUntilThatServerAnswers(findsItAgain: Bool) async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "fores", scope: .all, dataVersion: 0)
        await search.run(before, load: { try fixture.lookup(.all) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [])
        }
        let all: Set = ["first:series:1", "second:series:1", "local:forest"]
        #expect(Set(search.presentation(for: before).items.map(\.id)) == all)
        let next = LibrarySearch.Request(query: "forest", scope: .all, dataVersion: 0)
        let first = SuspendedResponse()
        let second = SuspendedResponse()
        let task = Task {
            await search.run(next, load: { try fixture.lookup(.all) }) { target, _ in
                target.sourceID == "first" ? await first.wait() : await second.wait()
            }
        }
        await first.waitUntilRequested()
        await second.waitUntilRequested()
        // The device's own hit is in without any server.
        #expect(search.presentation(for: next).query == "forest")
        #expect(Set(search.presentation(for: next).items.map(\.id)) == all)

        await second.finish(with: TaiyakuLibraryGridDTO(series: [], unfiled: []))
        try await eventually("The row of a server that found nothing stays") {
            Set(search.presentation(for: next).items.map(\.id)) == ["first:series:1", "local:forest"]
        }
        await first.finish(with: findsItAgain ? TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: []) : nil)
        await task.value
        #expect(Set(search.presentation(for: next).items.map(\.id))
            == (findsItAgain ? ["first:series:1", "local:forest"] : ["local:forest"]))
    }

    @Test(arguments: [("harrz", "harry", true), ("かn", "かな", true), ("harry", "h", true), ("canon", "zzz", false), ("a", "b", false),
                      ("harry", "hobbit", false)])
    func aCorrectedLetterContinuesTheQuery(before: String, after: String, continues: Bool) {
        func request(_ query: String) -> LibrarySearch.Request { .init(query: query, scope: .all, dataVersion: 0) }
        #expect(request(after).continuesTyping(of: request(before)) == continues)
        #expect(request(before).continuesTyping(of: request(after)) == continues)
    }

    @Test(arguments: [true, false])
    func aPageStandsWhileTheNextQueryHasNothingToShowYet(hasResults: Bool) async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "Alternate", scope: fixture.narrowed, dataVersion: 0)
        await search.run(before, load: { try fixture.lookup(before.scope) }) { _, _ in
            TaiyakuLibraryGridDTO(series: hasResults ? [Self.hit(1)] : [], unfiled: [])
        }
        let ids = hasResults ? ["first:series:1"] : []
        #expect(search.presentation(for: before).items.map(\.id) == ids)

        let next = LibrarySearch.Request(query: "Alternate title", scope: fixture.narrowed, dataVersion: 0)
        let response = SuspendedResponse()
        let task = Task {
            await search.run(next, load: { try fixture.lookup(next.scope) }) { _, _ in await response.wait() }
        }
        await response.waitUntilRequested()
        let pending = search.presentation(for: next)
        #expect(pending.isSearching)
        #expect(!pending.isBlank)
        #expect(pending.items.map(\.id) == ids)
        #expect(pending.emptyState() == (hasResults ? nil : .searchNoMatches(query: "Alternate")))
        await response.finish(with: TaiyakuLibraryGridDTO(series: [], unfiled: []))
        await task.value
        #expect(search.presentation(for: next).emptyState() == .searchNoMatches(query: "Alternate title"))
    }

    @Test func aPageOfAnotherQueryAltogetherDoesNotWaitForAServer() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "canon", scope: fixture.narrowed, dataVersion: 0)
        await search.run(before, load: { try fixture.lookup(before.scope) }) { _, _ in nil }
        #expect(!search.presentation(for: before).items.isEmpty)
        let next = LibrarySearch.Request(query: "zzz", scope: fixture.narrowed, dataVersion: 0)
        let response = SuspendedResponse()
        let task = Task {
            await search.run(next, load: { try fixture.lookup(next.scope) }) { _, _ in await response.wait() }
        }
        await response.waitUntilRequested()
        #expect(search.presentation(for: next).isBlank)
        #expect(search.presentation(for: next).emptyState() == nil)
        #expect(!search.presentation(for: next).isIncomplete)
        await response.finish(with: nil)
        await task.value
    }

    @Test func aSearchRunAgainKeepsItsPageAndTellsThatItSearches() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "zz", scope: fixture.narrowed, dataVersion: 0)
        await search.run(request, load: { try fixture.lookup(request.scope) }) { _, _ in nil }
        #expect(search.presentation(for: request).emptyState() == .searchUnavailable(query: "zz"))
        let response = SuspendedResponse()
        let task = Task {
            await search.run(request, load: { try fixture.lookup(request.scope) }) { _, _ in await response.wait() }
        }
        await response.waitUntilRequested()
        #expect(search.presentation(for: request).isSearching)
        #expect(search.presentation(for: request).emptyState() == .searchUnavailable(query: "zz"))
        let next = LibrarySearch.Request(query: "zzz", scope: fixture.narrowed, dataVersion: 0)
        #expect(search.presentation(for: next).emptyState() == .searchUnavailable(query: "zz"))

        let nextResponse = SuspendedResponse()
        let nextTask = Task {
            await search.run(next, load: { try fixture.lookup(next.scope) }) { _, _ in await nextResponse.wait() }
        }
        await nextResponse.waitUntilRequested()
        #expect(search.presentation(for: next).emptyState() == .searchUnavailable(query: "zz"))
        await response.finish(with: nil)
        await task.value
        await nextResponse.finish(with: nil)
        await nextTask.value
        #expect(search.presentation(for: next).emptyState() == .searchUnavailable(query: "zzz"))
        #expect(!search.presentation(for: next).isSearching)
    }

    @Test func aServerThatDropsTheOnlyHitsEmptiesNoPageBeforeTheOthersAnswer() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "standalone", scope: .all, dataVersion: 0)
        let response = SuspendedResponse()
        let first = SuspendedResponse()
        let task = Task {
            await search.run(request, load: { try fixture.lookup(.all) }) { target, _ in
                target.sourceID == "second" ? await response.wait() : await first.wait()
            }
        }
        await response.waitUntilRequested()
        await first.waitUntilRequested()
        await first.finish(with: TaiyakuLibraryGridDTO(series: [], unfiled: [], searchVersion: 2))
        // Nothing shows that the answer is in, so it gets time.
        try await Task.sleep(for: .milliseconds(100))
        #expect(search.presentation(for: request).items.map(\.id) == ["first:unfiled:one-shot"])
        await response.finish(with: TaiyakuLibraryGridDTO(series: [], unfiled: [], searchVersion: 2))
        await task.value
        #expect(search.presentation(for: request).emptyState() == .searchNoMatches(query: "standalone"))
    }

    @Test func theFirstSearchShowsNoEmptyPageBeforeItEnds() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let first = LibrarySearch.Request(query: "Alternate", scope: fixture.narrowed, dataVersion: 0)
        let response = SuspendedResponse()
        let task = Task {
            await search.run(first, load: { try fixture.lookup(first.scope) }) { _, _ in await response.wait() }
        }
        await response.waitUntilRequested()
        #expect(search.presentation(for: first).emptyState() == nil)
        #expect(search.presentation(for: first).isBlank)
        let next = LibrarySearch.Request(query: "Alternate title", scope: fixture.narrowed, dataVersion: 0)
        #expect(search.presentation(for: next).emptyState() == nil)
        await response.finish(with: nil)
        await task.value
    }

    @Test func whatStandsOverTheResultsGoesOnlyWhenASearchEndsWithoutIt() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "canon", scope: fixture.narrowed, dataVersion: 0)
        await search.run(before, load: { try fixture.lookup(before.scope) }) { _, _ in nil }
        #expect(search.presentation(for: before).isIncomplete)
        let next = LibrarySearch.Request(query: "canonical", scope: fixture.narrowed, dataVersion: 0)
        let response = SuspendedResponse()
        let task = Task {
            await search.run(next, load: { try fixture.lookup(next.scope) }) { _, _ in await response.wait() }
        }
        await response.waitUntilRequested()
        #expect(search.presentation(for: next).query == "canonical")
        #expect(search.presentation(for: next).isIncomplete)
        await response.finish(with: TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: []))
        await task.value
        #expect(!search.presentation(for: next).isIncomplete)
    }

    @Test func goingBackFromAQueryThatNeverRanAsksNoServerAgain() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .milliseconds(20))
        let first = LibrarySearch.Request(query: "canon", scope: fixture.narrowed, dataVersion: 0)
        await search.run(first, load: { try fixture.lookup(first.scope) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: [])
        }
        let next = LibrarySearch.Request(query: "canoni", scope: fixture.narrowed, dataVersion: 0)
        let typed = Task { await search.run(next, load: { try fixture.lookup(next.scope) }) { _, _ in nil } }
        await Task.yield()
        typed.cancel()
        await typed.value
        await search.run(first, load: { try fixture.lookup(first.scope) }) { _, _ in
            Issue.record("The server is asked again")
            return nil
        }
        #expect(!search.presentation(for: first).isIncomplete)
    }

    @Test func theNextQueryNeverShowsResultsOfAnotherScopeMembershipOrSource() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "cafe", scope: .all, dataVersion: 0)
        await search.run(before, load: { try fixture.lookup(.all) }) { _, _ in nil }
        #expect(!search.presentation(for: before).items.isEmpty)
        for next in [
            LibrarySearch.Request(query: "forest", scope: fixture.narrowed, dataVersion: 0),
            LibrarySearch.Request(query: "forest", scope: .all, dataVersion: 0, membershipVersion: 1),
            LibrarySearch.Request(query: "forest", scope: .all, dataVersion: 0, sourceVersion: 1),
        ] {
            let pending = search.presentation(for: next)
            #expect(pending.isSearching)
            #expect(pending.items.isEmpty)
        }
    }

    /// The device finds something for the next query too, so a page of it shows while the servers are still asked.
    @Test(.timeLimit(.minutes(1)), arguments: [(1, 0), (0, 1)])
    func noRowStandsOverFromAnotherMembershipOrSource(membershipVersion: Int, sourceVersion: Int) async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "fores", scope: .all, dataVersion: 0)
        await search.run(before, load: { try fixture.lookup(.all) }) { target, _ in
            TaiyakuLibraryGridDTO(series: target.sourceID == "first" ? [Self.hit(1)] : [], unfiled: [])
        }
        #expect(Set(search.presentation(for: before).items.map(\.id)) == ["first:series:1", "local:forest"])
        let next = LibrarySearch.Request(
            query: "forest", scope: .all, dataVersion: 0, membershipVersion: membershipVersion, sourceVersion: sourceVersion
        )
        let response = SuspendedResponse()
        let task = Task {
            await search.run(next, load: { try fixture.lookup(.all) }) { target, _ in
                target.sourceID == "first" ? await response.wait() : nil
            }
        }
        await response.waitUntilRequested()
        #expect(search.presentation(for: next).query == "forest")
        #expect(search.presentation(for: next).items.map(\.id) == ["local:forest"])
        await response.finish(with: nil)
        await task.value
    }

    @Test func goingBackFromAQueryThatNeverRanKeepsTheServersHits() async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .milliseconds(20))
        let first = LibrarySearch.Request(query: "Alternate title", scope: .all, dataVersion: 0)
        // One server's failure keeps the search out of the cache.
        await search.run(first, load: { try fixture.lookup(.all) }) { target, _ in
            target.sourceID == "first" ? TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: []) : nil
        }
        let next = LibrarySearch.Request(query: "Alternate titles", scope: .all, dataVersion: 0)
        let typed = Task { await search.run(next, load: { try fixture.lookup(.all) }) { _, _ in nil } }
        await Task.yield()
        typed.cancel()
        await typed.value
        await search.run(first, load: { try fixture.lookup(.all) }) { _, _ in nil }
        #expect(search.presentation(for: first).items.map(\.id) == ["first:series:1"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aBatchOfAFirstReadLeavesTheResultsInPlace() async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, library.server)
        environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
        server.listOPDSSeries(["River", "Riverside", "last"])
        server["/opds"] = .feed(CatalogServer.navigation([], links: [("Series", "/series")]))
        server["/series"] = .feed(CatalogServer.navigation(["River", "Riverside", "last"]))
        let (second, last) = (server.hold("/series/Riverside"), server.hold("/series/last"))
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.seriesTitles == ["River"] }

        func search() async {
            let request = environment.librarySearchRequest
            await environment.librarySearch.run(request, load: {
                [sources = environment.sources, catalog = environment.catalogStore] in
                try LibrarySearchLookup(scope: request.scope, sources: sources, libraries: [], catalog: catalog)
            }) { _, _ in nil }
        }
        func results() -> [String] {
            environment.librarySearch.presentation(for: environment.librarySearchRequest).items.map(\.title)
        }
        environment.librarySearchText = "river"
        await search()
        #expect(results() == ["River"])

        second.open()
        try await eventually("The batch is not shown") { library.seriesTitles == ["River", "Riverside"] }
        #expect(results() == ["River"])
        await search()
        #expect(results() == ["River", "Riverside"])
        #expect(refresh.result == nil)
        last.open()
        try await refresh.end().get()
    }

    @Test(arguments: [false, true])
    func displayedRemoteHitsSurviveRevalidationUnlessRemoved(noMatch: Bool) async throws {
        let fixture = try Fixture()
        let scope = fixture.narrowed
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "Alternate title", scope: scope, dataVersion: 0)
        await search.run(before, load: { try fixture.lookup(scope) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [Self.hit(1), Self.hit(3)], unfiled: [])
        }
        #expect(search.presentation(for: before).items.map(\.id) == ["first:series:1", "first:series:3"])

        let hydrated = LibrarySearch.Request(query: before.query, scope: scope, dataVersion: 1)
        let hydration = SuspendedResponse()
        let returning = Task {
            await search.run(hydrated, load: { try fixture.lookup(scope) }) { _, _ in
                await hydration.wait()
            }
        }
        #expect(search.presentation(for: hydrated).items.map(\.id) == ["first:series:1", "first:series:3"])
        await hydration.waitUntilRequested()
        #expect(search.presentation(for: hydrated).items.map(\.id) == ["first:series:1", "first:series:3"])
        await hydration.finish(with: nil)
        await returning.value
        #expect(search.presentation(for: hydrated).items.map(\.id) == ["first:series:1", "first:series:3"])

        try fixture.store.upsertTaiyakuLibraries(
            sourceID: "first", libraries: fixture.libraries,
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: "first:library:7", seriesID: "first:series:1", sourceID: "first")
            ],
            volumeMemberships: []
        )
        let changed = LibrarySearch.Request(query: before.query, scope: scope, dataVersion: 2, membershipVersion: 1)
        #expect(search.presentation(for: changed).items.isEmpty)
        let refresh = SuspendedResponse()
        let running = Task {
            await search.run(changed, load: { try fixture.lookup(scope) }) { _, _ in
                await refresh.wait()
            }
        }
        await refresh.waitUntilRequested()
        #expect(search.presentation(for: changed).items.map(\.id) == ["first:series:1"])
        await refresh.finish(with: noMatch ? TaiyakuLibraryGridDTO(series: [], unfiled: []) : nil)
        await running.value
        #expect(search.presentation(for: changed).items.map(\.id) == (noMatch ? [] : ["first:series:1"]))
    }

    @Test func cancelledSearchDoesNotPublishEvenWithoutANewRequest() async throws {
        let fixture = try Fixture()
        let response = SuspendedResponse()
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "old", scope: fixture.narrowed, dataVersion: 0)
        let task = Task {
            await search.run(request, load: { try fixture.lookup(request.scope) }) { _, _ in
                await response.wait()
            }
        }
        await response.waitUntilRequested()
        task.cancel()
        await response.finish(with: TaiyakuLibraryGridDTO(series: [Self.hit(1)], unfiled: []))
        await task.value
        #expect(search.presentation(for: request).items.isEmpty)
    }

    @Test func upgradedServerOrderIsAuthoritativeAndInterleavesSeriesAndBooks() async throws {
        let store = CatalogStore(database: try DatabaseManager.inMemory())
        let server = Source(id: "srv", kind: .taiyaku, name: "Server")
        try store.upsertSources([server])
        try store.upsertCatalog(sourceID: server.id, series: [
            Series(id: "srv:series:1", sourceID: server.id, title: "Oshi no Ko", updatedAt: Date(timeIntervalSince1970: 200)),
            Series(id: "srv:unfiled:oshi-solo", sourceID: server.id, title: "Kino - Shiori", updatedAt: Date(timeIntervalSince1970: 100),
                   itemKind: .book, standaloneVolumeID: "srv:work:oshi-solo"),
        ], volumes: [])
        let scope = LibraryScope.source(sourceID: server.id)
        let request = LibrarySearch.Request(query: "oshi", scope: scope, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)

        await search.run(request, load: {
            try LibrarySearchLookup(scope: scope, sources: [server], libraries: [], catalog: store)
        }) { _, _ in
            TaiyakuLibraryGridDTO(
                series: [Self.hit(1)],
                unfiled: [TaiyakuWorkCardDTO(id: 2, slug: "oshi-solo", title: "Kino - Shiori", aligned: false, pages: 1, opens: "jp", unread: true, editions: [])],
                searchVersion: 2,
                order: [.unfiled(slug: "oshi-solo"), .series(id: 1)]
            )
        }

        #expect(search.presentation(for: request).items.map(\.id) == ["srv:unfiled:oshi-solo", "srv:series:1"])
    }

    @Test func unupgradedV2ServerWithoutOrderKeepsAuthoritativeMembershipAndLocalRank() async throws {
        let store = CatalogStore(database: try DatabaseManager.inMemory())
        let server = Source(id: "srv", kind: .taiyaku, name: "Server")
        try store.upsertSources([server])
        try store.upsertCatalog(sourceID: server.id, series: [
            Series(id: "srv:series:1", sourceID: server.id, title: "Kino - Shiori", updatedAt: Date(timeIntervalSince1970: 400)),
            Series(id: "srv:series:2", sourceID: server.id, title: "Oshi no Ko", updatedAt: Date(timeIntervalSince1970: 100)),
            Series(id: "srv:series:3", sourceID: server.id, title: "AliasOnly", updatedAt: Date(timeIntervalSince1970: 300)),
            Series(id: "srv:series:4", sourceID: server.id, title: "Oshi Out Of Scope", updatedAt: Date(timeIntervalSince1970: 500)),
        ], volumes: [])
        let scope = LibraryScope.source(sourceID: server.id)
        let request = LibrarySearch.Request(query: "oshi", scope: scope, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)

        await search.run(request, load: {
            try LibrarySearchLookup(scope: scope, sources: [server], libraries: [], catalog: store)
        }) { _, _ in
            TaiyakuLibraryGridDTO(
                series: [Self.hit(3), Self.hit(1), Self.hit(2)],
                unfiled: [],
                searchVersion: 2
            )
        }

        #expect(search.presentation(for: request).items.map(\.id) == ["srv:series:2", "srv:series:1", "srv:series:3"])
    }

    @Test func v2ServerWithEmptyOrderKeepsAuthoritativeMembershipAndLocalRank() async throws {
        let store = CatalogStore(database: try DatabaseManager.inMemory())
        let server = Source(id: "srv", kind: .taiyaku, name: "Server")
        try store.upsertSources([server])
        try store.upsertCatalog(sourceID: server.id, series: [
            Series(id: "srv:series:1", sourceID: server.id, title: "Kino - Shiori", updatedAt: Date(timeIntervalSince1970: 400)),
            Series(id: "srv:series:2", sourceID: server.id, title: "Oshi no Ko", updatedAt: Date(timeIntervalSince1970: 100)),
            Series(id: "srv:series:3", sourceID: server.id, title: "AliasOnly", updatedAt: Date(timeIntervalSince1970: 300)),
            Series(id: "srv:series:4", sourceID: server.id, title: "Oshi Out Of Scope", updatedAt: Date(timeIntervalSince1970: 500)),
        ], volumes: [])
        let scope = LibraryScope.source(sourceID: server.id)
        let request = LibrarySearch.Request(query: "oshi", scope: scope, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)

        await search.run(request, load: {
            try LibrarySearchLookup(scope: scope, sources: [server], libraries: [], catalog: store)
        }) { _, _ in
            TaiyakuLibraryGridDTO(
                series: [Self.hit(3), Self.hit(1), Self.hit(2)],
                unfiled: [],
                searchVersion: 2,
                order: []
            )
        }

        #expect(search.presentation(for: request).items.map(\.id) == ["srv:series:2", "srv:series:1", "srv:series:3"])
    }

    @Test func localMatchKeepsBestRankAcrossSeriesAndVolumes() async throws {
        let store = CatalogStore(database: try DatabaseManager.inMemory())
        let local = Source(id: "local", kind: .local, name: "On Device")
        try store.upsertSources([local])
        try store.upsertCatalog(sourceID: local.id, series: [
            Series(id: "local:promoted", sourceID: local.id, title: "Kino - Shiori", updatedAt: Date(timeIntervalSince1970: 1)),
            Series(id: "local:literal", sourceID: local.id, title: "Hoshi", updatedAt: Date(timeIntervalSince1970: 2)),
        ], volumes: [
            Volume(id: "local:promoted:v1", sourceID: local.id, seriesID: "local:promoted", title: "Oshi"),
        ])
        let scope = LibraryScope.source(sourceID: local.id)
        let request = LibrarySearch.Request(query: "oshi", scope: scope, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)

        await search.run(request, load: {
            try LibrarySearchLookup(scope: scope, sources: [local], libraries: [], catalog: store)
        }) { _, _ in nil }

        #expect(search.presentation(for: request).items.map(\.id) == ["local:promoted", "local:literal"])
    }

    @Test func allLibrariesMultiSourcePreservesRankedOrderWithinEachSourceRow() async throws {
        let store = CatalogStore(database: try DatabaseManager.inMemory())
        let server = Source(id: "a", kind: .taiyaku, name: "Server")
        let local = Source(id: "b", kind: .local, name: "On Device")
        let sources = [server, local]
        try store.upsertSources(sources)
        try store.upsertCatalog(sourceID: server.id, series: [
            Series(id: "a:series:1", sourceID: server.id, title: "Kino - Shiori", updatedAt: Date(timeIntervalSince1970: 40)),
            Series(id: "a:series:2", sourceID: server.id, title: "Oshi no Ko", updatedAt: Date(timeIntervalSince1970: 10)),
        ], volumes: [])
        try store.upsertCatalog(sourceID: local.id, series: [
            Series(id: "b:weak", sourceID: local.id, title: "Kino - Shiori", updatedAt: Date(timeIntervalSince1970: 30)),
            Series(id: "b:strong", sourceID: local.id, title: "Oshi", updatedAt: Date(timeIntervalSince1970: 20)),
        ], volumes: [])
        let request = LibrarySearch.Request(query: "oshi", scope: .all, dataVersion: 0)
        let search = LibrarySearch(debounce: .zero)

        await search.run(request, load: {
            try LibrarySearchLookup(scope: .all, sources: sources, libraries: [], catalog: store)
        }) { _, _ in
            TaiyakuLibraryGridDTO(
                series: [Self.hit(2), Self.hit(1)],
                unfiled: [],
                searchVersion: 2,
                order: [.series(id: 2), .series(id: 1)]
            )
        }

        let rows = try #require(search.presentation(for: request).sourceRows(scope: .all, sources: sources))
        #expect(rows.map(\.id) == ["a", "b"])
        #expect(rows[0].items.map(\.id) == ["a:series:2", "a:series:1"])
        #expect(rows[1].items.map(\.id) == ["b:strong", "b:weak"])
    }

    nonisolated private static func hit(_ id: Int) -> TaiyakuSeriesCardDTO {
        TaiyakuSeriesCardDTO(id: id, title: "Canonical", works: 1, editions: 1, aligned: 0, added: 0, unread: 0)
    }

    @Test func opdsLibraryScopeFiltersSearchToThatLibraryAndAllWidensIt() async throws {
        let store = CatalogStore(database: try DatabaseManager.inMemory())
        let komga = Source(id: "komga", kind: .opds, name: "Example Komga")
        let comics = CoreModels.OPDSLibrary(sourceID: komga.id, remoteKey: "comics", name: "Comics", sortOrder: 0)
        let manga = CoreModels.OPDSLibrary(sourceID: komga.id, remoteKey: "manga", name: "Manga", sortOrder: 1)
        let comicsSeries = Series(id: "komga:series:saga-comics", sourceID: komga.id, title: "Saga West")
        let comicsVolume = Volume(id: "komga:vol:saga-comics-1", sourceID: komga.id, seriesID: comicsSeries.id, title: "Saga Issue 1")
        let mangaSeries = Series(id: "komga:series:saga-manga", sourceID: komga.id, title: "Saga East")
        let mangaVolume = Volume(id: "komga:vol:saga-manga-1", sourceID: komga.id, seriesID: mangaSeries.id, title: "Saga Volume 1")
        let volumeOnlyComics = Series(id: "komga:series:anthology", sourceID: komga.id, title: "Anthology")
        let volumeOnlyComicsHit = Volume(id: "komga:vol:anthology-1", sourceID: komga.id, seriesID: volumeOnlyComics.id, title: "Hidden Saga")
        let volumeOnlyManga = Series(id: "komga:series:collection", sourceID: komga.id, title: "Collection")
        let volumeOnlyMangaHit = Volume(id: "komga:vol:collection-1", sourceID: komga.id, seriesID: volumeOnlyManga.id, title: "Hidden Saga")

        try store.upsertSources([komga])
        try await store.addCrawled(
            series: [comicsSeries, mangaSeries, volumeOnlyComics, volumeOnlyManga],
            volumes: [comicsVolume, mangaVolume, volumeOnlyComicsHit, volumeOnlyMangaHit],
            sourceID: komga.id,
            isComplete: true,
            libraries: [comics, manga],
            seriesLibraryIDs: [
                comicsSeries.id: [comics.id],
                volumeOnlyComics.id: [comics.id],
                mangaSeries.id: [manga.id],
                volumeOnlyManga.id: [manga.id],
            ]
        )

        let scoped = try #require(try LibrarySearchLookup(
            scope: .opdsLibrary(sourceID: komga.id, libraryID: comics.id),
            sources: [komga],
            libraries: [],
            opdsLibraries: [comics, manga],
            catalog: store
        ))
        #expect(scoped.targets.isEmpty)
        #expect(scoped.localMatches(query: "Saga") == [comicsSeries.id, volumeOnlyComics.id])

        let widened = try #require(try LibrarySearchLookup(
            scope: .all,
            sources: [komga],
            libraries: [],
            opdsLibraries: [comics, manga],
            catalog: store
        ))
        #expect(widened.localMatches(query: "Saga") == [
            comicsSeries.id,
            volumeOnlyComics.id,
            mangaSeries.id,
            volumeOnlyManga.id,
        ])

        let missing = try LibrarySearchLookup(
            scope: .opdsLibrary(sourceID: komga.id, libraryID: "komga:opds-lib:missing"),
            sources: [komga],
            libraries: [],
            opdsLibraries: [comics, manga],
            catalog: store
        )
        #expect(missing == nil)

        let other = Source(id: "other", kind: .opds, name: "Other OPDS")
        try store.upsertSources([other])
        let mismatchedSource = try LibrarySearchLookup(
            scope: .opdsLibrary(sourceID: other.id, libraryID: comics.id),
            sources: [komga, other],
            libraries: [],
            opdsLibraries: [comics, manga],
            catalog: store
        )
        #expect(mismatchedSource == nil)
    }

    // MARK: - OPDS servers

    @Test(.timeLimit(.minutes(1)))
    func serverHitsFollowTheDevicesOwn() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        let task = servers.run(search, request)
        await servers.waitUntilAsked(request.query)
        let own = ["stump:series:tide", "komga:series:garden"]
        #expect(search.presentation(for: request).items.map(\.id) == own)
        #expect(search.presentation(for: request).serverHits.isEmpty)
        #expect(search.presentation(for: request).isSearching)

        await servers.answer("moon", from: "stump", with: Self.answer(Self.series("Moonstone")))
        try await eventually("The first server's hit does not come") {
            search.presentation(for: request).serverHits.map(\.id) == ["stump:series:moonstone"]
        }
        #expect(search.presentation(for: request).items.map(\.id) == own)

        await servers.answer("moon", from: "komga", with: Self.answer(
            Self.series("Moonrise"), Self.series("Moon Garden", id: "garden"), Self.book("Moon Atlas", id: "atlas")
        ))
        await task.value
        let result = search.presentation(for: request)
        #expect(result.items.map(\.id) == own)
        #expect(result.serverHits.map(\.title) == ["Moonrise", "Moon Atlas", "Moonstone"])
        #expect(result.serverHits.map(\.sourceID) == ["komga", "komga", "stump"])
        #expect(result.serverHits.map(\.author) == [nil, "Ada Finch", nil])
        #expect(result.serverHits.map(\.coverURL?.lastPathComponent) == ["series.jpg", "book.jpg", "series.jpg"])
        #expect(!result.isSearching)
        #expect(!result.isIncomplete)
        #expect(!result.hasUncachedMatches)
    }

    /// In the catalog the series that only its server finds comes before every hit of the device.
    @Test func aSavedServerHitMovesNoneOfTheDevicesOwn() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, request, answers: ["komga": Self.answer(Self.series("Evening Ferry", id: "ferry"))])
        #expect(search.presentation(for: request).items.map(\.id)
            == ["stump:series:tide", "komga:series:garden", "komga:series:ferry"])
    }

    @Test(arguments: [
        (answer(series("Renamed", id: "ferry")), "komga:series:ferry"),
        (answer(series("  EVENING ferry\n")), "komga:series:ferry"),
        (answer(series("Evening Ferry", id: "another")), "komga:series:ferry"),
        (answer(book("Renamed", id: "kept")), "komga:series:ferry"),
        (answer(book("Renamed", id: "solo")), "komga:standalone:solo"),
        (answer(series("Evening Ferry", id: "ferry"), book("Volume 9", id: "kept", in: .init(name: "Evening Ferry"))), "komga:series:ferry"),
    ])
    func savedHitShowsOnce(answer: OPDSSearchAnswer, savedID: String) async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        // The device finds the garden alone, so the other series is there because the server found it.
        for (query, own) in [("moon garden", ["komga:series:garden"]), ("zz", [])] {
            let request = LibrarySearch.Request(query: query, scope: .all, dataVersion: 0)
            await servers.run(search, request, answers: ["komga": answer])
            #expect(search.presentation(for: request).items.map(\.id) == own + [savedID])
            #expect(search.presentation(for: request).serverHits.isEmpty)
            #expect(!search.presentation(for: request).hasUncachedMatches)
        }
    }

    /// The device has volume 9 of the series, which the server names by its ID or only by its title. A refresh raises
    /// `membershipVersion` too, and the opening of a book does not.
    @Test(arguments: [
        OPDSSeriesInfo(name: "Renamed", identifier: "ferry"), OPDSSeriesInfo(name: "evening FERRY "),
    ], [0, 1])
    func aNewBookOfASavedSeriesHasAHitUntilItIsSaved(series: OPDSSeriesInfo, membershipVersion: Int) async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let new = Self.book("Volume 12", id: "twelve", in: series)
        let alone = LibrarySearch.Request(query: "zz", scope: .all, dataVersion: 0)
        await servers.run(search, alone, answers: ["komga": Self.answer(new)])
        #expect(search.presentation(for: alone).items.isEmpty)
        #expect(search.presentation(for: alone).serverHits.map(\.title) == ["Volume 12"])

        let answers = ["komga": Self.answer(
            Self.series("Evening Ferry", id: "ferry"), Self.book("Volume 9", id: "kept", in: series), new
        )]
        let ids = ["stump:series:tide", "komga:series:garden", "komga:series:ferry"]
        let before = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, before, answers: answers)
        #expect(search.presentation(for: before).items.map(\.id) == ids)
        #expect(search.presentation(for: before).serverHits.map(\.title) == ["Volume 12"])

        try servers.save("twelve", in: "komga:series:ferry")
        let after = LibrarySearch.Request(
            query: "moon", scope: .all, dataVersion: 1, membershipVersion: membershipVersion
        )
        await servers.run(search, after, answers: answers)
        #expect(search.presentation(for: after).items.map(\.id) == ids)
        #expect(search.presentation(for: after).serverHits.isEmpty)
    }

    @Test func aSavedBookStandsForNoSeriesOfItsTitle() throws {
        let lookup = try #require(try OPDSServers().lookup(.all))
        let placed = lookup.place(Self.answer(Self.series("Solo", id: "all-of-solo")), sourceID: "komga")
        #expect(placed.savedIDs.isEmpty)
        #expect(placed.unsaved.map(\.id) == ["komga:series:all-of-solo"])
    }

    @Test(arguments: [
        answer(book("Volume 1", id: "one", in: .init(name: "Renamed", identifier: "rise")), series("Moonrise", id: "rise")),
        answer(series("Moonrise", id: "rise"), book("Volume 1", id: "one", in: .init(name: " MOONRISE"))),
        // Saved a moment ago, so the lookup does not have the series yet.
        answer(series("Moonrise", id: "rise"), book("Volume 1", id: "one"), saved: ["one": "komga:series:rise"]),
    ])
    func bookGivesWayToItsSeries(answer: OPDSSearchAnswer) throws {
        let lookup = try #require(try OPDSServers().lookup(.all))
        let placed = lookup.place(answer, sourceID: "komga")
        #expect(placed.savedIDs.isEmpty)
        #expect(placed.unsaved.map(\.id) == ["komga:series:rise"])
    }

    /// The app reads an EPUB from its file, and a comic only page by page.
    @Test func aBookThatCannotBeReadFromTheServerIsNoHit() throws {
        let lookup = try #require(try OPDSServers().lookup(.all))
        let comic = Self.file("application/vnd.comicbook+zip")
        let placed = lookup.place(Self.answer(
            Self.book("Moon Atlas", id: "atlas", links: [comic]),
            Self.book("Moon Maps", id: "maps", links: [comic, Self.manifest]),
            Self.book("Moon Novel", id: "novel", links: [Self.file("application/epub+zip")]),
            Self.book("Solo", id: "solo", links: [comic]),
            saved: ["solo": "komga:standalone:solo"]
        ), sourceID: "komga")
        #expect(placed.unsaved.map(\.title) == ["Moon Maps", "Moon Novel"])
        // The library has this one, and can show what it has.
        #expect(placed.savedIDs == ["komga:standalone:solo"])
    }

    @Test func aHitHasOneIDInEveryAnswerAndNoOtherHasIt() throws {
        let lookup = try #require(try OPDSServers().lookup(.all))
        let rise = Self.series("Moonrise")
        let atlas = Self.book("Moon Atlas", id: "atlas", in: .init(name: "Untitled List", identifier: "untitled"))
        let first = lookup.place(
            Self.answer(rise, atlas, Self.series(" moonrise "), Self.series(nil, id: "untitled"), Self.series(" ", id: "blank"), atlas),
            sourceID: "komga"
        ).unsaved
        #expect(first.map(\.content) == [rise, atlas])
        let second = lookup.place(Self.answer(atlas, rise), sourceID: "komga").unsaved
        #expect(second.map(\.id) == first.map(\.id).reversed())
        let other = lookup.place(Self.answer(rise, atlas), sourceID: "stump").unsaved
        #expect(Set((first + other).map(\.id)).count == 4)
    }

    @Test(arguments: [
        ("Volume 12", " Moon Tide ", "Moon Tide"), ("Moon Tide 12", "Moon Tide", nil), ("MOON TIDE 12", " Moon Tide", nil),
        ("Volume 12", nil, nil), ("Volume 12", " ", nil),
    ] as [(String, String?, String?)])
    func aBookNamesItsSeriesUnlessItsTitleDoes(title: String, series: String?, shown: String?) throws {
        let lookup = try #require(try OPDSServers().lookup(.all))
        let book = Self.book(title, id: "twelve", in: series.map { .init(name: $0) })
        let hit = try #require(lookup.place(Self.answer(book), sourceID: "komga").unsaved.first)
        #expect(hit.seriesName == shown)
    }

    @Test func oneLibraryAsksNoServer() throws {
        let servers = try OPDSServers()
        let library = CoreModels.OPDSLibrary(sourceID: "komga", remoteKey: "comics", name: "Comics", sortOrder: 0)
        func targets(_ scope: LibraryScope) throws -> [String]? {
            try LibrarySearchLookup(
                scope: scope, sources: servers.sources, libraries: [], opdsLibraries: [library], catalog: servers.store
            )?.opdsTargets
        }
        #expect(try targets(.opdsLibrary(sourceID: "komga", libraryID: library.id)) == [])
        #expect(try targets(.source(sourceID: "komga")) == ["komga"])
        #expect(try targets(.all) == ["komga", "stump"])

        let fixture = try Fixture()
        #expect(try fixture.lookup(fixture.narrowed)?.opdsTargets == [])
        #expect(try fixture.lookup(.source(sourceID: "first"))?.opdsTargets == [])
        #expect(try fixture.lookup(.all)?.opdsTargets == ["opds"])
    }

    @Test(.timeLimit(.minutes(1)))
    func sourceWithOnlyServerHitsHasARow() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "zeppelin", scope: .all, dataVersion: 0)
        let task = servers.run(search, request)
        await servers.answer("zeppelin", from: "stump", with: Self.answer(Self.series("Zeppelin")))
        // The other server is still asked.
        try await eventually("The hit does not come") { search.presentation(for: request).hasResults }
        #expect(!search.presentation(for: request).isBlank)
        await servers.answer("zeppelin", from: "komga", with: nil)
        await task.value

        var result = search.presentation(for: request)
        let rows = try #require(result.sourceRows(scope: .all, sources: servers.sources))
        #expect(rows.map(\.id) == ["stump"])
        #expect(rows.first?.items.isEmpty == true)
        #expect(rows.first?.serverHits.map(\.title) == ["Zeppelin"])
        #expect(rows.first?.query == "zeppelin")
        #expect(result.emptyState() == nil)
        // A Taiyaku server can have matches that need a refresh at the same time.
        result.hasUncachedMatches = true
        #expect(result.showsInlineRefresh)
        #expect(result.emptyState() == nil)
    }

    /// For the second query the device has a hit of the first server and none of the second.
    @Test(.timeLimit(.minutes(1)))
    func serverHitsStandWhileTypingOn() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, before, answers: [
            "komga": Self.answer(Self.series("Moonrise"), Self.series("Evening Ferry", id: "ferry")),
            "stump": Self.answer(Self.series("Moonstone")),
        ])
        let next = LibrarySearch.Request(query: "moon g", scope: .all, dataVersion: 0)
        let task = servers.run(search, next)
        await servers.waitUntilAsked(next.query)
        let pending = search.presentation(for: next)
        #expect(pending.query == "moon g")
        #expect(pending.serverHits.map(\.id) == ["komga:series:moonrise", "stump:series:moonstone"])
        #expect(pending.items.map(\.id) == ["komga:series:garden", "komga:series:ferry", "stump:series:tide"])
        #expect(pending.heldQueries == ["stump": "moon"])

        await servers.answer("moon g", from: "komga", with: Self.answer(Self.series("Moon Gate")))
        try await eventually("The hits of a server that has answered stay") {
            search.presentation(for: next).serverHits.map(\.id) == ["komga:series:moon gate", "stump:series:moonstone"]
        }
        #expect(search.presentation(for: next).items.map(\.id) == ["komga:series:garden", "stump:series:tide"])
        #expect(search.presentation(for: next).heldQueries == ["stump": "moon"])

        await servers.answer("moon g", from: "stump", with: nil)
        await task.value
        let result = search.presentation(for: next)
        #expect(result.serverHits.map(\.id) == ["komga:series:moon gate"])
        #expect(result.items.map(\.id) == ["komga:series:garden"])
        #expect(result.heldQueries.isEmpty)
    }

    /// The device finds something for each of these too, so a page of it shows while the servers are still asked.
    @Test(.timeLimit(.minutes(1)), arguments: [
        LibrarySearch.Request(query: "evening", scope: .all, dataVersion: 0),
        LibrarySearch.Request(query: "moon g", scope: .source(sourceID: "komga"), dataVersion: 0),
        LibrarySearch.Request(query: "moon g", scope: .all, dataVersion: 1, membershipVersion: 1),
        LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0, sourceVersion: 1),
    ])
    func serverHitsGoAtOnceForAnotherSearch(next: LibrarySearch.Request) async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, before, answers: ["komga": Self.answer(Self.series("Moonrise"))])
        #expect(search.presentation(for: before).serverHits.count == 1)
        let task = servers.run(search, next)
        await servers.waitUntilAsked(next.query, sourceIDs: next.scope == .all ? ["komga", "stump"] : ["komga"])
        #expect(!search.presentation(for: next).items.isEmpty)
        #expect(search.presentation(for: next).serverHits.isEmpty)
        task.cancel()
        await servers.answer(next.query, from: "komga", with: nil)
        if next.scope == .all { await servers.answer(next.query, from: "stump", with: nil) }
        await task.value
    }

    /// Of these queries the device finds nothing.
    @Test(.timeLimit(.minutes(1)))
    func aPageOfServerHitsAloneStandsUntilItsServerHasAnswered() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "zep", scope: .all, dataVersion: 0)
        await servers.run(search, before, answers: ["komga": Self.answer(Self.series("Zeppelin"))])
        let next = LibrarySearch.Request(query: "zepp", scope: .all, dataVersion: 0)
        let task = servers.run(search, next)
        await servers.waitUntilAsked(next.query)
        #expect(search.presentation(for: next).serverHits.map(\.title) == ["Zeppelin"])
        #expect(search.presentation(for: next).query == "zep")
        #expect(search.presentation(for: next).isSearching)
        await servers.answer("zepp", from: "stump", with: Self.answer())
        try await eventually("The answer is not in") { search.presentation(for: next).query == "zepp" }
        #expect(search.presentation(for: next).serverHits.map(\.title) == ["Zeppelin"])
        #expect(search.presentation(for: next).heldQueries == ["komga": "zep"])
        await servers.fail("zepp", from: "komga", with: URLError(.timedOut))
        await task.value
        #expect(!search.presentation(for: next).hasResults)
        #expect(search.presentation(for: next).emptyState() == .searchUnavailable(query: "zepp"))
    }

    @Test(.timeLimit(.minutes(1)))
    func lateAnswerChangesNothing() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let first = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, first, answers: ["komga": Self.answer(Self.series("Moonrise"))])
        let slow = LibrarySearch.Request(query: "moon g", scope: .all, dataVersion: 0)
        let slowTask = servers.run(search, slow)
        await servers.waitUntilAsked(slow.query)
        let next = LibrarySearch.Request(query: "moon ga", scope: .all, dataVersion: 0)
        let task = servers.run(search, next)
        await servers.waitUntilAsked(next.query)

        await servers.answer("moon g", from: "komga", with: Self.answer(Self.series("Moon Gate"), Self.series("Evening Ferry", id: "ferry")))
        await servers.answer("moon g", from: "stump", with: Self.answer())
        await slowTask.value
        let pending = search.presentation(for: next)
        #expect(pending.query == "moon ga")
        #expect(pending.isSearching)
        #expect(pending.serverHits.map(\.id) == ["komga:series:moonrise"])
        #expect(pending.items.map(\.id) == ["komga:series:garden", "stump:series:tide"])

        await servers.answer("moon ga", from: "komga", with: Self.answer(Self.series("Moon Gallery")))
        await servers.answer("moon ga", from: "stump", with: nil)
        await task.value
        #expect(search.presentation(for: next).serverHits.map(\.title) == ["Moon Gallery"])
    }

    @Test(arguments: [true, false])
    func failureKeepsTheDevicesHits(fails: Bool) async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await search.run(request, load: { try servers.lookup(.all) }, fetch: { _, _ in nil }, fetchOPDS: { sourceID, _ in
            if sourceID == "stump" { return Self.answer(Self.series("Moonstone")) }
            if fails { throw URLError(.notConnectedToInternet) }
            return nil
        })
        let result = search.presentation(for: request)
        #expect(result.items.map(\.id) == ["stump:series:tide", "komga:series:garden"])
        #expect(result.serverHits.map(\.title) == ["Moonstone"])
        #expect(result.isIncomplete == fails)
        #expect(!result.hasUncachedMatches)
        #expect(!result.isSearching)
    }

    /// As for a Taiyaku server: what it found stands while it cannot be reached, and goes when it refuses.
    @Test(.timeLimit(.minutes(1)), arguments: [
        (URLError(.timedOut) as any Error & Sendable, true),
        (OPDSError.unauthorized as any Error & Sendable, false),
        (OPDSError.httpStatus(403, "Forbidden") as any Error & Sendable, false),
    ])
    func aFailedRepeatKeepsTheServersHitsUnlessItRefuses(error: any Error & Sendable, keeps: Bool) async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, request, answers: [
            "komga": Self.answer(Self.series("Moonrise"), Self.series("Evening Ferry", id: "ferry")),
        ])
        let repeated = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 1, membershipVersion: 1)
        let task = servers.run(search, repeated)
        await servers.waitUntilAsked(repeated.query)
        #expect(search.presentation(for: repeated).serverHits.map(\.title) == ["Moonrise"])
        await servers.answer("moon", from: "stump", with: nil)
        await servers.fail("moon", from: "komga", with: error)
        await task.value
        let result = search.presentation(for: repeated)
        #expect(result.isIncomplete)
        #expect(result.serverHits.map(\.title) == (keeps ? ["Moonrise"] : []))
        #expect(result.items.map(\.id)
            == ["stump:series:tide", "komga:series:garden"] + (keeps ? ["komga:series:ferry"] : []))
    }

    /// One hit is a book that does not name its series, as over OPDS 1.2. A refresh raises `membershipVersion` too, and
    /// the opening of a book does not.
    @Test(.timeLimit(.minutes(1)), arguments: [("moon g", 0), ("moon", 1)], [false, true])
    func savedMeanwhileLosesItsCloud(next: (query: String, membershipVersion: Int), thenFails: Bool) async throws {
        let query = next.query
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let found = Self.answer(Self.series("Moonrise", id: "rise"), Self.book("Volume 1", id: "one"))
        let before = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, before, answers: ["komga": found])
        #expect(search.presentation(for: before).serverHits.map(\.title) == ["Moonrise", "Volume 1"])

        try servers.saveMore()
        let refreshed = LibrarySearch.Request(
            query: query, scope: .all, dataVersion: 1, membershipVersion: next.membershipVersion
        )
        let task = servers.run(search, refreshed)
        await servers.waitUntilAsked(query)
        let own: Set = ["komga:series:garden", "stump:series:tide"]
        let saved = own.union(["komga:series:rise", "komga:series:harbor"])
        #expect(search.presentation(for: refreshed).query == query)
        #expect(search.presentation(for: refreshed).serverHits.isEmpty)
        #expect(Set(search.presentation(for: refreshed).items.map(\.id)) == saved)
        #expect(search.presentation(for: refreshed).items.count == saved.count)

        await servers.answer(query, from: "stump", with: Self.answer(Self.series("Full Moon Tide", id: "tide")))
        if thenFails {
            await servers.fail(query, from: "komga", with: URLError(.timedOut))
        } else {
            await servers.answer(query, from: "komga", with: found)
        }
        await task.value
        #expect(search.presentation(for: refreshed).serverHits.isEmpty)
        // What the server found for another query goes when it fails for this one.
        #expect(Set(search.presentation(for: refreshed).items.map(\.id)) == (thenFails && query != "moon" ? own : saved))
    }

    /// Only the look-up of the book tells that the device has it, and no server answers again.
    @Test(.timeLimit(.minutes(1)))
    func aLookUpOfTheSavedBooksThatFailedIsMadeAgain() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, before, answers: ["komga": Self.answer(Self.book("Volume 1", id: "one"))])
        try servers.saveMore()

        let refreshed = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 1)
        for isReadable in [false, true] {
            try await servers.database.dbQueue.write { db in
                try db.execute(sql: isReadable
                    ? "ALTER TABLE unreadable RENAME TO editions" : "ALTER TABLE editions RENAME TO unreadable")
            }
            await search.run(refreshed, load: { try servers.lookup(.all) }, fetch: { _, _ in nil }, fetchOPDS: { _, _ in
                throw URLError(.timedOut)
            })
            let result = search.presentation(for: refreshed)
            #expect(result.serverHits.map(\.title) == (isReadable ? [] : ["Volume 1"]))
            #expect(result.items.contains { $0.id == "komga:series:harbor" } == isReadable)
        }
    }

    /// A first read of the library reloads it with each batch that it saves, and a refresh when it ends. The same search
    /// runs again when someone comes back to the page.
    @Test func aReloadAsksOnlyTheServersThatHaveNotAnswered() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let answers = ["komga": Self.answer(Self.series("Moonrise")), "stump": Self.answer(Self.series("Moonstone"))]
        func asked(dataVersion: Int, membershipVersion: Int = 0, failing: String? = nil) async -> [String] {
            let request = LibrarySearch.Request(
                query: "moon", scope: .all, dataVersion: dataVersion, membershipVersion: membershipVersion
            )
            let asked = AskedServers()
            await search.run(request, load: { try servers.lookup(.all) }, fetch: { _, _ in nil }, fetchOPDS: { sourceID, _ in
                // What the servers have found stands while they are asked again.
                let standing = await search.presentation(for: request).serverHits.map(\.title)
                #expect(standing == (dataVersion == 0 ? [] : dataVersion == 1 ? ["Moonrise"] : ["Moonrise", "Moonstone"]))
                await asked.note(sourceID)
                if sourceID == failing { throw URLError(.timedOut) }
                return answers[sourceID]
            })
            #expect(search.presentation(for: request).isIncomplete == (failing != nil))
            #expect(!search.presentation(for: request).isSearching)
            // One that fails for the first time has no hits, and one that fails later keeps them.
            let titles = search.presentation(for: request).serverHits.map(\.title)
            #expect(titles == (dataVersion == 0 ? ["Moonrise"] : ["Moonrise", "Moonstone"]))
            return await asked.sourceIDs.sorted()
        }
        #expect(await asked(dataVersion: 0, failing: "stump") == ["komga", "stump"])
        #expect(await asked(dataVersion: 1) == ["stump"])
        #expect(await asked(dataVersion: 2) == [])
        #expect(await asked(dataVersion: 3, membershipVersion: 1, failing: "komga") == ["komga", "stump"])
        #expect(await asked(dataVersion: 4, membershipVersion: 1) == ["komga"])
        #expect(await asked(dataVersion: 5, membershipVersion: 1) == [])
        #expect(await asked(dataVersion: 5, membershipVersion: 1) == ["komga", "stump"])
    }

    /// The device finds nothing of the second server for the next query, so its row is the one from before.
    @Test(.timeLimit(.minutes(1)))
    func aHitSavedMeanwhileStaysInARowThatStands() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, before, answers: ["stump": Self.answer(Self.series("Moonstone", id: "stone"))])
        #expect(search.presentation(for: before).serverHits.map(\.title) == ["Moonstone"])

        try servers.store.upsertCatalog(sourceID: "stump", series: [
            Series(id: "stump:series:stone", sourceID: "stump", title: "Moonstone"),
        ], volumes: [], pruneMissing: false)
        let next = LibrarySearch.Request(query: "moon g", scope: .all, dataVersion: 1)
        let task = servers.run(search, next)
        await servers.waitUntilAsked(next.query)
        let pending = search.presentation(for: next)
        #expect(pending.items.map(\.id) == ["komga:series:garden", "stump:series:tide", "stump:series:stone"])
        #expect(pending.serverHits.isEmpty)
        #expect(pending.heldQueries == ["stump": "moon"])
        await servers.answer("moon g", from: "komga", with: nil)
        await servers.answer("moon g", from: "stump", with: nil)
        await task.value
        #expect(search.presentation(for: next).items.map(\.id) == ["komga:series:garden"])
    }

    /// The lookup of the first run does not have the series, so the book would be nowhere without its cloud.
    @Test(.timeLimit(.minutes(1)))
    func aBookSavedWhileItsServerIsAskedStaysUntilTheNextRun() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        let task = servers.run(search, request)
        await servers.waitUntilAsked(request.query)
        try servers.saveMore()
        let found = Self.answer(Self.book("Volume 1", id: "one"))
        await servers.answer("moon", from: "komga", with: found)
        await servers.answer("moon", from: "stump", with: nil)
        await task.value
        #expect(search.presentation(for: request).serverHits.map(\.title) == ["Volume 1"])

        let next = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 1)
        await servers.run(search, next, answers: ["komga": found])
        #expect(search.presentation(for: next).serverHits.isEmpty)
        #expect(search.presentation(for: next).items.contains { $0.id == "komga:series:harbor" })
    }

    /// Of these queries the device finds nothing, and both servers do.
    @Test(.timeLimit(.minutes(1)))
    func hitsGoWhenTheirOwnServerFindsNothingMore() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "zep", scope: .all, dataVersion: 0)
        await servers.run(search, before, answers: [
            "komga": Self.answer(Self.series("Zeppelin")), "stump": Self.answer(Self.series("Zephyr")),
        ])
        let next = LibrarySearch.Request(query: "zepp", scope: .all, dataVersion: 0)
        let task = servers.run(search, next)
        await servers.waitUntilAsked(next.query)
        #expect(search.presentation(for: next).serverHits.map(\.title) == ["Zeppelin", "Zephyr"])
        await servers.answer("zepp", from: "stump", with: Self.answer())
        try await eventually("The hit of a server that found nothing more stays") {
            search.presentation(for: next).serverHits.map(\.title) == ["Zeppelin"]
        }
        #expect(search.presentation(for: next).heldQueries == ["komga": "zep"])
        #expect(search.presentation(for: next).isSearching)
        await servers.answer("zepp", from: "komga", with: Self.answer(Self.series("Zeppelin")))
        await task.value
        #expect(search.presentation(for: next).serverHits.map(\.title) == ["Zeppelin"])
    }

    /// Each query continues the one before, and no server answers but the first time.
    @Test(.timeLimit(.minutes(1)))
    func serverHitsDoNotDriftToAQueryThatHasNothingToDoWithTheirs() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let first = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, first, answers: ["komga": Self.answer(Self.series("Moonrise"))])
        for (query, titles) in [("mo", ["Moonrise"]), ("mi", ["Moonrise"]), ("mist", [])] {
            let request = LibrarySearch.Request(query: query, scope: .all, dataVersion: 0)
            let task = servers.run(search, request)
            await servers.waitUntilAsked(query)
            #expect(search.presentation(for: request).serverHits.map(\.title) == titles, "\(query)")
            #expect(search.presentation(for: request).isSearching)
            task.cancel()
            await servers.answer(query, from: "komga", with: nil)
            await servers.answer(query, from: "stump", with: nil)
            await task.value
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func matchesThatNeedARefreshAndServerHitsStayIndependent(opdsAnswersFirst: Bool) async throws {
        let fixture = try Fixture()
        let search = LibrarySearch(debounce: .zero)
        let request = LibrarySearch.Request(query: "zz", scope: .all, dataVersion: 0)
        let taiyaku = SuspendedResponse()
        let opds = HeldAnswers()
        let task = Task {
            await search.run(request, load: { try fixture.lookup(.all) }, fetch: { target, _ in
                target.sourceID == "first" ? await taiyaku.wait() : TaiyakuLibraryGridDTO(series: [], unfiled: [])
            }, fetchOPDS: {
                try await opds.wait(sourceID: $0, query: $1).get()
            })
        }
        await taiyaku.waitUntilRequested()
        await opds.waitUntilAsked(sourceID: "opds", query: "zz")
        // The device does not have the second one.
        let grid = TaiyakuLibraryGridDTO(series: [Self.hit(1), Self.hit(999)], unfiled: [])
        let answer = Self.answer(Self.series("Zeppelin"))
        if opdsAnswersFirst {
            await opds.finish(sourceID: "opds", query: "zz", with: .success(answer))
            try await eventually("The hit of the OPDS server does not come") {
                search.presentation(for: request).serverHits.map(\.title) == ["Zeppelin"]
            }
            #expect(search.presentation(for: request).items.isEmpty)
            #expect(!search.presentation(for: request).hasUncachedMatches)
            await taiyaku.finish(with: grid)
        } else {
            await taiyaku.finish(with: grid)
            try await eventually("The hit of the Taiyaku server does not come") {
                search.presentation(for: request).items.map(\.id) == ["first:series:1"]
            }
            #expect(search.presentation(for: request).serverHits.isEmpty)
            await opds.finish(sourceID: "opds", query: "zz", with: .success(answer))
        }
        await task.value
        let result = search.presentation(for: request)
        #expect(result.items.map(\.id) == ["first:series:1"])
        #expect(result.serverHits.map(\.title) == ["Zeppelin"])
        #expect(result.hasUncachedMatches)
        #expect(!result.isIncomplete)
        #expect(result.sourceRows(scope: .all, sources: fixture.sources)?.map(\.id) == ["first", "opds"])
    }

    /// The hits shown for the second query are still those of the first.
    @Test(.timeLimit(.minutes(1)))
    func hitsOfTheQueryBeforeDoNotOutliveAChangeOfTheLibrary() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let before = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, before, answers: ["komga": Self.answer(Self.series("Moonrise"))])
        let next = LibrarySearch.Request(query: "moon g", scope: .all, dataVersion: 0)
        let task = servers.run(search, next)
        await servers.waitUntilAsked(next.query)
        #expect(search.presentation(for: next).serverHits.map(\.title) == ["Moonrise"])
        task.cancel()
        await servers.answer("moon g", from: "komga", with: nil)
        await servers.answer("moon g", from: "stump", with: nil)
        await task.value

        let changed = LibrarySearch.Request(query: "moon g", scope: .all, dataVersion: 1, membershipVersion: 1)
        let changedTask = servers.run(search, changed)
        await servers.waitUntilAsked(changed.query)
        #expect(search.presentation(for: changed).items.map(\.id) == ["komga:series:garden"])
        #expect(search.presentation(for: changed).serverHits.isEmpty)
        await servers.answer("moon g", from: "komga", with: nil)
        await servers.answer("moon g", from: "stump", with: nil)
        await changedTask.value
    }

    @Test(.timeLimit(.minutes(1)))
    func goingBackKeepsTheHitsOfOPDSServers() async throws {
        let servers = try OPDSServers()
        let search = LibrarySearch(debounce: .zero)
        let first = LibrarySearch.Request(query: "moon", scope: .all, dataVersion: 0)
        await servers.run(search, first, answers: ["komga": Self.answer(Self.series("Moonrise"))])
        await servers.run(search, .init(query: "evening", scope: .all, dataVersion: 0), answers: [:])
        #expect(search.presentation(for: first).serverHits.map(\.title) == ["Moonrise"])
        await search.run(first, load: { try servers.lookup(.all) }, fetch: { _, _ in nil }, fetchOPDS: { _, _ in
            Issue.record("The server is asked again")
            return nil
        })
        #expect(search.presentation(for: first).serverHits.map(\.title) == ["Moonrise"])

        // They stand for the next query as well.
        let next = LibrarySearch.Request(query: "moon g", scope: .all, dataVersion: 0)
        let task = servers.run(search, next)
        await servers.waitUntilAsked(next.query)
        #expect(search.presentation(for: next).serverHits.map(\.title) == ["Moonrise"])
        await servers.answer("moon g", from: "komga", with: nil)
        await servers.answer("moon g", from: "stump", with: nil)
        await task.value
    }

    nonisolated private static func answer(_ hits: OPDSSearchHit..., saved: [String: String] = [:]) -> OPDSSearchAnswer {
        OPDSSearchAnswer(hits: hits, savedSeriesIDs: saved)
    }

    nonisolated private static func series(_ title: String?, id: String? = nil) -> OPDSSearchHit {
        .series(OPDSLink(
            href: URL(string: "https://example.test/series/1")!, title: title,
            coverURL: URL(string: "https://example.test/series.jpg"), identifier: id
        ))
    }

    nonisolated private static func book(
        _ title: String, id: String, in series: OPDSSeriesInfo? = nil, links: [OPDSLink] = [manifest]
    ) -> OPDSSearchHit {
        .book(OPDSPublication(
            id: id, title: title, authors: ["Ada Finch"], series: series, links: links,
            images: [OPDSLink(href: URL(string: "https://example.test/book.jpg")!)]
        ))
    }

    nonisolated private static let manifest = OPDSLink(
        href: URL(string: "https://example.test/manifest")!, type: "application/divina+json", rels: ["self"]
    )

    nonisolated private static func file(_ type: String) -> OPDSLink {
        OPDSLink(href: URL(string: "https://example.test/file")!, type: type, rels: ["http://opds-spec.org/acquisition"])
    }

    /// Two OPDS servers with some of their series on the device. The catalog goes by title: the ferry comes
    /// first, then the tide.
    private struct OPDSServers: Sendable {
        let database: DatabaseManager
        let store: CatalogStore
        let sources = [Source(id: "komga", kind: .opds, name: "Komga"), Source(id: "stump", kind: .opds, name: "Stump")]
        private let held = HeldAnswers()

        init() throws {
            database = try DatabaseManager.inMemory()
            store = CatalogStore(database: database)
            try store.upsertSources(sources)
            try store.upsertCatalog(sourceID: "komga", series: [
                Series(id: "komga:series:garden", sourceID: "komga", title: "Moon Garden"),
                Series(id: "komga:series:ferry", sourceID: "komga", title: "Evening Ferry"),
                Series(id: "komga:standalone:solo", sourceID: "komga", title: "Solo",
                       itemKind: .book, standaloneVolumeID: "komga:vol:solo"),
            ], volumes: [
                Volume(id: "komga:vol:kept", sourceID: "komga", seriesID: "komga:series:ferry", title: "Volume 9"),
                Volume(id: "komga:vol:solo", sourceID: "komga", seriesID: "komga:standalone:solo", title: "Solo"),
            ], editions: [Self.edition(of: "komga:vol:kept"), Self.edition(of: "komga:vol:solo")])
            try store.upsertCatalog(sourceID: "stump", series: [
                Series(id: "stump:series:tide", sourceID: "stump", title: "Full Moon Tide"),
            ], volumes: [])
        }

        /// As the crawl stores it, because a book is found by the ID of its default edition.
        private static func edition(of volumeID: String) -> Edition {
            Edition(id: "\(volumeID):default", key: "default", label: "Default", pageCount: 0, isDefault: true, volumeID: volumeID)
        }

        /// Saves the series Moonrise, and one with the book "one", whose titles have nothing in common.
        func saveMore() throws {
            try store.upsertCatalog(sourceID: "komga", series: [
                Series(id: "komga:series:rise", sourceID: "komga", title: "Moonrise"),
                Series(id: "komga:series:harbor", sourceID: "komga", title: "Quiet Harbor"),
            ], volumes: [
                Volume(id: "komga:vol:one", sourceID: "komga", seriesID: "komga:series:harbor", title: "Volume 1"),
            ], editions: [Self.edition(of: "komga:vol:one")], pruneMissing: false)
        }

        func save(_ book: String, in seriesID: String) throws {
            let volume = Volume(id: "komga:vol:\(book)", sourceID: "komga", seriesID: seriesID, title: "Volume")
            try store.upsertCatalog(
                sourceID: "komga", series: [], volumes: [volume], editions: [Self.edition(of: volume.id)], pruneMissing: false
            )
        }

        func lookup(_ scope: LibraryScope) throws -> LibrarySearchLookup? {
            try LibrarySearchLookup(scope: scope, sources: sources, libraries: [], catalog: store)
        }

        /// The answer as the app gives it to the search, with the series of the books that are saved by then.
        private func withSavedSeries(_ answer: OPDSSearchAnswer?, sourceID: String) async throws -> OPDSSearchAnswer? {
            guard let answer else { return nil }
            return try await OPDSSearchAnswer(hits: answer.hits, sourceID: sourceID, catalog: store)
        }

        /// A search with servers that answer at once. One that is not in `answers` has no search.
        @MainActor
        func run(_ search: LibrarySearch, _ request: LibrarySearch.Request, answers: [String: OPDSSearchAnswer]) async {
            await search.run(request, load: { try lookup(request.scope) }, fetch: { _, _ in nil }, fetchOPDS: { sourceID, _ in
                try await withSavedSeries(answers[sourceID], sourceID: sourceID)
            })
        }

        /// A search whose servers answer when the test says so.
        @MainActor
        func run(_ search: LibrarySearch, _ request: LibrarySearch.Request) -> Task<Void, Never> {
            Task {
                await search.run(request, load: { try lookup(request.scope) }, fetch: { _, _ in nil }, fetchOPDS: {
                    try await withSavedSeries(held.wait(sourceID: $0, query: $1).get(), sourceID: $0)
                })
            }
        }

        func waitUntilAsked(_ query: String, sourceIDs: [String] = ["komga", "stump"]) async {
            for sourceID in sourceIDs {
                await held.waitUntilAsked(sourceID: sourceID, query: query)
            }
        }

        func answer(_ query: String, from sourceID: String, with answer: OPDSSearchAnswer?) async {
            await held.finish(sourceID: sourceID, query: query, with: .success(answer))
        }

        func fail(_ query: String, from sourceID: String, with error: any Error) async {
            await held.finish(sourceID: sourceID, query: query, with: .failure(error))
        }
    }

    nonisolated private static let unfiled = TaiyakuWorkCardDTO(
        id: 1, slug: "one-shot", title: "Server title", aligned: false, pages: 1, opens: "jp", unread: true, editions: []
    )

    private struct Fixture: Sendable {
        let store: CatalogStore
        let sources = [
            Source(id: "first", kind: .taiyaku, name: "First"),
            Source(id: "second", kind: .taiyaku, name: "Second"),
            Source(id: "local", kind: .local, name: "Local"),
            Source(id: "opds", kind: .opds, name: "OPDS"),
        ]
        let libraries = [
            TaiyakuLibrary(id: "first:library:7", sourceID: "first", remoteID: 7, name: "Selected"),
            TaiyakuLibrary(id: "first:library:8", sourceID: "first", remoteID: 8, name: "Sibling"),
        ]
        let groups = [
            TaiyakuLibraryGroup(id: "first:group:7", sourceID: "first", remoteID: 7, name: "Manga", position: 0),
        ]
        var narrowed: LibraryScope { .taiyakuLibrary(sourceID: "first", libraryID: "first:library:7") }

        init() throws {
            store = CatalogStore(database: try DatabaseManager.inMemory())
            try store.upsertSources(sources)
            try store.upsertCatalog(sourceID: "first", series: [
                Series(id: "first:series:1", sourceID: "first", title: "Canonical", volumeCount: 10, author: "Sibling Cover Author"),
                Series(id: "first:series:2", sourceID: "first", title: "Canonical"),
                Series(id: "first:series:3", sourceID: "first", title: "Canonical"),
                Series(id: "first:unfiled:one-shot", sourceID: "first", title: "A standalone",
                       volumeCount: 1, itemKind: .book, standaloneVolumeID: "first:work:one-shot"),
            ], volumes: [
                Volume(id: "first:work:visible", sourceID: "first", seriesID: "first:series:1", title: "Visible Volume", author: "Hidden Author"),
                Volume(id: "first:work:hidden", sourceID: "first", seriesID: "first:series:1", title: "Hidden Volume"),
            ])
            try store.upsertTaiyakuLibraries(sourceID: "first", libraries: libraries, seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: "first:library:7", seriesID: "first:series:1", sourceID: "first", volumeCount: 2),
                TaiyakuLibrarySeriesMembership(libraryID: "first:library:7", seriesID: "first:series:3", sourceID: "first", sortOrder: 1),
                TaiyakuLibrarySeriesMembership(libraryID: "first:library:7", seriesID: "first:unfiled:one-shot", sourceID: "first", volumeCount: 1, sortOrder: 2),
                TaiyakuLibrarySeriesMembership(libraryID: "first:library:8", seriesID: "first:series:1", sourceID: "first",
                                               author: "Sibling Cover Author"),
            ], volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: "first:library:7", volumeID: "first:work:visible", sourceID: "first",
                                               authorProjection: .init("Scoped Author")),
                TaiyakuLibraryVolumeMembership(libraryID: "first:library:8", volumeID: "first:work:hidden", sourceID: "first"),
            ])
            try store.upsertCatalog(sourceID: "second", series: [
                Series(id: "second:series:1", sourceID: "second", title: "Canonical"),
            ], volumes: [])
            try store.upsertCatalog(sourceID: "local", series: [
                Series(id: "local:forest", sourceID: "local", title: "Forest", author: "João"),
            ], volumes: [
                Volume(id: "local:volume", sourceID: "local", seriesID: "local:forest", title: "RIVER", author: "Alicia"),
            ])
            try store.upsertCatalog(sourceID: "opds", series: [
                Series(id: "opds:series", sourceID: "opds", title: "Ｃａｆé", author: "Élodie"),
            ], volumes: [
                Volume(id: "opds:volume", sourceID: "opds", seriesID: "opds:series", title: "Hábana", author: "Noémie"),
            ])
        }

        func lookup(_ scope: LibraryScope) throws -> LibrarySearchLookup? {
            try LibrarySearchLookup(scope: scope, sources: sources, libraries: libraries, groups: groups, catalog: store)
        }
    }
}

private actor SuspendedResponse {
    private var response: CheckedContinuation<TaiyakuLibraryGridDTO?, Never>?
    private var requested: CheckedContinuation<Void, Never>?

    func wait() async -> TaiyakuLibraryGridDTO? {
        await withCheckedContinuation {
            response = $0
            requested?.resume()
            requested = nil
        }
    }

    func waitUntilRequested() async {
        guard response == nil else { return }
        await withCheckedContinuation { requested = $0 }
    }

    func finish(with grid: TaiyakuLibraryGridDTO?) {
        response?.resume(returning: grid)
        response = nil
    }
}

private actor AskedServers {
    private(set) var sourceIDs: [String] = []

    func note(_ sourceID: String) {
        sourceIDs.append(sourceID)
    }
}

private actor HeldAnswers {
    typealias Outcome = Result<OPDSSearchAnswer?, any Error>

    private var asked: [[String]: CheckedContinuation<Outcome, Never>] = [:]

    func wait(sourceID: String, query: String) async -> Outcome {
        await withCheckedContinuation { asked[[sourceID, query]] = $0 }
    }

    func waitUntilAsked(sourceID: String, query: String) async {
        while asked[[sourceID, query]] == nil, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    func finish(sourceID: String, query: String, with outcome: Outcome) async {
        await waitUntilAsked(sourceID: sourceID, query: query)
        asked.removeValue(forKey: [sourceID, query])?.resume(returning: outcome)
    }
}
