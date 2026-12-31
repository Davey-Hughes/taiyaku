import Foundation
import GRDB
import Testing
@testable import CoreModels
@testable import Storage

/// Which cards `fetchContinueReading` adds for the series that were read on this device. The rule itself has its cases
/// in `NextVolumeTests`.
struct ContinueNextVolumeStorageTests {
    private static let server = Source(id: "taiyaku", kind: .taiyaku, name: "Server")
    private static let opds = Source(id: "opds", kind: .opds, name: "OPDS")
    private static let local = Source(id: "local", kind: .local, name: "Imports")

    private let database: DatabaseManager
    private let catalog: CatalogStore
    private let progress: ProgressStore

    init() throws {
        database = try DatabaseManager.inMemory()
        catalog = CatalogStore(database: database)
        progress = ProgressStore(database: database)
        try catalog.upsertSources([Self.server, Self.opds, Self.local])
    }

    private static func series(_ name: String, in source: Source = server, volumeCount: Int = 3) -> Series {
        Series(id: "series-\(name)", sourceID: source.id, title: name, volumeCount: volumeCount, unreadCount: volumeCount)
    }

    private static func volume(
        _ name: String,
        _ number: Int,
        in source: Source = server,
        mediaKind: MediaKind = .comic,
        state: ServerReadState? = nil,
        place: ServerPlace? = nil
    ) -> Volume {
        Volume(
            id: "\(name)\(number)",
            sourceID: source.id,
            seriesID: "series-\(name)",
            title: "\(name) \(number)",
            volumeNumber: Double(number),
            mediaKind: mediaKind,
            remoteWorkID: source.kind == .taiyaku ? Int64(number) : nil,
            serverReadState: state,
            serverPlace: place
        )
    }

    /// Stores a series with volumes 1 to 3, called "A1" to "A3" for a series "A".
    private func store(
        _ name: String,
        in source: Source = server,
        states: [Int: ServerReadState] = [:],
        places: [Int: ServerPlace] = [:]
    ) throws {
        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [Self.series(name, in: source)],
            volumes: (1...3).map { Self.volume(name, $0, in: source, state: states[$0], place: places[$0]) },
            pruneMissing: false
        )
    }

    private func read(_ volumeID: String, at time: TimeInterval, finished: Bool = false) throws {
        try progress.saveProgress(
            ReadingProgress(
                volumeID: volumeID, editionKey: "default", pageIndex: finished ? 19 : 4, totalPages: 20,
                isCompleted: finished, updatedAt: Date(timeIntervalSince1970: time)
            ),
            needsSync: false
        )
    }

    private func row() throws -> [String] {
        try catalog.fetchContinueReading().map(\.id)
    }

    private func readHereAt(_ volumeID: String) throws -> Double? {
        try database.dbQueue.read { db in
            try Double.fetchOne(db, sql: "SELECT readHereAt FROM volumes WHERE id = ?", arguments: [volumeID])
        }
    }

    @Test(arguments: [server, opds, local])
    func aFinishedVolumeBringsUpTheNext(source: Source) throws {
        try store("A", in: source)
        #expect(try row().isEmpty)

        try read("A1", at: 10, finished: true)
        let cards = try catalog.fetchContinueReading()
        #expect(cards.map(\.id) == ["A2"])
        #expect(cards.first?.progress == nil)
    }

    @Test func suggestionsAndPartReadVolumesAreOrderedByTheLastRead() throws {
        for name in ["A", "B", "C"] {
            try store(name)
        }
        try read("A1", at: 30, finished: true)
        try read("B1", at: 20)
        try read("C1", at: 10, finished: true)

        #expect(try row() == ["A2", "B1", "C2"])
        #expect(try catalog.fetchContinueReading(limit: 2).map(\.id) == ["A2", "B1"])

        // The last read in the series counts, not that of the volume before the card.
        try store("D")
        try read("D1", at: 40, finished: true)
        try read("D2", at: 5, finished: true)
        #expect(try row() == ["D3", "A2", "B1", "C2"])
    }

    @Test func cardsOfOneDateAreOrderedByID() throws {
        for name in ["C", "A", "B"] {
            try store(name)
        }
        try read("C1", at: 10, finished: true)
        try read("B1", at: 10)
        try read("A1", at: 10, finished: true)
        #expect(try row() == ["A2", "B1", "C2"])
    }

    /// The row looks no further than it has to, and a series without a card must not count as one that has filled it.
    @Test func olderSeriesComeUpBehindManyWithoutACard() throws {
        for index in 0..<50 {
            let name = "N\(index)-"
            // Nothing is left to read in the even ones, and the next volume of the odd ones is not shown.
            try catalog.upsertCatalog(
                sourceID: Self.server.id,
                series: [Self.series(name)],
                volumes: [Self.volume(name, 1)] + (index.isMultiple(of: 2) ? [] : [Self.volume(name, 2, mediaKind: .epub)]),
                pruneMissing: false
            )
            try read(name + "1", at: Double(100 + index), finished: true)
        }
        try store("A")
        try read("A1", at: 10, finished: true)
        try store("B")
        try read("B1", at: 5)
        #expect(try row() == ["A2", "B1"])
        #expect(try catalog.fetchContinueReading(limit: 1).map(\.id) == ["A2"])
    }

    /// Series of one date, without a card and part-read are mixed, so that each length ends in another place.
    @Test func aShortRowIsTheStartOfALongOne() throws {
        for index in 0..<40 {
            // The IDs go against the order in which the series are stored.
            let name = "S\(90 - index)-"
            try store(name)
            let time = Double(100 - index / 5)
            switch index % 4 {
            case 0: try read(name + "1", at: time)
            case 1: try read(name + "3", at: time, finished: true)
            default: try read(name + "1", at: time, finished: true)
            }
        }
        let whole = try catalog.fetchContinueReading(limit: 1_000).map(\.id)
        #expect(whole.count == 30)
        for limit in 1...31 {
            #expect(try catalog.fetchContinueReading(limit: limit).map(\.id) == Array(whole.prefix(limit)), "limit \(limit)")
        }
    }

    /// SQLite tells apart what Swift holds to be the same text, and the IDs of an OPDS server come as it writes them.
    @Test(arguments: [true, false])
    func seriesWhoseIDsDifferOnlyInCompositionBothComeUp(hasOneBetween: Bool) throws {
        let composed = "Caf\u{E9}", decomposed = "Cafe\u{301}"
        #expect(composed == decomposed)
        for (name, time) in [(composed, 20.0), (decomposed, 10.0)] {
            try store(name, in: Self.opds)
            try read(name + "1", at: time, finished: true)
        }
        try store("D", in: Self.opds)
        try read("D1", at: hasOneBetween ? 15 : 5, finished: true)

        let expected = hasOneBetween ? [composed + "2", "D2", decomposed + "2"] : [composed + "2", decomposed + "2", "D2"]
        #expect(try row().map { Array($0.utf8) } == expected.map { Array($0.utf8) })
    }

    @Test func aSeriesReadOnlyElsewhereDoesNotComeUp() throws {
        try store("A", states: [1: .finished])
        #expect(try row().isEmpty)

        try catalog.setReadHere(Date(timeIntervalSince1970: 10), forVolumeID: "A1")
        #expect(try row() == ["A2"])
        try catalog.setReadHere(nil, forVolumeID: "A1")
        #expect(try row().isEmpty)
    }

    @Test func volumesFinishedElsewhereCount() throws {
        try store("A", states: [2: .finished])
        try read("A1", at: 10, finished: true)
        #expect(try row() == ["A3"])
    }

    /// Of a volume's places the newest one says whether it is finished, here as in `Volume.isFinished`.
    @Test func theNewestPlaceOfAVolumeDecides() throws {
        try store("A", states: [1: .finished])
        try read("A1", at: 10, finished: true)
        try progress.saveProgress(
            ReadingProgress(
                volumeID: "A1", editionKey: "other", pageIndex: 3, totalPages: 20, isCompleted: false,
                updatedAt: Date(timeIntervalSince1970: 20)
            )
        )
        #expect(try row() == ["A1"])

        try read("A1", at: 30, finished: true)
        #expect(try row() == ["A2"])
    }

    @Test func aPlaceThatOnlyTheServerHasIsTheCard() throws {
        let place = ServerPlace(page: 19, percent: 40)
        try store("A", states: [2: .inProgress], places: [2: place])
        try read("A1", at: 10, finished: true)

        let cards = try catalog.fetchContinueReading()
        #expect(cards.map(\.id) == ["A2"])
        #expect(cards.first?.serverPlace == place)
        #expect(cards.first?.progress == nil)

        // Also above a volume that is still to be read.
        try store("B", states: [3: .inProgress])
        try read("B1", at: 5, finished: true)
        #expect(try row() == ["A2", "B3"])
    }

    @Test func theNextVolumeHasToBeInTheLibraryShown() async throws {
        func library(_ remoteID: Int, in group: TaiyakuLibraryGroup) -> TaiyakuLibrary {
            TaiyakuLibrary(
                id: "library-\(remoteID)", sourceID: Self.server.id, remoteID: remoteID, name: "Library \(remoteID)",
                scanned: true, sortOrder: remoteID, groupID: group.id
            )
        }
        let groups = [1, 2].map {
            TaiyakuLibraryGroup(
                id: TaiyakuLibraryGroup.id(sourceID: Self.server.id, remoteID: $0), sourceID: Self.server.id,
                remoteID: $0, name: "Group \($0)", position: $0
            )
        }
        let shown = library(1, in: groups[0])
        let other = library(2, in: groups[1])
        let series = Self.series("A")
        let volumes = (1...3).map { Self.volume("A", $0) }
        try await catalog.upsertTaiyakuCatalog(
            sourceID: Self.server.id,
            series: [series],
            volumes: volumes,
            libraries: [shown, other],
            seriesMemberships: [shown, other].map {
                TaiyakuLibrarySeriesMembership(
                    libraryID: $0.id, seriesID: series.id, sourceID: Self.server.id, volumeCount: 3, unreadCount: 3
                )
            },
            volumeMemberships: [(shown, volumes[0]), (other, volumes[1]), (shown, volumes[2])].map {
                TaiyakuLibraryVolumeMembership(libraryID: $0.0.id, volumeID: $0.1.id, sourceID: Self.server.id)
            },
            groups: groups
        )
        try read("A1", at: 10, finished: true)

        #expect(try catalog.fetchContinueReading(taiyakuLibraryID: shown.id).isEmpty)
        #expect(try catalog.fetchContinueReading(taiyakuGroupID: groups[0].id).isEmpty)
        #expect(try catalog.fetchContinueReading(taiyakuLibraryID: other.id).map(\.id) == ["A2"])
        #expect(try catalog.fetchContinueReading(taiyakuGroupID: groups[1].id).map(\.id) == ["A2"])
        #expect(try catalog.fetchContinueReading(sourceID: Self.server.id).map(\.id) == ["A2"])
        #expect(try catalog.fetchContinueReading(sourceID: Self.opds.id).isEmpty)
    }

    @Test func theNextVolumeHasToBeInTheOPDSLibraryShown() async throws {
        let holding = OPDSLibrary(sourceID: Self.opds.id, remoteKey: "1", name: "Holding", sortOrder: 0)
        let other = OPDSLibrary(sourceID: Self.opds.id, remoteKey: "2", name: "Other", sortOrder: 1)
        let series = Self.series("A", in: Self.opds)
        try await catalog.addCrawled(
            series: [series],
            volumes: (1...3).map { Self.volume("A", $0, in: Self.opds) },
            sourceID: Self.opds.id,
            isComplete: true,
            libraries: [holding, other],
            seriesLibraryIDs: [series.id: [holding.id]]
        )
        try read("A1", at: 10, finished: true)

        #expect(try catalog.fetchContinueReading(opdsLibraryID: holding.id).map(\.id) == ["A2"])
        #expect(try catalog.fetchContinueReading(opdsLibraryID: other.id).isEmpty)
    }

    @Test func volumesWithoutANumberFollowTheOrderOfTheSeriesPage() throws {
        let volumes = ["#1", "#2", "#10"].map {
            Volume(id: $0, sourceID: Self.local.id, seriesID: "series-A", title: $0)
        }
        try catalog.upsertCatalog(sourceID: Self.local.id, series: [Self.series("A", in: Self.local)], volumes: volumes)
        for (time, volume) in volumes.enumerated() {
            try read(volume.id, at: TimeInterval(time), finished: true)
            #expect(try row() == volumes.dropFirst(time + 1).prefix(1).map(\.id))
        }
        #expect(try catalog.nextVolume(inSeries: "series-A") == .noneKnown)
    }

    @Test func aBookComesUpOnlyWhereBooksAreShown() throws {
        try catalog.upsertCatalog(
            sourceID: Self.server.id,
            series: [Self.series("A")],
            volumes: [Self.volume("A", 1), Self.volume("A", 2, mediaKind: .epub), Self.volume("A", 3)]
        )
        try read("A1", at: 10, finished: true)
        #expect(try catalog.fetchContinueReading(includeEPUB: false).isEmpty)
        #expect(try catalog.fetchContinueReading(includeEPUB: true).map(\.id) == ["A2"])
    }

    @Test func downloadedShowsOnlyADownloadedNextVolume() throws {
        try store("A")
        try read("A1", at: 10, finished: true)
        let downloads = DownloadStore(database: database)
        func download(_ volumeID: String) throws {
            try downloads.updateState(
                sourceID: Self.server.id, volumeID: volumeID, editionKey: "default",
                state: .completed(localPath: "\(volumeID).cbz", byteSize: 1)
            )
        }

        try download("A3")
        #expect(try catalog.fetchContinueReading(statusFilter: .downloaded).isEmpty)
        try download("A2")
        #expect(try catalog.fetchContinueReading(statusFilter: .downloaded).map(\.id) == ["A2"])
    }

    @Test func aFinishFromTheServerKeepsTheDate() throws {
        try store("A")
        try store("B")
        try store("C")
        try read("B1", at: 30)
        try read("A1", at: 20)
        try read("C1", at: 10)

        try catalog.setServerReadState(.finished, forVolumeID: "A1")
        _ = try progress.reconcileServerReadStates([("A1", .finished)])
        #expect(try progress.fetchProgress(volumeID: "A1").isEmpty)
        #expect(try row() == ["B1", "A2", "C1"])

        // An older place that the server finishes later does not take the date back.
        try catalog.setReadHere(Date(timeIntervalSince1970: 40), forVolumeID: "A1")
        try read("A1", at: 25)
        _ = try progress.reconcileServerReadStates([("A1", .finished)])
        #expect(try readHereAt("A1") == 40)
        #expect(try row() == ["A2", "B1", "C1"])
    }

    @Test func aPlaceThatTheServerNoLongerHasKeepsItsDate() throws {
        try store("A", states: [1: .finished])
        try store("B")
        try read("B1", at: 30)
        try read("A1", at: 40, finished: true)
        func prune() throws -> [String] {
            try progress.pruneSyncedEditions(
                volumeID: "A1", inSidecarEditions: ["default", "other"], absentFromRemoteEditions: ["other"]
            )
        }

        #expect(try prune() == ["default"])
        #expect(try readHereAt("A1") == 40)
        #expect(try row() == ["A2", "B1"])

        try read("A1", at: 20, finished: true)
        #expect(try prune() == ["default"])
        #expect(try readHereAt("A1") == 40)
        // With nothing to delete, nothing is dated.
        #expect(try prune().isEmpty)
        #expect(try readHereAt("A1") == 40)
        #expect(try readHereAt("B1") == nil)
    }

    @Test func anUnreadMarkFromTheServerClearsTheDate() throws {
        // Volume 2 is finished elsewhere, so a date left behind would bring up volume 3.
        try store("A", states: [2: .finished])
        try read("A1", at: 20)
        try catalog.setReadHere(Date(timeIntervalSince1970: 10), forVolumeID: "A1")

        try catalog.setServerReadState(.unread, forVolumeID: "A1")
        _ = try progress.reconcileServerReadStates([("A1", .unread)])
        #expect(try readHereAt("A1") == nil)
        #expect(try row().isEmpty)

        // With no place left to delete, the date goes all the same.
        try catalog.setReadHere(Date(timeIntervalSince1970: 10), forVolumeID: "A1")
        _ = try progress.reconcileServerReadStates([("A1", .unread)])
        #expect(try readHereAt("A1") == nil)
    }

    /// A refresh writes every volume's row again, and a change of the password forgets what the server said.
    @Test func onlyAnUnreadMarkClearsTheDate() async throws {
        let series = Self.series("A")
        let volumes = (1...3).map { Self.volume("A", $0, state: $0 == 1 ? .finished : .unread) }
        let refreshes: [(String, () async throws -> Void)] = [
            ("the catalog", {
                try catalog.upsertCatalog(
                    sourceID: Self.server.id, series: [series], volumes: volumes, volumeServerReadStateUpdate: .replaceFromServer
                )
            }),
            ("a Taiyaku catalog", {
                try await catalog.upsertTaiyakuCatalog(
                    sourceID: Self.server.id, series: [series], volumes: volumes, libraries: [], seriesMemberships: [],
                    volumeMemberships: []
                )
            }),
            ("the series", {
                try catalog.upsertSeriesDetail(sourceID: Self.server.id, series: series, volumes: volumes)
            }),
            ("the read states", {
                _ = try progress.reconcileServerReadStates(volumes.map { ($0.id, $0.serverReadState) })
            }),
            ("the account", {
                try catalog.clearServerReadState(forSourceID: Self.server.id, clearRemoteWorkIDs: true)
            }),
        ]
        try store("A", states: [1: .finished])
        try catalog.setReadHere(Date(timeIntervalSince1970: 10), forVolumeID: "A1")
        for (name, refresh) in refreshes {
            try await refresh()
            #expect(try readHereAt("A1") == 10, "\(name)")
        }
    }

    @Test func nextVolumeNeedsNoDate() throws {
        try store("A", states: [1: .finished])
        #expect(try catalog.nextVolume(inSeries: "series-A") == .upNext(volumeID: "A2"))
        try read("A3", at: 10, finished: true)
        #expect(try catalog.nextVolume(inSeries: "series-A") == .noneKnown)
        try read("A3", at: 20)
        #expect(try catalog.nextVolume(inSeries: "series-A") == nil)
        #expect(try catalog.nextVolume(inSeries: "unknown") == nil)
    }

    @Test func theSeriesToAskForAreThoseReadHere() throws {
        // Each series is read a second later than the one before it.
        var time = 0.0
        func add(_ name: String, listed: Int = 3, states: [Int: ServerReadState], in source: Source = Self.server) throws {
            try store(name, in: source, states: states)
            try catalog.upsertCatalog(
                sourceID: source.id, series: [Self.series(name, in: source, volumeCount: listed)], volumes: [],
                pruneMissing: false
            )
            time += 1
            try read(name + "1", at: time, finished: true)
        }
        try add("Next", states: [:])
        try add("Elsewhere", states: [3: .inProgress])
        try add("ReadToTheEnd", states: [3: .finished])
        try add("Grown", listed: 4, states: [3: .finished])
        try add("Shrunk", listed: 2, states: [3: .finished])
        try add("OfAnotherSource", states: [:], in: Self.opds)
        // The row has it already, but it can have been finished elsewhere.
        try add("PartRead", states: [:])
        try read("PartRead2", at: 10)
        // Marked read here, before a new password made the app forget what the server said.
        try store("Forgotten")
        try catalog.setReadHere(Date(timeIntervalSince1970: 11), forVolumeID: "Forgotten1")
        // Read only elsewhere, so it does not come up.
        try store("Undated", states: [1: .finished])

        func asked(limit: Int = 20, except openSeriesID: String? = nil) throws -> [String] {
            try catalog.seriesToAskForNextVolume(sourceID: Self.server.id, except: openSeriesID, limit: limit).map(\.title)
        }
        let expected = ["Forgotten", "PartRead", "Shrunk", "Grown", "Elsewhere", "Next"]
        #expect(try asked() == expected)
        // The series that are passed over do not count toward the limit.
        for limit in 0...6 {
            #expect(try asked(limit: limit) == Array(expected.prefix(limit)))
        }
        #expect(try asked(limit: 2, except: "series-PartRead") == ["Forgotten", "Shrunk"])
    }

    @Test func aRecountCanKeepTheCountOfTheServer() throws {
        func counts(keepsVolumeCount: Bool) throws -> [Int] {
            try catalog.recalculateUnreadCount(seriesID: "series-A", keepsVolumeCount: keepsVolumeCount)
            let series = try #require(try catalog.fetchSeries(sourceID: Self.server.id).first)
            return [series.volumeCount, series.unreadCount]
        }
        try store("A", states: [1: .finished, 2: .finished, 3: .finished])
        // What is counted and not stored is unread, and of what is stored and not counted nothing is.
        for (listed, unread) in [(5, 2), (3, 0), (2, 0)] {
            try catalog.upsertCatalog(
                sourceID: Self.server.id, series: [Self.series("A", volumeCount: listed)], volumes: [], pruneMissing: false
            )
            #expect(try counts(keepsVolumeCount: true) == [listed, unread])
        }
        #expect(try counts(keepsVolumeCount: false) == [3, 0])
    }

    /// The list of series has all there is to know of a book that is in no series.
    @Test func aBookInNoSeriesIsNotAskedFor() throws {
        var book = Self.series("A")
        book.itemKind = .book
        try catalog.upsertCatalog(
            sourceID: Self.server.id, series: [book], volumes: [Self.volume("A", 1, state: .inProgress)]
        )
        try catalog.setReadHere(Date(timeIntervalSince1970: 10), forVolumeID: "A1")
        #expect(try row() == ["A1"])
        #expect(try catalog.seriesToAskForNextVolume(sourceID: Self.server.id).isEmpty)
    }

    @Test func theMigrationAddsTheColumnOnce() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v22-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // A database can already have the column; adding it twice would fail the migration.
        for hasColumn in [false, true] {
            let dbURL = tempDir.appendingPathComponent("pre-v22-\(hasColumn).sqlite")
            do {
                let db = try DatabaseManager.onDisk(url: dbURL)
                let catalog = CatalogStore(database: db)
                try catalog.upsertSources([Self.server])
                try catalog.upsertCatalog(sourceID: Self.server.id, series: [Self.series("A")], volumes: [Self.volume("A", 1)])
                try db.dbQueue.write { db in
                    if !hasColumn {
                        try db.execute(sql: "DROP INDEX idx_volumes_readHere")
                        try db.execute(sql: "ALTER TABLE volumes DROP COLUMN readHereAt")
                    }
                    try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v22_volume_read_here'")
                }
            }

            for _ in 1...2 {
                let migrated = try DatabaseManager.onDisk(url: dbURL)
                let stored = try migrated.dbQueue.read { db in
                    try Row.fetchAll(db, sql: "SELECT id, readHereAt FROM volumes")
                }
                #expect(stored.map { $0["id"] as String } == ["A1"])
                #expect(stored.allSatisfy { ($0["readHereAt"] as Double?) == nil })
                // The look-up of the dates goes by the index, not through all volumes.
                let plan = try migrated.dbQueue.read { db in
                    try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + CatalogStore.readSeriesSQL).map { $0["detail"] as String }
                }
                #expect(plan.filter { $0.hasPrefix("SCAN volumes") } == ["SCAN volumes USING INDEX idx_volumes_readHere"], "\(plan)")
            }
        }
    }
}
