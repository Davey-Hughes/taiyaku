import CoreModels
import DownloadEngine
import Foundation
import Storage
import Testing
@testable import AppUI

@Suite struct VolumeMenuTests {
    private func edition(_ key: String, downloaded: Bool = false) -> Edition {
        Edition(
            id: key,
            key: key,
            label: key,
            pageCount: 10,
            isDefault: false,
            downloadState: downloaded ? .completed(localPath: "/downloads/\(key)", byteSize: 1) : .remote
        )
    }

    private func volume(finished: Bool? = nil) -> Volume {
        Volume(
            id: "v",
            sourceID: "s",
            seriesID: "series",
            title: "Volume 1",
            progress: finished.map {
                ReadingProgress(volumeID: "v", editionKey: "a", pageIndex: 3, totalPages: 10, isCompleted: $0)
            }
        )
    }

    @Test func unreadRemoteVolumeOffersReadDownloadAndMarkRead() {
        let items = VolumeMenuItem.items(
            for: volume(),
            editions: [edition("a")],
            availableOffline: [],
            canDownloadRemote: true,
            hasSeriesPage: false
        )
        #expect(items == [.read, .download, .markRead])
    }

    @Test func partReadVolumeWithOneOfTwoEditionsDownloadedOffersEverything() {
        let items = VolumeMenuItem.items(
            for: volume(finished: false),
            editions: [edition("a", downloaded: true), edition("b")],
            availableOffline: ["a"],
            canDownloadRemote: true,
            hasSeriesPage: true
        )
        #expect(items == [.read, .chooseEdition, .download, .removeDownload, .goToSeries, .markRead, .markUnread])
    }

    @Test func finishedDownloadedVolumeOffersRemoveDownloadAndMarkUnread() {
        let items = VolumeMenuItem.items(
            for: volume(finished: true),
            editions: [edition("a", downloaded: true)],
            availableOffline: ["a"],
            canDownloadRemote: true,
            hasSeriesPage: false
        )
        #expect(items == [.read, .removeDownload, .markUnread])
    }

    /// A local import is on the device without a download, so there is none to remove.
    @Test func partReadLocalImportOffersNoDownloadOrRemoval() {
        let items = VolumeMenuItem.items(
            for: volume(finished: false),
            editions: [edition("a")],
            availableOffline: ["a"],
            canDownloadRemote: false,
            hasSeriesPage: false
        )
        #expect(items == [.read, .markRead, .markUnread])
    }

    @Test func nothingIsDownloadedWhereTheSourceCannot() {
        let items = VolumeMenuItem.items(
            for: volume(),
            editions: [edition("a")],
            availableOffline: [],
            canDownloadRemote: false,
            hasSeriesPage: false
        )
        #expect(items == [.read, .markRead])
    }

    @Test func itemsHaveTheirTitlesSymbolsAndRoles() {
        let all: [VolumeMenuItem] = [
            .read, .chooseEdition, .download, .removeDownload, .goToSeries, .markRead, .markUnread,
        ]
        #expect(all.map { $0.title(for: volume()) } == [
            "Read", "Choose Edition", "Download", "Remove Download", "Go to Series", "Mark as Read", "Mark as Unread",
        ])
        #expect(VolumeMenuItem.read.title(for: volume(finished: false)) == "Continue Reading")
        #expect(VolumeMenuItem.read.title(for: volume(finished: true)) == "Read")
        #expect(all.map(\.systemImage) == [
            "book.fill", "books.vertical", "arrow.down.circle", "trash", "books.vertical.fill", "checkmark.circle",
            "circle",
        ])
        #expect(all.filter { $0.role == .destructive } == [.removeDownload])
    }
}

@Suite @MainActor struct VolumeMenuActionTests {
    private final class Calls {
        var made: [String] = []
    }

    private func menu(_ volume: Volume, calls: Calls, goesToSeries: Bool = true) -> VolumeMenu {
        VolumeMenu(
            volume: volume,
            editions: volume.editions,
            canDownloadRemote: true,
            onRead: { calls.made.append("read") },
            onChooseEdition: { calls.made.append("chooseEdition") },
            onDownload: { calls.made.append("download") },
            onGoToSeries: goesToSeries ? { calls.made.append("goToSeries") } : nil,
            onChanged: { calls.made.append("changed") }
        )
    }

    /// A volume with the editions "a", "b" and so on, one for each state.
    private func volume(downloadStates: [DownloadState] = [.remote]) -> Volume {
        let editions = zip(["a", "b"], downloadStates).map { key, state in
            Edition(id: key, key: key, label: key, pageCount: 10, isDefault: key == "a", downloadState: state)
        }
        return Volume(
            id: "v-\(UUID())", sourceID: "s-\(UUID())", seriesID: "series", title: "Volume 1", editions: editions
        )
    }

    private func environment(database: DatabaseManager, downloads: DownloadStore? = nil) -> AppEnvironment {
        AppEnvironment(
            database: database,
            downloadManager: downloads.map { DownloadManager(downloadStore: $0, transport: IdleTransport()) },
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test.volumemenu.\(UUID())")
        )
    }

    @Test func eachItemCallsItsOwnAction() throws {
        let environment = environment(database: try DatabaseManager.inMemory())
        let calls = Calls()
        let menu = menu(volume(), calls: calls)
        for item in [VolumeMenuItem.read, .chooseEdition, .download, .goToSeries] {
            menu.perform(item, in: environment)
        }
        #expect(calls.made == ["read", "chooseEdition", "download", "goToSeries"])
    }

    @Test func theMenuAsksTheEnvironmentWhatIsOfflineAndTheCallerWhereToGo() throws {
        let environment = environment(database: try DatabaseManager.inMemory())
        let calls = Calls()
        #expect(menu(volume(), calls: calls).menuItems(in: environment) == [.read, .download, .goToSeries, .markRead])
        let downloaded = volume(downloadStates: [.completed(localPath: "/nowhere", byteSize: 1)])
        let items = menu(downloaded, calls: calls, goesToSeries: false).menuItems(in: environment)
        #expect(items == [.read, .removeDownload, .markRead])
    }

    @Test func marksChangeTheVolumeAndSayItChanged() throws {
        let environment = environment(database: try DatabaseManager.inMemory())
        let calls = Calls()
        let volume = volume()
        let menu = menu(volume, calls: calls)

        menu.perform(.markRead, in: environment)
        let marked = try environment.progressStore.fetchProgress(volumeID: volume.id)
        #expect(marked.map(\.isCompleted) == [true])

        menu.perform(.markUnread, in: environment)
        #expect(try environment.progressStore.fetchProgress(volumeID: volume.id).isEmpty)
        #expect(calls.made == ["changed", "changed"])
    }

    @Test("Remove Download puts a downloaded edition back, leaves an unfinished one alone and says it changed")
    func removeDownloadPutsTheDownloadedEditionBack() throws {
        let database = try DatabaseManager.inMemory()
        let store = DownloadStore(database: database)
        let states: [DownloadState] = [.completed(localPath: "/nowhere/\(UUID())", byteSize: 1), .paused]
        let volume = volume(downloadStates: states)
        let url = try #require(URL(string: "https://books.invalid/a"))
        for (edition, state) in zip(volume.editions, states) {
            try store.enqueue(sourceID: volume.sourceID, volumeID: volume.id, editionKey: edition.key, remoteURL: url)
            try store.updateState(sourceID: volume.sourceID, volumeID: volume.id, editionKey: edition.key, state: state)
        }
        let environment = environment(database: database, downloads: store)
        let calls = Calls()
        func record(_ key: String) throws -> DownloadRecord? {
            try store.fetchDownload(sourceID: volume.sourceID, volumeID: volume.id, editionKey: key)
        }
        let unfinished = try #require(try record("b"))
        #expect(unfinished.state == .paused)

        menu(volume, calls: calls).perform(.removeDownload, in: environment)

        #expect(try record("a")?.state == .remote)
        #expect(try record("b") == unfinished)
        #expect(calls.made == ["changed"])
    }
}

@Suite @MainActor struct SeriesPageTests {
    @Test("A volume of a series has a series page, a standalone book has none")
    func aVolumeOfASeriesHasASeriesPage() throws {
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test.seriespage.\(UUID())")
        )
        let source = Source(id: "s", kind: .opds, name: "Books", baseURL: URL(string: "https://books.invalid"))
        let stored = [
            // Before "A Series" in the store's order, so that its page is not found by being the first series with one.
            Series(id: "s:other", sourceID: "s", title: "A Different Series", volumeCount: 1),
            Series(id: "s:series", sourceID: "s", title: "A Series", volumeCount: 1),
            Series(id: "s:book", sourceID: "s", title: "A Book", volumeCount: 1, itemKind: .book),
        ]
        func volume(of seriesID: String) -> Volume {
            Volume(id: "\(seriesID):volume", sourceID: "s", seriesID: seriesID, title: "Volume 1")
        }
        try environment.catalogStore.upsertSources([source])
        try environment.catalogStore.upsertCatalog(
            sourceID: "s", series: stored, volumes: stored.map { volume(of: $0.id) }, pruneMissing: false
        )
        environment.reloadFromStore()
        #expect(environment.series.count == 3)

        #expect(environment.seriesPage(for: volume(of: "s:series"))?.title == "A Series")
        #expect(environment.seriesPage(for: volume(of: "s:book")) == nil)
        #expect(environment.seriesPage(for: volume(of: "s:gone")) == nil)
    }

    @Test("Inside a library or a group the page is its own tile, and the loaded series where a library lacks it")
    func thePageInsideALibraryIsTheLibrarysTile() async throws {
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test.seriespage.\(UUID())")
        )
        let group = TaiyakuLibraryGroup(id: "s:group:7", sourceID: "s", remoteID: 7, name: "Comics", position: 0)
        let library = TaiyakuLibrary(id: "s:lib:1", sourceID: "s", remoteID: 1, name: "Manga", groupID: group.id)
        let stored = [
            Series(id: "s:in", sourceID: "s", title: "In the Library", volumeCount: 3),
            Series(id: "s:book", sourceID: "s", title: "A Book in the Library", volumeCount: 1, itemKind: .book),
            Series(id: "s:out", sourceID: "s", title: "Outside It", volumeCount: 2),
        ]
        func volume(of seriesID: String) -> Volume {
            Volume(id: "\(seriesID):volume", sourceID: "s", seriesID: seriesID, title: "Volume 1")
        }
        try environment.catalogStore.upsertSources([Source(id: "s", kind: .taiyaku, name: "Home")])
        try await environment.catalogStore.upsertTaiyakuCatalog(
            sourceID: "s",
            series: stored,
            volumes: stored.map { volume(of: $0.id) },
            pruneMissing: false,
            libraries: [library],
            seriesMemberships: ["s:in", "s:book"].map {
                TaiyakuLibrarySeriesMembership(
                    libraryID: library.id, seriesID: $0, sourceID: "s", volumeCount: 1, unreadCount: 1
                )
            },
            volumeMemberships: [],
            groups: [group],
            groupSeries: [
                TaiyakuGroupSeriesMembership(
                    groupID: group.id, seriesID: "s:in", sourceID: "s", volumeCount: 2, unreadCount: 2
                ),
            ]
        )
        environment.reloadFromStore()
        let scope = LibraryScope.taiyakuLibrary(sourceID: "s", libraryID: library.id)
        let groupScope = LibraryScope.taiyakuGroup(sourceID: "s", groupID: group.id)

        #expect(environment.seriesPage(for: volume(of: "s:in"), in: .all)?.volumeCount == 3)
        #expect(environment.seriesPage(for: volume(of: "s:in"), in: scope)?.volumeCount == 1)
        #expect(environment.seriesPage(for: volume(of: "s:in"), in: groupScope)?.volumeCount == 2)
        #expect(environment.seriesPage(for: volume(of: "s:out"), in: scope)?.volumeCount == 2)
        #expect(environment.seriesPage(for: volume(of: "s:book"), in: scope) == nil)
    }
}

/// Starts nothing, so a download stays as the test stored it.
final class IdleTransport: DownloadTransport {
    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {}
    func startDownload(_ request: DownloadRequest) {}
    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {}
    func cancelDownload(id: String) {}
    func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {}
}
