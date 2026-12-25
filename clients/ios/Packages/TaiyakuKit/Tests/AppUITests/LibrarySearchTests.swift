import Foundation
import Testing
@testable import AppUI
import CoreModels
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
        #expect(result.emptyState(query: request.query) == nil)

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
        #expect(empty.emptyState(query: request.query) == .searchNeedsRefresh)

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
        #expect(result.emptyState(query: refreshed.query) == nil)

        await search.run(refreshed, load: { try fixture.lookup(scope) }) { _, _ in
            TaiyakuLibraryGridDTO(series: [], unfiled: [], searchVersion: searchVersion)
        }
        #expect(search.presentation(for: refreshed).emptyState(query: refreshed.query) == .searchNoMatches(query: refreshed.query))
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
