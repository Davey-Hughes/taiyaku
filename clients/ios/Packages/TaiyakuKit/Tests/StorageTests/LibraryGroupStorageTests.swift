import Foundation
import GRDB
import os
import Testing
@testable import CoreModels
@testable import Storage

/// The libraries, groups and arrangement are those of docs/contracts/library-arrangement.json.
struct LibraryGroupStorageTests {
    private static let sourceID = "server"

    private static func libraryID(_ remoteID: Int) -> String {
        "\(sourceID):library:\(remoteID)"
    }

    private static func library(_ remoteID: Int, _ name: String, at sortOrder: Int, in group: TaiyakuLibraryGroup? = nil) -> TaiyakuLibrary {
        TaiyakuLibrary(
            id: libraryID(remoteID),
            sourceID: sourceID,
            remoteID: remoteID,
            name: name,
            scanned: true,
            sortOrder: sortOrder,
            groupID: group?.id
        )
    }

    private static func group(_ remoteID: Int, _ name: String, at position: Int, sourceID: String = sourceID) -> TaiyakuLibraryGroup {
        TaiyakuLibraryGroup(
            id: TaiyakuLibraryGroup.id(sourceID: sourceID, remoteID: remoteID),
            sourceID: sourceID,
            remoteID: remoteID,
            name: name,
            position: position
        )
    }

    private static let manga = group(7, "Manga", at: 0)
    private static let ebooks = group(8, "Ebooks", at: 2)
    private static let volumesLibrary = library(11, "Volumes", at: 0, in: manga)
    private static let rawLibrary = library(12, "Raw", at: 1, in: manga)
    private static let comicsLibrary = library(15, "comics", at: 2)
    private static let literatureLibrary = library(13, "Literature", at: 3, in: ebooks)
    private static let libraries = [volumesLibrary, rawLibrary, comicsLibrary, literatureLibrary]
    private static let groups = [manga, ebooks]
    /// What the server lists for `libraries` and `groups`.
    private static let arrangement: [LibraryArrangementItem] = [
        .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [11, 12])),
        .library(15),
        .group(LibraryArrangementGroup(id: 8, name: "Ebooks", libraries: [13])),
    ]

    private static func series(
        _ name: String,
        volumeCount: Int = 1,
        unreadCount: Int = 1,
        kind: CatalogItemKind = .series,
        author: String? = nil
    ) -> Series {
        Series(
            id: "\(sourceID):series:\(name)",
            sourceID: sourceID,
            title: name,
            volumeCount: volumeCount,
            unreadCount: unreadCount,
            updatedAt: Date(timeIntervalSince1970: 1_000),
            itemKind: kind,
            standaloneVolumeID: kind == .book ? "\(sourceID):work:\(name)-1" : nil,
            author: author
        )
    }

    private static func volume(_ number: Int, of series: Series, mediaKind: MediaKind = .comic, readState: ServerReadState? = nil) -> Volume {
        Volume(
            id: "\(sourceID):work:\(series.title)-\(number)",
            sourceID: sourceID,
            seriesID: series.id,
            title: "\(series.title) \(number)",
            volumeNumber: Double(number),
            mediaKind: mediaKind,
            serverReadState: readState
        )
    }

    private static func tile(
        _ series: Series,
        in library: TaiyakuLibrary,
        volumeCount: Int = 1,
        unreadCount: Int = 1,
        finishedCount: Int? = nil
    ) -> TaiyakuLibrarySeriesMembership {
        TaiyakuLibrarySeriesMembership(
            libraryID: library.id,
            seriesID: series.id,
            sourceID: sourceID,
            volumeCount: volumeCount,
            unreadCount: unreadCount,
            finishedCount: finishedCount
        )
    }

    private static func tile(
        _ series: Series,
        in group: TaiyakuLibraryGroup,
        coverURL: URL? = nil,
        volumeCount: Int = 1,
        unreadCount: Int = 1,
        sortOrder: Int = 0,
        author: String? = nil,
        finishedCount: Int? = nil
    ) -> TaiyakuGroupSeriesMembership {
        TaiyakuGroupSeriesMembership(
            groupID: group.id,
            seriesID: series.id,
            sourceID: sourceID,
            coverURL: coverURL,
            volumeCount: volumeCount,
            unreadCount: unreadCount,
            sortOrder: sortOrder,
            author: author,
            finishedCount: finishedCount
        )
    }

    private static func holds(_ library: TaiyakuLibrary, _ volume: Volume, author: String? = nil) -> TaiyakuLibraryVolumeMembership {
        TaiyakuLibraryVolumeMembership(
            libraryID: library.id,
            volumeID: volume.id,
            sourceID: sourceID,
            authorProjection: author.map { .init($0) }
        )
    }

    private let database: DatabaseManager
    private let catalog: CatalogStore

    init() throws {
        database = try DatabaseManager.inMemory()
        catalog = CatalogStore(database: database)
        try catalog.upsertSources([Source(id: Self.sourceID, kind: .taiyaku, name: "Server")])
    }

    private func refresh(
        libraries: [TaiyakuLibrary] = Self.libraries,
        groups: [TaiyakuLibraryGroup] = Self.groups,
        series: [Series] = [],
        volumes: [Volume] = [],
        tiles: [TaiyakuLibrarySeriesMembership] = [],
        groupTiles: [TaiyakuGroupSeriesMembership] = [],
        holdings: [TaiyakuLibraryVolumeMembership] = [],
        arrangementIsCurrent: (@Sendable () -> Bool)? = nil
    ) async throws {
        try await catalog.upsertTaiyakuCatalog(
            sourceID: Self.sourceID,
            series: series,
            volumes: volumes,
            libraries: libraries,
            seriesMemberships: tiles,
            volumeMemberships: holdings,
            groups: groups,
            groupSeries: groupTiles,
            arrangementIsCurrent: arrangementIsCurrent
        )
    }

    private func groupTile(_ group: TaiyakuLibraryGroup, _ series: Series) throws -> Series {
        try #require(try catalog.fetchSeries(taiyakuGroupID: group.id).first { $0.id == series.id })
    }

    private func libraryTile(_ library: TaiyakuLibrary, _ series: Series) throws -> Series {
        try #require(try catalog.fetchSeries(taiyakuLibraryID: library.id).first { $0.id == series.id })
    }

    /// The top-level rows as drawn, a group followed by its libraries in brackets.
    private func layout() throws -> [String] {
        TaiyakuLibraryLayout.entries(
            libraries: try catalog.fetchTaiyakuLibraries(sourceID: Self.sourceID),
            groups: try catalog.fetchTaiyakuLibraryGroups(sourceID: Self.sourceID),
            keepingEmptyGroups: true
        ).map { entry in
            switch entry {
            case .library(let library): library.name
            case .group(let group, let libraries): "\(group.name)(\(libraries.map(\.name).joined(separator: ", ")))"
            }
        }
    }

    private func rowCount(of table: String, sourceID: String = Self.sourceID) throws -> Int? {
        try database.dbQueue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE sourceID = ?", arguments: [sourceID])
        }
    }

    // MARK: - Migration

    @Test func v20AddsGroupsToAnExistingDatabase() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v20-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let dbURL = tempDir.appendingPathComponent("pre-v20.sqlite")

        let shared = Self.series("Shared")
        let ungrouped = Self.libraries.map { library in
            var library = library
            library.groupID = nil
            return library
        }
        do {
            let db = try DatabaseManager.onDisk(url: dbURL)
            let store = CatalogStore(database: db)
            try store.upsertSources([Source(id: Self.sourceID, kind: .taiyaku, name: "Server")])
            try await store.upsertTaiyakuCatalog(
                sourceID: Self.sourceID,
                series: [shared],
                volumes: [],
                libraries: ungrouped,
                seriesMemberships: [Self.tile(shared, in: Self.rawLibrary, volumeCount: 2, unreadCount: 2)],
                volumeMemberships: []
            )
            try await db.dbQueue.write { db in
                try db.execute(sql: "DROP TABLE taiyaku_group_series")
                try db.execute(sql: "DROP INDEX idx_taiyaku_libraries_groupID")
                try db.execute(sql: "ALTER TABLE taiyaku_libraries DROP COLUMN groupID")
                try db.execute(sql: "DROP TABLE taiyaku_library_groups")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v20_library_groups'")
                #expect(db.changesCount == 1)
            }
        }

        let store = CatalogStore(database: try DatabaseManager.onDisk(url: dbURL))
        #expect(try store.fetchTaiyakuLibraries(sourceID: Self.sourceID) == ungrouped)
        #expect(try store.fetchTaiyakuLibraryGroups() == [])
        #expect(try store.fetchSeries(taiyakuLibraryID: Self.rawLibrary.id).map(\.volumeCount) == [2])

        _ = try store.storeLibraryArrangement(Self.arrangement, sourceID: Self.sourceID)
        #expect(try store.fetchTaiyakuLibraries(sourceID: Self.sourceID) == Self.libraries)
        #expect(try store.fetchTaiyakuLibraryGroups() == Self.groups)
    }

    // MARK: - A group's reads

    @Test func aGroupListsASeriesOnceWithTheServersCounts() async throws {
        let shared = Self.series("Shared", volumeCount: 9, unreadCount: 9)
        let early = Self.series("Early")
        let outside = Self.series("Outside")
        let cover = URL(string: "https://taiyaku.example/covers/group.jpg")!
        try await refresh(
            series: [shared, early, outside],
            tiles: [
                Self.tile(shared, in: Self.volumesLibrary, volumeCount: 3, unreadCount: 3),
                Self.tile(shared, in: Self.rawLibrary, volumeCount: 2, unreadCount: 2),
                Self.tile(early, in: Self.volumesLibrary),
                Self.tile(outside, in: Self.comicsLibrary),
            ],
            groupTiles: [
                Self.tile(shared, in: Self.manga, coverURL: cover, volumeCount: 4, unreadCount: 3, sortOrder: 0, finishedCount: 1),
                Self.tile(early, in: Self.manga, sortOrder: 1),
            ]
        )

        let listed = try catalog.fetchSeries(sourceID: Self.sourceID, taiyakuGroupID: Self.manga.id)
        #expect(listed.map(\.id) == [shared.id, early.id])
        let tile = try #require(listed.first)
        #expect(tile.volumeCount == 4)
        #expect(tile.unreadCount == 3)
        #expect(tile.finishedCount == 1)
        #expect(tile.coverURL == cover)
        #expect(try catalog.fetchSeries(taiyakuGroupID: Self.ebooks.id).isEmpty)
    }

    @Test func onlyASeriesFallsBackToTheAuthorOutsideTheGroup() async throws {
        let shared = Self.series("Shared", author: "Everywhere")
        let book = Self.series("Book", kind: .book, author: "Everywhere")
        let bookVolume = Self.volume(1, of: book, mediaKind: .epub)
        try await refresh(
            series: [shared, book],
            volumes: [bookVolume],
            tiles: [Self.tile(shared, in: Self.literatureLibrary), Self.tile(book, in: Self.literatureLibrary)],
            groupTiles: [Self.tile(shared, in: Self.ebooks), Self.tile(book, in: Self.ebooks)],
            holdings: [Self.holds(Self.literatureLibrary, bookVolume, author: "Literature's")]
        )
        #expect(try groupTile(Self.ebooks, shared).author == "Everywhere")
        #expect(try groupTile(Self.ebooks, book).author == nil)
        #expect(try catalog.fetchSeries(taiyakuGroupID: Self.ebooks.id, fallbackToGlobalAuthor: false).map(\.author) == [nil, nil])
    }

    @Test func aGroupsVolumesAreTheUnionOfItsLibraries() async throws {
        let shared = Self.series("Shared")
        let volumes = (1...5).map { Self.volume($0, of: shared) }
        let tiles = [Self.volumesLibrary, Self.rawLibrary, Self.comicsLibrary].map { Self.tile(shared, in: $0) }
        try await refresh(
            series: [shared],
            volumes: volumes,
            tiles: tiles,
            groupTiles: [Self.tile(shared, in: Self.manga, volumeCount: 4)],
            holdings: volumes[0...2].map { Self.holds(Self.volumesLibrary, $0, author: "Of Volumes") }
                + volumes[2...3].map { Self.holds(Self.rawLibrary, $0, author: "Of Raw") }
                + [Self.holds(Self.comicsLibrary, volumes[4])]
        )

        let read = try catalog.fetchVolumes(seriesID: shared.id, taiyakuGroupID: Self.manga.id)
        #expect(read.map(\.id) == volumes[0...3].map(\.id))
        #expect(read.map(\.author) == ["Of Volumes", "Of Volumes", "Of Volumes", "Of Raw"])
        let searched = try catalog.fetchVolumeSearchMetadata(
            sourceID: Self.sourceID,
            taiyakuLibraryID: nil,
            taiyakuGroupID: Self.manga.id
        )
        #expect(searched.map(\.title).sorted() == volumes[0...3].map(\.title))

        // The group's first library follows the arrangement, not the ids.
        _ = try catalog.storeLibraryArrangement(
            [.group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [12, 11]))],
            sourceID: Self.sourceID
        )
        let reordered = try catalog.fetchVolumes(seriesID: shared.id, taiyakuGroupID: Self.manga.id)
        #expect(reordered.map(\.author) == ["Of Volumes", "Of Volumes", "Of Raw", "Of Raw"])
    }

    @Test func continueAndStatusFiltersFollowTheGroup() async throws {
        // Finished in the group, and everything else in a library outside it.
        let elsewhere = Self.series("Elsewhere", volumeCount: 2)
        let finished = Self.volume(1, of: elsewhere, mediaKind: .epub, readState: .finished)
        let outside = Self.volume(2, of: elsewhere, readState: .inProgress)
        let inside = Self.series("Inside")
        let insideVolume = Self.volume(1, of: inside)
        try await refresh(
            series: [elsewhere, inside],
            volumes: [finished, outside, insideVolume],
            tiles: [
                Self.tile(elsewhere, in: Self.volumesLibrary, unreadCount: 0, finishedCount: 1),
                Self.tile(elsewhere, in: Self.comicsLibrary, unreadCount: 1, finishedCount: 0),
                Self.tile(inside, in: Self.rawLibrary, finishedCount: 0),
            ],
            groupTiles: [
                Self.tile(elsewhere, in: Self.manga, unreadCount: 0, finishedCount: 1),
                Self.tile(inside, in: Self.manga, finishedCount: 0),
            ],
            holdings: [
                Self.holds(Self.volumesLibrary, finished),
                Self.holds(Self.comicsLibrary, outside),
                Self.holds(Self.rawLibrary, insideVolume),
            ]
        )
        let progress = ProgressStore(database: database)
        let downloads = DownloadStore(database: database)
        for volume in [outside, insideVolume] {
            try progress.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "default", pageIndex: 3, totalPages: 20),
                needsSync: false
            )
            try downloads.updateState(
                sourceID: Self.sourceID,
                volumeID: volume.id,
                editionKey: "default",
                state: .completed(localPath: "\(volume.title).cbz", byteSize: 1)
            )
        }

        for filter in [LibraryStatusFilter.unread, .inProgress, .downloaded] {
            #expect(try catalog.fetchSeries(taiyakuGroupID: Self.manga.id, statusFilter: filter).map(\.id) == [inside.id], "\(filter)")
            #expect(try catalog.fetchSeries(taiyakuLibraryID: Self.comicsLibrary.id, statusFilter: filter).map(\.id) == [elsewhere.id], "\(filter)")
        }
        #expect(try catalog.fetchContinueReading(taiyakuGroupID: Self.manga.id).map(\.id) == [insideVolume.id])
        #expect(try catalog.fetchContinueReading(taiyakuGroupID: Self.manga.id, statusFilter: .downloaded).map(\.id) == [insideVolume.id])
        #expect(try catalog.fetchSeries(taiyakuGroupID: Self.manga.id, includeEPUBOnly: false).map(\.id) == [inside.id])
    }

    @Test func aGroupShowsVolumesLoadedWithoutALibrary() async throws {
        let shared = Self.series("Shared", volumeCount: 3, unreadCount: 3)
        let volumes = (1...3).map { Self.volume($0, of: shared) }
        // The last volume was loaded from a library outside the group, so it is not the group's.
        try await refresh(
            series: [shared],
            volumes: volumes,
            tiles: [
                Self.tile(shared, in: Self.volumesLibrary, volumeCount: 2, unreadCount: 2),
                Self.tile(shared, in: Self.rawLibrary, volumeCount: 1, unreadCount: 1),
                Self.tile(shared, in: Self.comicsLibrary, volumeCount: 1, unreadCount: 1),
            ],
            groupTiles: [Self.tile(shared, in: Self.manga, volumeCount: 2, unreadCount: 2)],
            holdings: [Self.holds(Self.comicsLibrary, volumes[2])]
        )
        for volume in [volumes[0], volumes[2]] {
            try ProgressStore(database: database).saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "default", pageIndex: 3, totalPages: 20),
                needsSync: false
            )
        }
        try DownloadStore(database: database).updateState(
            sourceID: Self.sourceID,
            volumeID: volumes[2].id,
            editionKey: "default",
            state: .completed(localPath: "shared-3.cbz", byteSize: 1)
        )
        #expect(try catalog.fetchVolumes(seriesID: shared.id, taiyakuGroupID: Self.manga.id).map(\.id) == volumes[0...1].map(\.id))
        #expect(try catalog.fetchSeries(taiyakuGroupID: Self.manga.id, statusFilter: .downloaded).isEmpty)
        #expect(try catalog.fetchSeries(taiyakuLibraryID: Self.comicsLibrary.id, statusFilter: .downloaded).map(\.id) == [shared.id])
        #expect(try catalog.fetchContinueReading(taiyakuGroupID: Self.manga.id).map(\.id) == [volumes[0].id])
        #expect(try catalog.fetchVolumes(seriesID: shared.id, taiyakuGroupID: Self.ebooks.id).isEmpty)
        #expect(try catalog.fetchContinueReading(taiyakuGroupID: Self.ebooks.id).isEmpty)
    }

    // MARK: - Counts

    @Test func aVolumeInTwoLibrariesCountsOnce() async throws {
        let shared = Self.series("Shared", volumeCount: 5, unreadCount: 5)
        let volumes = (1...5).map { Self.volume($0, of: shared) }
        // Two volumes are shared, so that one is still unread in both after the other is finished.
        try await refresh(
            series: [shared],
            volumes: volumes,
            tiles: [
                Self.tile(shared, in: Self.volumesLibrary, volumeCount: 3, unreadCount: 3, finishedCount: 0),
                Self.tile(shared, in: Self.rawLibrary, volumeCount: 3, unreadCount: 3, finishedCount: 0),
                Self.tile(shared, in: Self.comicsLibrary, volumeCount: 1, unreadCount: 1, finishedCount: 0),
            ],
            groupTiles: [Self.tile(shared, in: Self.manga, volumeCount: 4, unreadCount: 4, finishedCount: 0)],
            holdings: volumes[0...2].map { Self.holds(Self.volumesLibrary, $0) }
                + volumes[1...3].map { Self.holds(Self.rawLibrary, $0) }
                + [Self.holds(Self.comicsLibrary, volumes[4])]
        )

        try catalog.setServerReadState(.finished, forVolumeID: volumes[2].id)
        try catalog.recalculateUnreadCount(seriesID: shared.id)

        let tile = try groupTile(Self.manga, shared)
        #expect(tile.unreadCount == 3)
        #expect(tile.finishedCount == 1)
        #expect(tile.volumeCount == 4)
        #expect(try libraryTile(Self.volumesLibrary, shared).unreadCount == 2)
        #expect(try libraryTile(Self.rawLibrary, shared).unreadCount == 2)
        #expect(try libraryTile(Self.comicsLibrary, shared).unreadCount == 1)
    }

    @Test(arguments: [false, true])
    func aGroupCountsWhatThisDeviceHasFinished(groupAlone: Bool) async throws {
        let shared = Self.series("Shared", volumeCount: 3, unreadCount: 2)
        // The last volume is finished on the server and reopened here.
        let volumes = (1...3).map { Self.volume($0, of: shared, readState: $0 == 3 ? .finished : .unread) }
        try await refresh(
            series: [shared],
            volumes: volumes,
            tiles: [Self.tile(shared, in: Self.volumesLibrary, volumeCount: 3, unreadCount: 2)],
            groupTiles: [Self.tile(shared, in: Self.manga, volumeCount: 3, unreadCount: 2, finishedCount: 1)],
            holdings: volumes.map { Self.holds(Self.volumesLibrary, $0) }
        )
        let progress = ProgressStore(database: database)
        for (volume, isCompleted) in [(volumes[0], true), (volumes[1], true), (volumes[2], false)] {
            try progress.saveProgress(
                ReadingProgress(
                    volumeID: volume.id,
                    editionKey: "default",
                    pageIndex: 3,
                    totalPages: 20,
                    isCompleted: isCompleted
                ),
                needsSync: false
            )
        }

        if groupAlone {
            try catalog.recalculateGroupUnreadCounts(seriesID: shared.id)
        } else {
            try catalog.recalculateUnreadCount(seriesID: shared.id)
        }

        let tile = try groupTile(Self.manga, shared)
        #expect(tile.unreadCount == 1)
        #expect(tile.finishedCount == 2)
    }

    @Test(arguments: [false, true])
    func aRecountKeepsTheVolumeCountOfARefresh(groupAlone: Bool) async throws {
        // The server has gained a fourth volume, which the stored claims do not hold yet.
        let shared = Self.series("Shared", volumeCount: 4, unreadCount: 4)
        let volumes = (1...3).map { Self.volume($0, of: shared) }
        try await refresh(
            series: [shared],
            volumes: volumes,
            tiles: [Self.tile(shared, in: Self.volumesLibrary, volumeCount: 4, unreadCount: 4)],
            groupTiles: [Self.tile(shared, in: Self.manga, volumeCount: 4, unreadCount: 4, finishedCount: 0)],
            holdings: volumes.map { Self.holds(Self.volumesLibrary, $0) }
        )

        try catalog.setServerReadState(.finished, forVolumeID: volumes[0].id)
        if groupAlone {
            try catalog.recalculateGroupUnreadCounts(seriesID: shared.id)
        } else {
            try catalog.recalculateUnreadCount(seriesID: shared.id)
        }

        let tile = try groupTile(Self.manga, shared)
        #expect(tile.volumeCount == 4)
        #expect(tile.unreadCount == 3)
        #expect(tile.finishedCount == 1)
    }

    @Test func aRecountNeverCountsMoreFinishedThanTheTileHolds() async throws {
        // The server has lost a volume, which the stored claims still hold.
        let shared = Self.series("Shared", volumeCount: 2, unreadCount: 2)
        let volumes = (1...3).map { Self.volume($0, of: shared, readState: .finished) }
        try await refresh(
            series: [shared],
            volumes: volumes,
            tiles: [Self.tile(shared, in: Self.volumesLibrary, volumeCount: 2, unreadCount: 2)],
            groupTiles: [Self.tile(shared, in: Self.manga, volumeCount: 2, unreadCount: 2, finishedCount: 0)],
            holdings: volumes.map { Self.holds(Self.volumesLibrary, $0) }
        )

        try catalog.recalculateGroupUnreadCounts(seriesID: shared.id)

        let tile = try groupTile(Self.manga, shared)
        #expect(tile.volumeCount == 2)
        #expect(tile.unreadCount == 0)
        #expect(tile.finishedCount == 2)
    }

    @Test func aGroupLoadWritesTheVolumeCount() async throws {
        let shared = Self.series("Shared", volumeCount: 3, unreadCount: 3)
        let volumes = (1...4).map { Self.volume($0, of: shared, readState: $0 == 1 ? .finished : .unread) }
        try await refresh(
            series: [shared],
            volumes: Array(volumes[0...2]),
            tiles: [Self.tile(shared, in: Self.volumesLibrary, volumeCount: 3, unreadCount: 3)],
            groupTiles: [Self.tile(shared, in: Self.manga, volumeCount: 3, unreadCount: 3, finishedCount: 0)],
            holdings: volumes[0...2].map { Self.holds(Self.volumesLibrary, $0) }
        )

        try await catalog.upsertSeriesDetails(
            sourceID: Self.sourceID,
            details: [(libraryID: Self.volumesLibrary.id, series: shared, volumes: volumes, editions: [])],
            shouldWrite: { true }
        )

        let tile = try groupTile(Self.manga, shared)
        #expect(tile.volumeCount == 4)
        #expect(tile.unreadCount == 3)
        #expect(tile.finishedCount == 1)
    }

    @Test func aPartlyLoadedSeriesKeepsTheServersCount() async throws {
        let shared = Self.series("Shared", volumeCount: 4, unreadCount: 4)
        let volumes = (1...3).map { Self.volume($0, of: shared) }
        try await refresh(
            series: [shared],
            volumes: volumes,
            tiles: [
                Self.tile(shared, in: Self.volumesLibrary, volumeCount: 3, unreadCount: 3),
                Self.tile(shared, in: Self.rawLibrary, volumeCount: 2, unreadCount: 2),
            ],
            groupTiles: [Self.tile(shared, in: Self.manga, volumeCount: 4, unreadCount: 4, finishedCount: 0)],
            holdings: volumes.map { Self.holds(Self.volumesLibrary, $0) }
        )

        try catalog.setServerReadState(.finished, forVolumeID: volumes[0].id)
        try catalog.recalculateUnreadCount(seriesID: shared.id)

        #expect(try libraryTile(Self.volumesLibrary, shared).unreadCount == 2)
        let tile = try groupTile(Self.manga, shared)
        #expect(tile.unreadCount == 4)
        #expect(tile.finishedCount == 0)
    }

    @Test func aSeriesLoadedWithoutALibraryCountsForTheGroupHoldingAllOfIt() async throws {
        let inside = Self.series("Inside", volumeCount: 2, unreadCount: 2)
        let split = Self.series("Split", volumeCount: 2, unreadCount: 2)
        let insideVolumes = (1...2).map { Self.volume($0, of: inside) }
        let splitVolumes = (1...2).map { Self.volume($0, of: split) }
        try await refresh(
            series: [inside, split],
            volumes: insideVolumes + splitVolumes,
            tiles: [
                Self.tile(inside, in: Self.volumesLibrary, volumeCount: 2, unreadCount: 2),
                Self.tile(inside, in: Self.rawLibrary, volumeCount: 1, unreadCount: 1),
                Self.tile(split, in: Self.volumesLibrary, volumeCount: 2, unreadCount: 2),
                Self.tile(split, in: Self.comicsLibrary, volumeCount: 1, unreadCount: 1),
            ],
            groupTiles: [
                Self.tile(inside, in: Self.manga, volumeCount: 2, unreadCount: 2),
                Self.tile(split, in: Self.manga, volumeCount: 2, unreadCount: 2),
            ]
        )

        for volume in [insideVolumes[0], splitVolumes[0]] {
            try catalog.setServerReadState(.finished, forVolumeID: volume.id)
        }
        try catalog.recalculateUnreadCounts(sourceID: Self.sourceID)

        #expect(try groupTile(Self.manga, inside).unreadCount == 1)
        // The finished volume may be one that only comics holds.
        #expect(try groupTile(Self.manga, split).unreadCount == 2)
    }

    @Test func aBooksGroupCountFollowsItsLibraries() async throws {
        let book = Self.series("Book", kind: .book)
        let volume = Self.volume(1, of: book, mediaKind: .epub)
        try await refresh(
            series: [book],
            volumes: [volume],
            tiles: [Self.tile(book, in: Self.literatureLibrary, finishedCount: 0)],
            groupTiles: [Self.tile(book, in: Self.ebooks, finishedCount: 0)]
        )
        try catalog.setServerReadState(.finished, forVolumeID: volume.id)
        try catalog.recalculateUnreadCount(seriesID: book.id)

        for tile in [try libraryTile(Self.literatureLibrary, book), try groupTile(Self.ebooks, book)] {
            #expect(tile.unreadCount == 0)
            #expect(tile.finishedCount == 1)
        }
    }

    @Test func seriesDetailsAreStoredTogetherOrNotAtAll() async throws {
        let shared = Self.series("Shared", volumeCount: 4, unreadCount: 4)
        let volumes = (1...4).map { Self.volume($0, of: shared, readState: $0 == 3 ? .finished : .unread) }
        try await refresh(
            series: [shared],
            tiles: [
                Self.tile(shared, in: Self.volumesLibrary, volumeCount: 3, unreadCount: 3),
                Self.tile(shared, in: Self.rawLibrary, volumeCount: 2, unreadCount: 2),
            ],
            groupTiles: [Self.tile(shared, in: Self.manga, volumeCount: 4, unreadCount: 4, finishedCount: 0)]
        )
        let details = [
            (
                libraryID: Self.volumesLibrary.id,
                series: Self.series("Shared", volumeCount: 3, unreadCount: 2),
                volumes: Array(volumes[0...2]),
                editions: [Edition]()
            ),
            (
                libraryID: Self.rawLibrary.id,
                series: Self.series("Shared", volumeCount: 2, unreadCount: 1),
                volumes: Array(volumes[2...3]),
                editions: [Edition]()
            ),
        ]

        // Overtaken after the rows are written and before they are committed.
        let checks = OSAllocatedUnfairLock(initialState: 0)
        await #expect(throws: CancellationError.self) {
            try await catalog.upsertSeriesDetails(sourceID: Self.sourceID, details: details) {
                checks.withLock { $0 += 1; return $0 == 1 }
            }
        }
        #expect(checks.withLock { $0 } == 2)
        #expect(try catalog.fetchVolumes(seriesID: shared.id).isEmpty)
        #expect(try groupTile(Self.manga, shared).unreadCount == 4)

        try await catalog.upsertSeriesDetails(sourceID: Self.sourceID, details: details) { true }
        #expect(try catalog.fetchVolumes(seriesID: shared.id, taiyakuLibraryID: Self.volumesLibrary.id).count == 3)
        #expect(try catalog.fetchVolumes(seriesID: shared.id, taiyakuLibraryID: Self.rawLibrary.id).count == 2)
        let tile = try groupTile(Self.manga, shared)
        #expect(tile.unreadCount == 3)
        #expect(tile.finishedCount == 1)
    }

    // MARK: - Storing an arrangement

    @Test func storingAnArrangementReportsTheGroupsItChanged() async throws {
        try await refresh()
        func store(_ items: [LibraryArrangementItem]) throws -> Set<String> {
            try catalog.storeLibraryArrangement(items, sourceID: Self.sourceID)
        }
        func placed() throws -> [String: String?] {
            Dictionary(uniqueKeysWithValues: try catalog.fetchTaiyakuLibraries().map { ($0.name, $0.groupID) })
        }
        #expect(try store(Self.arrangement) == [])

        // A rename, and a reorder of the groups and inside one.
        #expect(try store([
            .group(LibraryArrangementGroup(id: 8, name: "Books", libraries: [13])),
            .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [12, 11])),
            .library(15),
        ]) == [])
        #expect(try catalog.fetchTaiyakuLibraryGroups() == [Self.group(8, "Books", at: 0), Self.group(7, "Manga", at: 1)])
        #expect(try catalog.fetchTaiyakuLibraries().map(\.name) == ["Literature", "Raw", "Volumes", "comics"])

        // A move, and a new group with nothing in it yet.
        let later = Self.group(9, "Later", at: 2)
        #expect(try store([
            .group(LibraryArrangementGroup(id: 8, name: "Books", libraries: [13, 11])),
            .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [12])),
            .group(LibraryArrangementGroup(id: 9, name: "Later", libraries: [])),
            .library(15),
        ]) == [Self.manga.id, Self.ebooks.id, later.id])
        #expect(try placed() == ["Literature": Self.ebooks.id, "Volumes": Self.ebooks.id, "Raw": Self.manga.id, "comics": nil])

        // Two groups deleted: neither is reported, and their libraries go to the top level.
        #expect(try store([
            .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [12])),
            .library(15),
            .library(13),
            .library(11),
        ]) == [])
        #expect(try catalog.fetchTaiyakuLibraryGroups() == [Self.manga])
        #expect(try placed() == ["Literature": nil, "Volumes": nil, "Raw": Self.manga.id, "comics": nil])
    }

    @Test func anArrangementSkipsALibraryTheStoreLacks() async throws {
        try await refresh(libraries: [Self.volumesLibrary, Self.comicsLibrary], groups: [Self.manga])
        let changed = try catalog.storeLibraryArrangement(
            [
                .library(16),
                .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [14, 11])),
                .library(15),
            ],
            sourceID: Self.sourceID
        )
        #expect(changed == [])
        let stored = try catalog.fetchTaiyakuLibraries()
        #expect(stored.map(\.name) == ["Volumes", "comics"])
        #expect(stored.map(\.groupID) == [Self.manga.id, nil])
        #expect(try layout() == ["Manga(Volumes)", "comics"])
    }

    @Test func aLibraryAnArrangementLeavesOutGoesLast() async throws {
        try await refresh()
        _ = try catalog.storeLibraryArrangement([.library(13), .library(15)], sourceID: Self.sourceID)
        let stored = try catalog.fetchTaiyakuLibraries()
        #expect(stored.map(\.name) == ["Literature", "comics", "Volumes", "Raw"])
        #expect(Set(stored.map(\.sortOrder)).count == 4)
        #expect(stored.allSatisfy { $0.groupID == nil })
        #expect(try layout() == ["Literature", "comics", "Volumes", "Raw"])

        // Beside libraries the store lacks, the one left out still goes after the group.
        try await refresh(
            libraries: [Self.volumesLibrary, Self.library(13, "Literature", at: 1)],
            groups: [Self.manga]
        )
        _ = try catalog.storeLibraryArrangement(
            [.library(16), .group(LibraryArrangementGroup(id: 7, name: "Manga", libraries: [14, 11]))],
            sourceID: Self.sourceID
        )
        #expect(try layout() == ["Manga(Volumes)", "Literature"])
    }

    @Test func anArrangementLeavesAnotherSourceAlone() async throws {
        try await refresh()
        let other = "other"
        try catalog.upsertSources([Source(id: other, kind: .taiyaku, name: "Other")])
        let library = TaiyakuLibrary(id: "\(other):library:11", sourceID: other, remoteID: 11, name: "Volumes")
        try await catalog.upsertTaiyakuCatalog(
            sourceID: other,
            series: [],
            volumes: [],
            libraries: [library],
            seriesMemberships: [],
            volumeMemberships: []
        )
        let changed = try catalog.storeLibraryArrangement(
            [.group(LibraryArrangementGroup(id: 7, name: "Theirs", libraries: [11]))],
            sourceID: other
        )
        #expect(changed == [TaiyakuLibraryGroup.id(sourceID: other, remoteID: 7)])
        #expect(try catalog.fetchTaiyakuLibraries(sourceID: Self.sourceID) == Self.libraries)
        #expect(try catalog.fetchTaiyakuLibraryGroups(sourceID: Self.sourceID) == Self.groups)
        #expect(try catalog.fetchTaiyakuLibraryGroups(sourceID: other) == [Self.group(7, "Theirs", at: 0, sourceID: other)])

        try catalog.clearLibraryGroups(sourceID: other)
        #expect(try catalog.fetchTaiyakuLibraryGroups() == Self.groups)
    }

    // MARK: - Refreshes

    @Test func aRefreshReplacesTheGroups() async throws {
        let shared = Self.series("Shared")
        try await refresh(
            series: [shared],
            tiles: [Self.tile(shared, in: Self.volumesLibrary)],
            groupTiles: [Self.tile(shared, in: Self.manga), Self.tile(shared, in: Self.ebooks)]
        )
        let renamed = Self.group(7, "Comics and manga", at: 1)
        let moved = [Self.library(15, "comics", at: 0), Self.library(11, "Volumes", at: 1, in: renamed)]
        try await refresh(
            libraries: moved,
            groups: [renamed],
            series: [shared],
            tiles: [Self.tile(shared, in: Self.volumesLibrary)],
            groupTiles: [Self.tile(shared, in: renamed, volumeCount: 6)],
            arrangementIsCurrent: { true }
        )
        #expect(try catalog.fetchTaiyakuLibraries() == moved)
        #expect(try catalog.fetchTaiyakuLibraryGroups() == [renamed])
        #expect(try groupTile(renamed, shared).volumeCount == 6)
        #expect(try rowCount(of: "taiyaku_group_series") == 1)
    }

    @Test func aRefreshWithoutGroupsStoresNone() async throws {
        try await refresh()
        try await catalog.upsertTaiyakuCatalog(
            sourceID: Self.sourceID,
            series: [],
            volumes: [],
            libraries: Self.libraries,
            seriesMemberships: [],
            volumeMemberships: []
        )
        #expect(try catalog.fetchTaiyakuLibraryGroups().isEmpty)
        let stored = try catalog.fetchTaiyakuLibraries()
        #expect(stored.map(\.id) == Self.libraries.map(\.id))
        #expect(stored.allSatisfy { $0.groupID == nil })
    }

    @Test func aStaleArrangementIsKeptOutOfARefresh() async throws {
        let shared = Self.series("Shared")
        try await refresh(
            series: [shared],
            tiles: [Self.tile(shared, in: Self.volumesLibrary)],
            groupTiles: [Self.tile(shared, in: Self.manga, volumeCount: 4)]
        )
        let stale = Self.group(9, "Later", at: 0)
        let added = Self.series("Added")
        try await refresh(
            libraries: [
                Self.library(16, "Poetry", at: 0, in: stale),
                Self.library(14, "Light Novels", at: 1),
                Self.library(13, "Literature", at: 2),
                Self.library(15, "comics", at: 3, in: stale),
                Self.library(12, "Raw", at: 4),
                Self.library(11, "Volumes, renamed", at: 5),
            ],
            groups: [stale],
            series: [shared, added],
            tiles: [
                Self.tile(shared, in: Self.volumesLibrary, volumeCount: 2),
                Self.tile(added, in: Self.volumesLibrary),
            ],
            groupTiles: [Self.tile(shared, in: stale)],
            arrangementIsCurrent: { false }
        )

        #expect(try catalog.fetchTaiyakuLibraryGroups() == Self.groups)
        let stored = try catalog.fetchTaiyakuLibraries()
        #expect(stored.map(\.name) == ["Volumes, renamed", "Raw", "comics", "Literature", "Poetry", "Light Novels"])
        #expect(stored.prefix(4).map(\.sortOrder) == Self.libraries.map(\.sortOrder))
        #expect(stored.map(\.groupID) == Self.libraries.map(\.groupID) + [nil, nil])
        #expect(try groupTile(Self.manga, shared).volumeCount == 4)
        #expect(try rowCount(of: "taiyaku_group_series") == 1)
        #expect(try libraryTile(Self.volumesLibrary, shared).volumeCount == 2)
        #expect(try libraryTile(Self.volumesLibrary, added).id == added.id)
    }

    @Test func aNewLibraryGoesLastWhenAStaleRefreshDeletesOne() async throws {
        try await refresh()
        #expect(try layout() == ["Manga(Volumes, Raw)", "comics", "Ebooks(Literature)"])

        // comics, which stood above Ebooks, is gone and Poetry is new.
        try await refresh(
            libraries: [
                Self.library(16, "Poetry", at: 0),
                Self.volumesLibrary,
                Self.rawLibrary,
                Self.literatureLibrary,
            ],
            arrangementIsCurrent: { false }
        )

        #expect(try layout() == ["Manga(Volumes, Raw)", "Ebooks(Literature)", "Poetry"])
    }

    @Test func aRefreshLeavesOutTheSeriesOfAGroupItDoesNotList() async throws {
        let shared = Self.series("Shared")
        try await refresh(
            series: [shared],
            tiles: [Self.tile(shared, in: Self.volumesLibrary)],
            groupTiles: [
                Self.tile(shared, in: Self.group(9, "Later", at: 3)),
                Self.tile(shared, in: Self.manga, volumeCount: 4),
            ]
        )

        #expect(try groupTile(Self.manga, shared).volumeCount == 4)
        #expect(try rowCount(of: "taiyaku_group_series") == 1)
        #expect(try libraryTile(Self.volumesLibrary, shared).id == shared.id)
    }

    @Test func aSeriesListedTwiceInAGridIsStoredOnce() async throws {
        let shared = Self.series("Shared")
        try await refresh(
            series: [shared],
            groupTiles: [
                Self.tile(shared, in: Self.manga, volumeCount: 4, sortOrder: 0),
                Self.tile(shared, in: Self.manga, volumeCount: 5, sortOrder: 1),
            ]
        )

        #expect(try rowCount(of: "taiyaku_group_series") == 1)
        #expect(try groupTile(Self.manga, shared).volumeCount == 5)
    }

    @Test func anArrangementStoredDuringARefreshWins() async throws {
        try await refresh()
        let catalog = catalog
        let stored = DispatchSemaphore(value: 0)
        try await refresh(arrangementIsCurrent: {
            DispatchQueue.global().async {
                _ = try? catalog.storeLibraryArrangement([.library(15)], sourceID: Self.sourceID)
                stored.signal()
            }
            // Long enough for a store that nothing holds back.
            #expect(stored.wait(timeout: .now() + 0.2) == .timedOut)
            return true
        })
        for _ in 0..<400 where try !catalog.fetchTaiyakuLibraryGroups().isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try catalog.fetchTaiyakuLibraryGroups().isEmpty)
        #expect(try catalog.fetchTaiyakuLibraries().first?.name == "comics")
    }

    // MARK: - Replacing group grids

    @Test func replacingAGroupsSeriesLeavesTheRestAlone() async throws {
        let shared = Self.series("Shared", volumeCount: 9, unreadCount: 9)
        let gone = Self.series("Gone")
        try await refresh(
            series: [shared, gone],
            groupTiles: [Self.tile(gone, in: Self.manga), Self.tile(shared, in: Self.ebooks)]
        )
        let added = Self.series("Added", volumeCount: 2, unreadCount: 2)
        let deleted = Self.group(9, "Later", at: 3)
        let memberships = [
            Self.tile(shared, in: Self.manga, volumeCount: 4, sortOrder: 0),
            Self.tile(added, in: Self.manga, volumeCount: 2, sortOrder: 1),
            Self.tile(added, in: deleted),
        ]
        let replace = { [catalog] (shouldWrite: @escaping @Sendable () -> Bool) async throws in
            try await catalog.replaceGroupSeries(
                sourceID: Self.sourceID,
                groupIDs: [Self.manga.id, deleted.id],
                series: [Self.series("Shared", volumeCount: 4, unreadCount: 4), added],
                memberships: memberships,
                shouldWrite: shouldWrite
            )
        }

        // Overtaken after the rows are written and before they are committed.
        let checks = OSAllocatedUnfairLock(initialState: 0)
        await #expect(throws: CancellationError.self) {
            try await replace { checks.withLock { $0 += 1; return $0 == 1 } }
        }
        #expect(checks.withLock { $0 } == 2)
        #expect(try catalog.fetchSeries(taiyakuGroupID: Self.manga.id).map(\.id) == [gone.id])

        try await replace { true }
        #expect(try catalog.fetchSeries(taiyakuGroupID: Self.manga.id).map(\.volumeCount) == [4, 2])
        #expect(try catalog.fetchSeries(taiyakuGroupID: Self.ebooks.id).map(\.id) == [shared.id])
        #expect(try rowCount(of: "taiyaku_group_series") == 3)
        // The group's counts are its tile's alone.
        #expect(try catalog.fetchSeries().first { $0.id == shared.id }?.volumeCount == 9)
        #expect(try catalog.fetchSeries().map(\.id).contains(added.id))
    }

    // MARK: - Clearing

    @Test func clearingGroupsKeepsLibraries() async throws {
        let shared = Self.series("Shared")
        try await refresh(
            series: [shared],
            tiles: [Self.tile(shared, in: Self.volumesLibrary)],
            groupTiles: [Self.tile(shared, in: Self.manga)]
        )
        try catalog.clearLibraryGroups(sourceID: Self.sourceID)
        #expect(try catalog.fetchTaiyakuLibraryGroups().isEmpty)
        #expect(try rowCount(of: "taiyaku_group_series") == 0)
        let stored = try catalog.fetchTaiyakuLibraries()
        #expect(stored.map(\.id) == Self.libraries.map(\.id))
        #expect(stored.allSatisfy { $0.groupID == nil })
        #expect(try libraryTile(Self.volumesLibrary, shared).id == shared.id)
    }

    @Test func deletingASourceDeletesItsGroups() async throws {
        let shared = Self.series("Shared")
        try await refresh(series: [shared], groupTiles: [Self.tile(shared, in: Self.manga)])
        #expect(try rowCount(of: "taiyaku_library_groups") == 2)
        #expect(try rowCount(of: "taiyaku_group_series") == 1)
        try catalog.deleteSource(id: Self.sourceID)
        #expect(try rowCount(of: "taiyaku_library_groups") == 0)
        #expect(try rowCount(of: "taiyaku_group_series") == 0)
    }
}
