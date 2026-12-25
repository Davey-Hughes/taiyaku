import CoreModels
import Foundation
import Storage
import Testing
@testable import AppUI

@MainActor
struct LibrarySortFilterTests {
    @Test("LibraryMediaFilter renames manga chip to Comics & Manga while keeping rawValue")
    func testComicsAndMangaMediaFilterLabel() {
        #expect(LibraryMediaFilter.manga.rawValue == "manga")
        #expect(LibraryMediaFilter.manga.title == "Comics & Manga")
        #expect(LibraryMediaFilter.manga.headingTitle == "Comics & Manga")
    }

    @Test("LibraryBrowseControlsState scopes sort options and resolves default to Title (A–Z) outside Taiyaku libraries")
    func testSortOptionsAndEffectiveSortPerScope() {
        let taiyakuScope = LibraryScope.taiyakuLibrary(sourceID: "tyk", libraryID: "tyk:library:1")
        let opdsScope = LibraryScope.opdsLibrary(sourceID: "opds", libraryID: "opds:library:1")
        let sourceScope = LibraryScope.source(sourceID: "local")
        let allScope = LibraryScope.all

        let taiyakuState = LibraryBrowseControlsState(
            scope: taiyakuScope,
            storedSortOrder: .default,
            selectedStatusFilter: .all,
            isSearching: false
        )
        #expect(taiyakuState.availableSortOptions == [
            .default,
            .titleAscending,
            .titleDescending,
            .recentlyUpdated,
            .mostUnread,
        ])
        #expect(taiyakuState.effectiveSortOrder == .default)
        #expect(taiyakuState.showsSortAndFilterMenu == true)
        #expect(taiyakuState.hasActiveStatusFilter == false)
        #expect(taiyakuState.toolbarIconSystemImage == "line.3.horizontal.decrease.circle")

        for nonTaiyakuScope in [opdsScope, sourceScope, allScope] {
            let state = LibraryBrowseControlsState(
                scope: nonTaiyakuScope,
                storedSortOrder: .default,
                selectedStatusFilter: .inProgress,
                isSearching: false
            )
            #expect(state.availableSortOptions == [
                .titleAscending,
                .titleDescending,
                .recentlyUpdated,
                .mostUnread,
            ])
            #expect(state.effectiveSortOrder == .titleAscending)
            #expect(state.hasActiveStatusFilter == true)
            #expect(state.toolbarIconSystemImage == "line.3.horizontal.decrease.circle.fill")

            let explicitDesc = LibraryBrowseControlsState(
                scope: nonTaiyakuScope,
                storedSortOrder: .titleDescending,
                selectedStatusFilter: .all,
                isSearching: false
            )
            #expect(explicitDesc.effectiveSortOrder == .titleDescending)
        }
    }

    @Test func aGroupOffersServerOrder() {
        let state = LibraryBrowseControlsState(
            scope: .taiyakuGroup(sourceID: "tyk", groupID: "tyk:group:7"),
            storedSortOrder: .default,
            selectedStatusFilter: .all,
            isSearching: false
        )
        #expect(state.availableSortOptions.first == .default)
        #expect(state.effectiveSortOrder == .default)
    }

    @Test("LibraryBrowseControlsState.nextSortOrder preserves stored .default when tapping checked Title (A–Z) outside Taiyaku libraries")
    func testNextSortOrderPreservesDefaultOutsideTaiyakuLibrary() {
        let taiyakuScope = LibraryScope.taiyakuLibrary(sourceID: "tyk", libraryID: "tyk:library:1")
        let opdsScope = LibraryScope.opdsLibrary(sourceID: "opds", libraryID: "opds:library:1")
        let allScope = LibraryScope.all

        for scope in [opdsScope, allScope] {
            let state = LibraryBrowseControlsState(
                scope: scope,
                storedSortOrder: .default,
                selectedStatusFilter: .all,
                isSearching: false
            )
            #expect(state.nextSortOrder(selecting: .titleAscending, current: .default) == .default)
            #expect(state.nextSortOrder(selecting: .titleDescending, current: .default) == .titleDescending)
        }

        let taiyakuState = LibraryBrowseControlsState(
            scope: taiyakuScope,
            storedSortOrder: .default,
            selectedStatusFilter: .all,
            isSearching: false
        )
        #expect(taiyakuState.nextSortOrder(selecting: .titleAscending, current: .default) == .titleAscending)
        #expect(taiyakuState.nextSortOrder(selecting: .default, current: .default) == .default)
    }

    @Test("LibraryBrowseControlsState suspends the Sort & Filter menu while searching or selecting")
    func testMenuSuspendedWhileSearching() {
        let searchingState = LibraryBrowseControlsState(
            scope: .all,
            storedSortOrder: .mostUnread,
            selectedStatusFilter: .unread,
            isSearching: true
        )
        #expect(searchingState.showsSortAndFilterMenu == false)

        let selectingState = LibraryBrowseControlsState(
            scope: .source(sourceID: "local"),
            storedSortOrder: .titleAscending,
            selectedStatusFilter: .all,
            isSearching: false,
            isSelecting: true
        )
        #expect(selectingState.showsSortAndFilterMenu == false)
    }

    @Test("AppEnvironment.librarySortOrder persists in UserDefaults across re-initialization")
    func testLibrarySortOrderPersistsInUserDefaults() throws {
        let suiteName = "taiyaku.test.sort.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)

        let db = try DatabaseManager.inMemory()
        let firstEnv = AppEnvironment(database: db, userDefaults: defaults)
        #expect(firstEnv.librarySortOrder == .default)

        firstEnv.librarySortOrder = .mostUnread
        #expect(defaults.string(forKey: "taiyaku.librarySortOrder") == LibrarySortOrder.mostUnread.rawValue)

        let secondEnv = AppEnvironment(database: db, userDefaults: defaults)
        #expect(secondEnv.librarySortOrder == .mostUnread)
    }

    @Test("buildSnapshot returns grid-only Taiyaku web-progress series under .inProgress without hydrating volumes")
    func testBuildSnapshotInProgressGridOnlyTaiyakuSeries() async throws {
        let suiteName = "taiyaku.test.snapshot.tyk.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)

        let db = try DatabaseManager.inMemory()
        let env = AppEnvironment(database: db, userDefaults: defaults)

        let tyk = Source(id: "tyk", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://tyk.local")!)
        let tykLib = TaiyakuLibrary(id: "tyk:library:1", sourceID: tyk.id, remoteID: 1, name: "Main", sortOrder: 0)
        try env.catalogStore.upsertSources([tyk])

        let webInProgress = Series(id: "tyk:s:web", sourceID: tyk.id, title: "Web Mid", volumeCount: 5, unreadCount: 2, finishedCount: 2)
        let partialSeries = Series(id: "tyk:s:partial", sourceID: tyk.id, title: "Partial", volumeCount: 5, unreadCount: 4, finishedCount: 1)
        let unreadOnly = Series(id: "tyk:s:unread", sourceID: tyk.id, title: "Unread", volumeCount: 5, unreadCount: 5, finishedCount: 0)
        let finishedOnly = Series(id: "tyk:s:done", sourceID: tyk.id, title: "Done", volumeCount: 2, unreadCount: 0, finishedCount: 2)

        try await env.catalogStore.upsertTaiyakuCatalog(
            sourceID: tyk.id,
            series: [webInProgress, partialSeries, unreadOnly, finishedOnly],
            volumes: [],
            libraries: [tykLib],
            seriesMemberships: [
                .init(libraryID: tykLib.id, seriesID: webInProgress.id, sourceID: tyk.id, volumeCount: 5, unreadCount: 2, sortOrder: 0, addedOrder: 20, finishedCount: 2),
                .init(libraryID: tykLib.id, seriesID: partialSeries.id, sourceID: tyk.id, volumeCount: 5, unreadCount: 4, sortOrder: 1, addedOrder: 10, finishedCount: 1),
                .init(libraryID: tykLib.id, seriesID: unreadOnly.id, sourceID: tyk.id, volumeCount: 5, unreadCount: 5, sortOrder: 2, addedOrder: 30, finishedCount: 0),
                .init(libraryID: tykLib.id, seriesID: finishedOnly.id, sourceID: tyk.id, volumeCount: 2, unreadCount: 0, sortOrder: 3, addedOrder: 5, finishedCount: 2),
            ],
            volumeMemberships: []
        )
        env.reloadFromStore()

        let scope = LibraryScope.taiyakuLibrary(sourceID: tyk.id, libraryID: tykLib.id)
        let snapshot = LibraryBrowseSnapshot.build(
            environment: env,
            scope: scope,
            statusFilter: .inProgress,
            mediaFilter: .all,
            canRefreshScope: true
        )

        #expect(snapshot.filteredSeries.map(\.id) == [webInProgress.id, partialSeries.id])
        #expect(snapshot.showMediaFilterChips == false)
        #expect(snapshot.emptyState == nil)
        #expect(try env.catalogStore.fetchVolumes(seriesID: webInProgress.id).isEmpty)
        #expect(try env.catalogStore.fetchVolumes(seriesID: partialSeries.id).isEmpty)

        // Changing librarySortOrder must not return stale cached order.
        env.librarySortOrder = .titleDescending
        let descSnapshot = LibraryBrowseSnapshot.build(
            environment: env,
            scope: scope,
            statusFilter: .inProgress,
            mediaFilter: .all,
            canRefreshScope: true
        )
        #expect(descSnapshot.filteredSeries.map(\.id) == [webInProgress.id, partialSeries.id])

        env.librarySortOrder = .titleAscending
        let ascSnapshot = LibraryBrowseSnapshot.build(
            environment: env,
            scope: scope,
            statusFilter: .inProgress,
            mediaFilter: .all,
            canRefreshScope: true
        )
        #expect(ascSnapshot.filteredSeries.map(\.id) == [partialSeries.id, webInProgress.id])
    }

    @Test("buildSnapshot .downloaded includes Local Imports, filters Continue Reading to offline items, and yields clearable empty state")
    func testBuildSnapshotDownloadedAndFilteredEmptyState() async throws {
        let suiteName = "taiyaku.test.snapshot.dl.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)

        let db = try DatabaseManager.inMemory()
        let env = AppEnvironment(database: db, userDefaults: defaults)

        let opds = Source(id: "opds", kind: .opds, name: "Komga", baseURL: URL(string: "https://opds.local")!)
        let local = Source(id: "local", kind: .local, name: "Local Imports")
        try env.catalogStore.upsertSources([opds, local])

        let downloadedSeries = Series(id: "opds:s:dl", sourceID: opds.id, title: "Downloaded Series", volumeCount: 1, unreadCount: 1, updatedAt: Date(timeIntervalSince1970: 100))
        let onlineSeries = Series(id: "opds:s:online", sourceID: opds.id, title: "Online Series", volumeCount: 1, unreadCount: 1, updatedAt: Date(timeIntervalSince1970: 200))
        let localSeries = Series(id: "local:s:1", sourceID: local.id, title: "Local Book", volumeCount: 1, unreadCount: 1, updatedAt: Date(timeIntervalSince1970: 300))

        let vDownloaded = Volume(id: "opds:v:dl", sourceID: opds.id, seriesID: downloadedSeries.id, title: "DL Vol 1")
        let vOnline = Volume(id: "opds:v:online", sourceID: opds.id, seriesID: onlineSeries.id, title: "Online Vol 1")
        let vLocal = Volume(id: "local:v:1", sourceID: local.id, seriesID: localSeries.id, title: "Local Vol 1")

        try await env.catalogStore.addCrawled(
            series: [downloadedSeries, onlineSeries],
            volumes: [vDownloaded, vOnline],
            sourceID: opds.id,
            isComplete: true
        )
        try env.catalogStore.upsertCatalog(sourceID: local.id, series: [localSeries], volumes: [vLocal])

        try env.downloadStore.updateState(
            sourceID: opds.id,
            volumeID: vDownloaded.id,
            editionKey: "default",
            state: .completed(localPath: "opds/dl/default.cbz", byteSize: 42)
        )
        try env.progressStore.saveProgress(ReadingProgress(volumeID: vDownloaded.id, editionKey: "default", pageIndex: 3, totalPages: 20, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 1_000)))
        try env.progressStore.saveProgress(ReadingProgress(volumeID: vOnline.id, editionKey: "default", pageIndex: 5, totalPages: 20, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 2_000)))
        try env.progressStore.saveProgress(ReadingProgress(volumeID: vLocal.id, editionKey: "default", pageIndex: 2, totalPages: 20, isCompleted: false, updatedAt: Date(timeIntervalSince1970: 3_000)))
        env.reloadFromStore()

        // Warm unfiltered .all cache first to prove statusFilter changes do not return stale cached entries.
        let allSnapshot = LibraryBrowseSnapshot.build(
            environment: env,
            scope: .all,
            statusFilter: .all,
            mediaFilter: .all,
            canRefreshScope: true
        )
        #expect(Set(allSnapshot.filteredSeries.map(\.id)) == [downloadedSeries.id, onlineSeries.id, localSeries.id])
        #expect(allSnapshot.filteredContinueReading.map(\.id) == [vLocal.id, vOnline.id, vDownloaded.id])

        // Continue's setting hides the row and nothing else; the grid's setting does not reach it.
        for (strip, marks) in [(ContinueStripMode.off, true), (.covers, false), (.progress, false)] {
            env.preferences.continueStrip = strip
            env.preferences.readingProgress = marks
            let snapshot = LibraryBrowseSnapshot.build(
                environment: env,
                scope: .all,
                statusFilter: .all,
                mediaFilter: .all,
                canRefreshScope: true
            )
            #expect(snapshot.filteredContinueReading == (strip == .off ? [] : allSnapshot.filteredContinueReading))
            #expect(snapshot.filteredSeries == allSnapshot.filteredSeries)
        }

        let downloadedSnapshot = LibraryBrowseSnapshot.build(
            environment: env,
            scope: .all,
            statusFilter: .downloaded,
            mediaFilter: .all,
            canRefreshScope: true
        )
        #expect(downloadedSnapshot.filteredSeries.map(\.id) == [downloadedSeries.id, localSeries.id])
        #expect(downloadedSnapshot.filteredContinueReading.map(\.id) == [vLocal.id, vDownloaded.id])
        #expect(downloadedSnapshot.emptyState == nil)

        // Filter out everything in a scope with no downloaded items and verify empty state copy + clear action.
        try env.downloadStore.deleteDownloadFileRecord(sourceID: opds.id, volumeID: vDownloaded.id, editionKey: "default")
        env.reloadFromStore()

        let emptyOPDSSnapshot = LibraryBrowseSnapshot.build(
            environment: env,
            scope: .source(sourceID: opds.id),
            statusFilter: .downloaded,
            mediaFilter: .all,
            canRefreshScope: true
        )
        #expect(emptyOPDSSnapshot.filteredSeries.isEmpty)
        #expect(emptyOPDSSnapshot.filteredContinueReading.isEmpty)
        #expect(emptyOPDSSnapshot.emptyState == .statusFilterNoMatches)
        #expect(emptyOPDSSnapshot.emptyState?.title == "No matching titles")
        #expect(emptyOPDSSnapshot.emptyState?.showsClearFiltersAction == true)

        // Status filter empty state takes precedence over media filter, and non-filter empty states hide the clear action.
        let statusAndMediaEmpty = LibraryEmptyState.resolve(
            searchText: "",
            activeScope: .source(sourceID: opds.id),
            showMediaFilterChips: true,
            selectedMediaFilter: .books,
            selectedStatusFilter: .downloaded,
            canRefreshScope: true
        )
        #expect(statusAndMediaEmpty == .statusFilterNoMatches)
        #expect(LibraryEmptyState.emptyScope(isAllLibraries: true, canRefresh: true).showsClearFiltersAction == false)
        #expect(LibraryEmptyState.searchNoMatches(query: "missing").showsClearFiltersAction == false)
        #expect(LibraryEmptyState.searchUnavailable(query: "missing").showsClearFiltersAction == false)
        #expect(LibraryEmptyState.searchNeedsRefresh.showsClearFiltersAction == false)
    }
}
