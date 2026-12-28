import Foundation
import GRDB
import Testing
@testable import CoreModels
@testable import Storage

struct OPDSEntryStoreTests {
    private static let sourceID = "opds-1"
    private static let first = Date(timeIntervalSince1970: 1_000)
    private static let second = Date(timeIntervalSince1970: 2_000)

    private let database: DatabaseManager
    private let catalog: CatalogStore

    init() throws {
        database = try DatabaseManager.inMemory()
        catalog = CatalogStore(database: database)
        try catalog.upsertSources([Self.source])
    }

    private static let source = Source(
        id: sourceID, kind: .opds, name: "Catalog", baseURL: URL(string: "https://books.example/opds")
    )

    private static func address(_ key: String) -> String {
        "https://books.example/opds/series/\(key)"
    }

    private static func entry(
        _ key: String, in libraryID: String = "", title: String? = nil, updated: String? = "2026-12-01", count: Int? = nil
    ) -> OPDSSeriesEntry {
        OPDSSeriesEntry(libraryID: libraryID, address: address(key), title: title ?? key, updated: updated, count: count)
    }

    private static func reading(_ entry: OPDSSeriesEntry, _ volumeIDs: Set<String>, isWhole: Bool = true) -> OPDSSeriesReading {
        OPDSSeriesReading(entry: entry, volumeIDs: volumeIDs, isWhole: isWhole)
    }

    /// Puts volumes in the library under the IDs given.
    private static func addVolumes(_ ids: [String], to catalog: CatalogStore) throws {
        let series = Series(id: "\(sourceID):series:all", sourceID: sourceID, title: "All")
        try catalog.upsertCatalog(
            sourceID: sourceID, series: [series],
            volumes: ids.map { Volume(id: $0, sourceID: sourceID, seriesID: series.id, title: $0) }
        )
    }

    /// Stores readings of a crawl that gave the volumes the IDs that they have in the library.
    private func store(
        _ readings: [OPDSSeriesReading], unchanged: Set<OPDSSeriesEntry> = [], others: Set<String> = [],
        isFull: Bool = true, at date: Date = first
    ) async throws {
        let found = readings.reduce(into: others) { $0.formUnion($1.volumeIDs) }
        try await catalog.storeOPDSReadings(
            readings, unchanged: unchanged, otherVolumeIDs: others,
            ids: Dictionary(uniqueKeysWithValues: found.map { ($0, $0) }),
            sourceID: Self.sourceID, isFull: isFull, at: date
        )
    }

    private func stored(_ key: String, in libraryID: String = "") async throws -> StoredOPDSEntry? {
        try await catalog.opdsEntries(sourceID: Self.sourceID).first {
            $0.entry.address == Self.address(key) && $0.entry.libraryID == libraryID
        }
    }

    private struct Sighting: Equatable {
        var address: String?
        var foundAt: Double
        var goneAt: Double?
    }

    private func sightings() async throws -> [String: Sighting] {
        try await database.dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM opds_volume_sightings")
            return Dictionary(uniqueKeysWithValues: rows.map {
                ($0["volumeID"], Sighting(address: $0["address"], foundAt: $0["foundAt"], goneAt: $0["goneAt"]))
            })
        }
    }

    // MARK: - Entries

    @Test func roundTrip() async throws {
        try Self.addVolumes(["a-1", "a-2", "kept", "loose"], to: catalog)
        let manga = Self.entry("a", in: "manga", title: "A", updated: "2026-12-01T10:00:00+01:00", count: 2)
        let comics = Self.entry("a", in: "comics", title: "A in comics", updated: nil)
        let empty = Self.entry("b")
        // The crawl's "new" is the volume "kept", and its "a-1 again" is "a-1", which the readings have. One of its
        // volumes in no series is gone by now.
        try await catalog.storeOPDSReadings(
            [
                Self.reading(manga, ["a-1", "a-2", "new"]),
                Self.reading(comics, ["a-1", "a-2", "new"]),
                Self.reading(empty, []),
            ],
            otherVolumeIDs: ["loose", "a-1 again", "gone too"],
            ids: [
                "a-1": "a-1", "a-1 again": "a-1", "a-2": "a-2", "new": "kept", "loose": "loose", "gone too": "gone too",
            ],
            sourceID: Self.sourceID, isFull: true, at: Self.first
        )

        let entries = try await catalog.opdsEntries(sourceID: Self.sourceID)
        #expect(Set(entries.map(\.entry)) == [manga, comics, empty])
        #expect(entries.count == 3)
        #expect(entries.allSatisfy { $0.booksReadAt == Self.first })
        #expect(try await stored("a", in: "manga")?.volumeIDs == ["a-1", "a-2", "kept"])
        #expect(try await stored("a", in: "comics")?.volumeIDs == ["a-1", "a-2", "kept"])
        #expect(try await stored("b")?.volumeIDs == [])
        let sightings = try await sightings()
        #expect(Set(sightings.keys) == ["a-1", "a-2", "kept", "loose"])
        #expect(sightings["loose"] == Sighting(foundAt: 1_000))
        #expect(try await catalog.opdsEntries(sourceID: "another").isEmpty)

        // The next one replaces all that the entry said.
        let renamed = Self.entry("a", in: "manga", title: "A again", updated: "2026-12-02", count: 3)
        try await store([Self.reading(renamed, ["a-1"])], isFull: false, at: Self.second)
        #expect(try await stored("a", in: "manga")?.entry == renamed)
        #expect(try await stored("a", in: "manga")?.booksReadAt == Self.second)
    }

    @Test func notWholeStaysDue() async throws {
        try Self.addVolumes(["a-1", "b-1", "b-2"], to: catalog)
        try await store([
            Self.reading(Self.entry("a"), ["a-1"], isWhole: false), Self.reading(Self.entry("b"), ["b-1"]),
        ])
        #expect(try await stored("a")?.booksReadAt == nil)
        #expect(try await stored("a")?.volumeIDs == ["a-1"])
        #expect(try await stored("b")?.booksReadAt == Self.first)

        // One that was read to the end before is due again.
        try await store([Self.reading(Self.entry("b"), ["b-1", "b-2"], isWhole: false)], isFull: false, at: Self.second)
        let due = try #require(try await stored("b"))
        #expect(due.booksReadAt == nil)
        #expect(due.volumeIDs == ["b-1", "b-2"])
    }

    @Test func volumeThatWasNotStoredLeavesItsSeriesDue() async throws {
        try Self.addVolumes(["a-1", "a-2", "b-1"], to: catalog)
        try await store([Self.reading(Self.entry("a"), ["a-1"]), Self.reading(Self.entry("b"), ["b-1"])])

        // The crawl had "a-3" too, and `ids` does not.
        try await catalog.storeOPDSReadings(
            [Self.reading(Self.entry("a"), ["a-1", "a-2", "a-3"]), Self.reading(Self.entry("b"), ["b-1"])],
            otherVolumeIDs: [], ids: ["a-1": "a-1", "a-2": "a-2", "b-1": "b-1"],
            sourceID: Self.sourceID, isFull: true, at: Self.second
        )
        let due = try #require(try await stored("a"))
        #expect(due.booksReadAt == nil)
        #expect(due.volumeIDs == ["a-1", "a-2"])
        #expect(try await stored("b")?.booksReadAt == Self.second)
    }

    @Test func volumeGoneFromTheLibraryLeavesItsSeriesDue() async throws {
        try Self.addVolumes(["a-1", "a-2", "b-1"], to: catalog)
        try await store([Self.reading(Self.entry("a"), ["a-1"]), Self.reading(Self.entry("b"), ["b-1"])])

        // The library had "a-3" when the crawl was stored, and has it no longer.
        try await store(
            [Self.reading(Self.entry("a"), ["a-1", "a-2", "a-3"]), Self.reading(Self.entry("b"), ["b-1"])],
            at: Self.second
        )
        let due = try #require(try await stored("a"))
        #expect(due.booksReadAt == nil)
        #expect(due.volumeIDs == ["a-1", "a-2"])
        #expect(try await stored("b")?.booksReadAt == Self.second)
    }

    @Test func cutOffLeavesTheRestDue() async throws {
        final class Save: @unchecked Sendable { var task: Task<Void, any Error>? }
        // The books of the first series fill a step, so that the second is in the next one.
        let many = Set((1...200).map { "a-\($0)" })
        try Self.addVolumes(many + ["b-1", "b-2"], to: catalog)
        let (oldA, oldB, oldGone) = (Self.entry("a"), Self.entry("b"), Self.entry("gone"))
        try await store([
            Self.reading(oldA, []), Self.reading(oldB, ["b-1"], isWhole: false), Self.reading(oldGone, []),
        ])

        let (newA, newB) = (Self.entry("a", updated: "2026-12-02"), Self.entry("b", updated: "2026-12-02"))
        let save = Save()
        let addressOfB = newB.address
        try await database.dbQueue.write { db in
            db.trace { event in
                if case .statement(let statement) = event, statement.sql.contains("INSERT INTO opds_series_entries"),
                   statement.expandedSQL.contains(addressOfB)
                {
                    save.task?.cancel()
                }
            }
        }
        let (start, begin) = AsyncStream.makeStream(of: Void.self)
        save.task = Task {
            for await _ in start { break }
            try await store([Self.reading(newA, many), Self.reading(newB, ["b-1", "b-2"])], at: Self.second)
        }
        begin.yield()
        let task = try #require(save.task)
        await #expect(throws: CancellationError.self) { try await task.value }

        let reached = try #require(try await stored("a"))
        #expect(reached.entry == newA)
        #expect(reached.booksReadAt == Self.second)
        #expect(reached.volumeIDs == many)
        let rest = try #require(try await stored("b"))
        #expect(rest.entry == oldB)
        #expect(rest.booksReadAt == nil)
        #expect(rest.volumeIDs == ["b-1"])
        #expect(try await stored("gone")?.entry == oldGone)
    }

    /// A series goes into one step with all of its books, however many they are.
    @Test func seriesLargerThanAStep() async throws {
        let many = Set((1...450).map { "b-\($0)" })
        try Self.addVolumes(["a-1", "c-1"] + many, to: catalog)
        try await store([
            Self.reading(Self.entry("a"), ["a-1"]), Self.reading(Self.entry("b"), many),
            Self.reading(Self.entry("c"), ["c-1"]),
        ])
        for (key, books) in ["a": ["a-1"], "b": many, "c": ["c-1"]] {
            let entry = try #require(try await stored(key))
            #expect(entry.volumeIDs == books, "\(key)")
            #expect(entry.booksReadAt == Self.first, "\(key)")
        }
        let sightings = try await sightings()
        #expect(sightings.count == 452)
        #expect(many.allSatisfy { sightings[$0] == Sighting(address: Self.address("b"), foundAt: 1_000) })
    }

    @Test func fullStoreRemovesOldEntries() async throws {
        try Self.addVolumes(["a-1", "b-1"], to: catalog)
        let other = Source(id: "opds-2", kind: .opds, name: "Another", baseURL: URL(string: "https://other.example/opds"))
        try catalog.upsertSources([other])
        try await catalog.storeOPDSReadings(
            [Self.reading(Self.entry("b"), [])], otherVolumeIDs: [], ids: [:], sourceID: other.id, isFull: true,
            at: Self.first
        )
        let kept = Self.reading(Self.entry("a", in: "manga"), ["a-1"])
        try await store([
            kept, Self.reading(Self.entry("a", in: "comics"), ["a-1"]), Self.reading(Self.entry("b"), ["b-1"]),
        ])

        try await store([kept], isFull: false, at: Self.second)
        #expect(try await catalog.opdsEntries(sourceID: Self.sourceID).count == 3)

        try await store([kept], isFull: true, at: Self.second)
        #expect(try await catalog.opdsEntries(sourceID: Self.sourceID).map(\.entry) == [kept.entry])
        #expect(try await catalog.opdsEntries(sourceID: other.id).count == 1)
        #expect(try await sightings()["b-1"] == Sighting(address: Self.address("b"), foundAt: 1_000))
    }

    /// For a source whose crawls are never full.
    @Test func storeThatIsNotFullRemovesEntriesNotListedForTwoWeeks() async throws {
        try Self.addVolumes(["a-1", "b-1", "c-1"], to: catalog)
        let other = Source(id: "opds-2", kind: .opds, name: "Another", baseURL: URL(string: "https://other.example/opds"))
        try catalog.upsertSources([other])
        try await catalog.storeOPDSReadings(
            [Self.reading(Self.entry("c"), [])], otherVolumeIDs: [], ids: [:], sourceID: other.id, isFull: true,
            at: Self.first
        )
        let (a, b) = (Self.reading(Self.entry("a"), ["a-1"]), Self.reading(Self.entry("b"), ["b-1"]))
        try await store([a, b, Self.reading(Self.entry("c"), ["c-1"])])
        func titles(after readings: [OPDSSeriesReading], day: Double) async throws -> [String] {
            try await store(readings, isFull: false, at: Self.first.addingTimeInterval(day * 86_400))
            return try await catalog.opdsEntries(sourceID: Self.sourceID).map(\.entry.title)
        }

        // Listed counts, also when the lists of the series were not read to the end.
        #expect(try await titles(after: [a, Self.reading(Self.entry("b"), ["b-1"], isWhole: false)], day: 5) == ["a", "b", "c"])
        #expect(try await titles(after: [a], day: 13.9) == ["a", "b", "c"])
        #expect(try await titles(after: [a], day: 14.1) == ["a", "b"])
        #expect(try await titles(after: [], day: 19.1) == ["a"])
        #expect(try await catalog.opdsEntries(sourceID: other.id).count == 1)
        #expect(try await sightings()["c-1"] == Sighting(address: Self.address("c"), foundAt: 1_000))
    }

    /// More of them than a step takes.
    @Test func entriesLeftOutAsUnchangedCountAsListed() async throws {
        func reading(_ key: String, in library: String = "") -> OPDSSeriesReading { Self.reading(Self.entry(key, in: library), []) }
        let kept = (1...450).map { reading("a\($0)") } + [reading("b", in: "manga")]
        try await store(kept + [reading("b", in: "comics"), reading("c")])
        let later = Self.first.addingTimeInterval(15 * 86_400)
        try await store([reading("new")], unchanged: Set(kept.map(\.entry)), isFull: false, at: later)
        let stored = try await catalog.opdsEntries(sourceID: Self.sourceID)
        #expect(Set(stored.map(\.entry)) == Set(kept.map(\.entry) + [Self.entry("new")]))
        // They were not read again.
        #expect(stored.allSatisfy { $0.booksReadAt == ($0.entry.title == "new" ? later : Self.first) })
    }

    /// Nearly every refresh finds nearly every volume where it was.
    @Test func unchangedStoreWritesOnlyTheEntries() async throws {
        try Self.addVolumes((1...30).map { "a-\($0)" } + ["shared", "loose"], to: catalog)
        let readings = [
            Self.reading(Self.entry("a"), Set((1...30).map { "a-\($0)" } + ["shared"])),
            Self.reading(Self.entry("b"), ["shared"]),
        ]
        func rowsWritten(isFull: Bool, at date: Date = Self.second) async throws -> Int {
            let before = try await database.dbQueue.read { $0.totalChangesCount }
            try await store(readings, others: ["loose"], isFull: isFull, at: date)
            return try await database.dbQueue.read { $0.totalChangesCount } - before
        }
        #expect(try await rowsWritten(isFull: true, at: Self.first) == 34)
        #expect(try await rowsWritten(isFull: true) == 2)
        #expect(try await rowsWritten(isFull: false) == 2)
        #expect(try await stored("a")?.booksReadAt == Self.second)
    }

    /// The source can be on another server from then on, and the address of a series on the one before is no use there.
    @Test func deletedEntriesTakeTheirAddressesAlong() async throws {
        try Self.addVolumes(["a-1", "loose"], to: catalog)
        try await store([Self.reading(Self.entry("a"), ["a-1"])], others: ["loose"])
        try await database.dbQueue.write { try $0.execute(sql: "UPDATE opds_volume_sightings SET goneAt = 1500") }
        let before = try await sightings()
        #expect(before["a-1"] == Sighting(address: Self.address("a"), foundAt: 1_000, goneAt: 1_500))

        try catalog.deleteOPDSEntries(sourceID: "another")
        #expect(try await catalog.opdsEntries(sourceID: Self.sourceID).count == 1)
        #expect(try await sightings() == before)
        try catalog.deleteOPDSEntries(sourceID: Self.sourceID)
        #expect(try await catalog.opdsEntries(sourceID: Self.sourceID).isEmpty)
        #expect(try await sightings() == ["a-1": Sighting(foundAt: 1_000), "loose": Sighting(foundAt: 1_000)])
    }

    // MARK: - Sightings

    @Test func volumeKeepsItsFirstSighting() async throws {
        try Self.addVolumes(["shared", "loose"], to: catalog)
        let (a, b, c) = (Self.address("a"), Self.address("b"), Self.address("c"))
        func read(_ keys: [String], others: Set<String> = [], at date: Date = Self.second) async throws -> [String: Sighting] {
            try await store(keys.map { Self.reading(Self.entry($0), ["shared"]) }, others: others, at: date)
            return try await sightings()
        }

        var found = try await read(["b", "c"], others: ["loose"], at: Self.first)
        #expect(found == ["shared": Sighting(address: b, foundAt: 1_000), "loose": Sighting(foundAt: 1_000)])

        try await database.dbQueue.write { try $0.execute(sql: "UPDATE opds_volume_sightings SET goneAt = 1500") }
        found = try await read(["a", "b"], others: ["loose"])
        #expect(found == ["shared": Sighting(address: b, foundAt: 1_000), "loose": Sighting(foundAt: 1_000)])
        #expect(try await stored("a")?.volumeIDs == [])
        #expect(try await stored("b")?.volumeIDs == ["shared"])

        // Its series is not among them any more, and then it is in none.
        found = try await read(["c", "a"])
        #expect(found["shared"] == Sighting(address: c, foundAt: 1_000))
        found = try await read([], others: ["shared"])
        #expect(found["shared"] == Sighting(foundAt: 1_000))
        found = try await read(["a"])
        #expect(found["shared"] == Sighting(address: a, foundAt: 1_000))
    }

    @Test func onlyAFullStoreTakesAVolumeOutOfItsSeries() async throws {
        try Self.addVolumes(["a-1"], to: catalog)
        try await store([Self.reading(Self.entry("a"), ["a-1"])])
        try await database.dbQueue.write { try $0.execute(sql: "UPDATE opds_volume_sightings SET goneAt = 1500") }

        try await store([], others: ["a-1"], isFull: false, at: Self.second)
        #expect(try await sightings() == ["a-1": Sighting(address: Self.address("a"), foundAt: 1_000)])
        #expect(try await stored("a")?.volumeIDs == ["a-1"])

        try await store([], others: ["a-1"], isFull: true, at: Self.second)
        #expect(try await sightings() == ["a-1": Sighting(foundAt: 1_000)])
    }

    @Test func storeThatIsNotFullNotesANewVolumeInNoSeries() async throws {
        try Self.addVolumes(["loose"], to: catalog)
        try await store([], others: ["loose"], isFull: false)
        #expect(try await sightings() == ["loose": Sighting(foundAt: 1_000)])
        try await store([], others: ["loose"], isFull: false, at: Self.second)
        #expect(try await sightings() == ["loose": Sighting(foundAt: 1_000)])
    }

    @Test(arguments: [false, true])
    func joinedVolumeWasFoundWhenTheFirstOfTheTwoWas(keepsOther: Bool) async throws {
        let (a, b) = (Self.address("a"), Self.address("b"))
        let cases: [(kept: Sighting?, dropped: Sighting?, expected: Sighting?)] = [
            (nil, Sighting(address: b, foundAt: 1_000), Sighting(address: b, foundAt: 1_000)),
            (Sighting(address: a, foundAt: 2_000), Sighting(address: b, foundAt: 1_000), Sighting(address: a, foundAt: 1_000)),
            (Sighting(address: a, foundAt: 1_000), Sighting(address: b, foundAt: 2_000), Sighting(address: a, foundAt: 1_000)),
            (Sighting(foundAt: 2_000), Sighting(address: b, foundAt: 1_000), Sighting(address: b, foundAt: 1_000)),
            (Sighting(address: a, foundAt: 1_000), nil, Sighting(address: a, foundAt: 1_000)),
            (nil, nil, nil),
        ]
        try Self.addVolumes(cases.indices.flatMap { ["listed-\($0)", "other-\($0)"] }, to: catalog)
        let joins = try cases.indices.map { number in
            try #require(VolumeJoin(
                DuplicateVolume(listedID: "listed-\(number)", otherID: "other-\(number)"), listedDownload: .remote,
                otherDownload: keepsOther ? .completed(localPath: "1.cbz", byteSize: 1) : .remote, openVolumeIDs: []
            ))
        }
        try await database.dbQueue.write { db in
            for (join, one) in zip(joins, cases) {
                for (id, sighting) in [(join.keptID, one.kept), (join.droppedID, one.dropped)] {
                    guard let sighting else { continue }
                    try db.execute(
                        sql: "INSERT INTO opds_volume_sightings (volumeID, sourceID, address, foundAt) VALUES (?, ?, ?, ?)",
                        arguments: [id, Self.sourceID, sighting.address, sighting.foundAt]
                    )
                }
            }
        }

        try catalog.join(joins)
        let found = try await sightings()
        for (number, one) in cases.enumerated() {
            #expect(found[joins[number].keptID] == one.expected, "\(number)")
        }
        #expect(found.count == 5)
    }

    @Test func movedVolumeKeepsItsSighting() async throws {
        let before = try await crawl("https://old.example", [1])
        let id = try #require(before.volumeIDs.first)
        try await store([Self.reading(Self.entry("a"), [id])])

        // The book and its series have another address each.
        let after = try await crawl("https://books.example", [1, 2])
        #expect(after.idsByListing["\(Self.sourceID):vol:https://books.example/books/1"] == id)
        #expect(try catalog.fetchVolume(id: id)?.seriesID == "\(Self.sourceID):series:https://books.example/series/1")
        #expect(try await sightings() == [id: Sighting(address: Self.address("a"), foundAt: 1_000)])
    }

    @Test func sourceAndVolumeTakeTheirRowsAlong() async throws {
        try Self.addVolumes(["a-1", "a-2"], to: catalog)
        try await store([Self.reading(Self.entry("a"), ["a-1", "a-2"])])

        try await database.dbQueue.write { try $0.execute(sql: "DELETE FROM volumes WHERE id = 'a-1'") }
        #expect(Set(try await sightings().keys) == ["a-2"])
        #expect(try await stored("a")?.volumeIDs == ["a-2"])

        try catalog.deleteSource(id: Self.sourceID)
        #expect(try await sightings().isEmpty)
        #expect(try await catalog.opdsEntries(sourceID: Self.sourceID).isEmpty)
    }

    @Test func removedVolumeMakesItsSeriesDue() async throws {
        try Self.addVolumes(["a-1", "a-2", "b-1", "loose"], to: catalog)
        let other = Source(id: "opds-2", kind: .opds, name: "Another", baseURL: URL(string: "https://books.example/opds"))
        try catalog.upsertSources([other])
        try await catalog.storeOPDSReadings(
            [Self.reading(Self.entry("a"), [])], otherVolumeIDs: [], ids: [:], sourceID: other.id, isFull: true,
            at: Self.first
        )
        try await store([
            Self.reading(Self.entry("a", in: "manga"), ["a-1", "a-2"]),
            Self.reading(Self.entry("a", in: "comics"), ["a-1", "a-2"]),
            Self.reading(Self.entry("b"), ["b-1"]),
        ], others: ["loose"])

        try catalog.finishCompleteCrawl(sourceID: Self.sourceID, goneVolumeIDs: ["loose"], openVolumeIDs: [])
        #expect(try await catalog.opdsEntries(sourceID: Self.sourceID).allSatisfy { $0.booksReadAt == Self.first })

        try catalog.finishCompleteCrawl(sourceID: Self.sourceID, goneVolumeIDs: ["a-1"], openVolumeIDs: [])
        #expect(try catalog.fetchVolume(id: "a-1") == nil)
        for library in ["manga", "comics"] {
            let due = try #require(try await stored("a", in: library))
            #expect(due.booksReadAt == nil)
            #expect(due.volumeIDs == ["a-2"])
        }
        #expect(try await stored("b")?.booksReadAt == Self.first)
        #expect(try await catalog.opdsEntries(sourceID: other.id).map(\.booksReadAt) == [Self.first])
    }

    @Test func keptVolumeLeavesItsSeriesRead() async throws {
        let kept = ["downloaded", "begun", "open"]
        try Self.addVolumes(kept, to: catalog)
        try await store(kept.map { Self.reading(Self.entry($0), [$0]) })
        try DownloadStore(database: database).enqueue(sourceID: Self.sourceID, volumeID: "downloaded", editionKey: "default")
        try ProgressStore(database: database).saveProgress(
            ReadingProgress(volumeID: "begun", editionKey: "default", pageIndex: 3, totalPages: 20)
        )

        try catalog.finishCompleteCrawl(sourceID: Self.sourceID, goneVolumeIDs: kept, openVolumeIDs: ["open"])
        for key in kept {
            let entry = try #require(try await stored(key))
            #expect(entry.booksReadAt == Self.first, "\(key)")
            #expect(entry.volumeIDs == [key])
        }
    }

    // MARK: - Volumes that seem gone

    @Test func goneTwiceAnHourApart() async throws {
        try Self.addVolumes(["a-1", "a-2", "unseen"], to: catalog)
        try await store([Self.reading(Self.entry("a"), ["a-1", "a-2"])])
        func note(_ ids: [String], _ time: Double) async throws -> [String] {
            try await catalog.noteGone(ids, sourceID: Self.sourceID, at: Date(timeIntervalSince1970: time))
        }
        #expect(try await note(["a-1", "unseen"], 5_000) == [])
        #expect(try await sightings().mapValues(\.goneAt) == ["a-1": 5_000, "a-2": nil])
        #expect(try await note(["a-1", "a-2"], 8_599) == [])
        #expect(try await note(["a-1", "a-2", "unseen"], 8_600) == ["a-1"])
        #expect(try await sightings().mapValues(\.goneAt) == ["a-1": 5_000, "a-2": 8_599])

        func noted(_ time: Double) async throws -> Set<String> {
            try await catalog.opdsVolumesNotedAsGone(
                sourceID: Self.sourceID, anHourBefore: Date(timeIntervalSince1970: time)
            )
        }
        #expect(try await [noted(4_000), noted(8_599), noted(8_600), noted(12_199)] == [[], [], ["a-1"], ["a-1", "a-2"]])

        // The clock was set back.
        #expect(try await note(["a-2"], 8_000) == [])
        #expect(try await sightings()["a-2"]?.goneAt == 8_000)

        try await catalog.forgetGone("a-1", sourceID: Self.sourceID)
        #expect(try await catalog.opdsSightings(sourceID: Self.sourceID).map(\.isNotedAsGone) == [false, true])
        #expect(try await catalog.opdsSightings(sourceID: Self.sourceID).map(\.seriesAddress) == [Self.address("a"), Self.address("a")])
        #expect(try await note(["a-1"], 20_000) == [])
        // Found again, it starts from nothing too.
        try await store([Self.reading(Self.entry("a"), ["a-1", "a-2"])], isFull: false, at: Self.second)
        #expect(try await sightings().values.allSatisfy { $0.goneAt == nil })
    }

    @Test func filesAndVolumesInUse() async throws {
        let page = "https://books.example/page/1"
        let template = "https://books.example/pages/{pageNumber}"
        let volumes: [(id: String, file: String?, stream: OPDSStreamMetadata?)] = [
            ("file", "https://books.example/files/1", nil),
            ("file and pages", "https://books.example/files/2", OPDSStreamMetadata(
                pseStreamTemplate: template, readingOrder: [OPDSReadingOrderLink(url: URL(string: page)!)]
            )),
            ("nothing", nil, nil),
            ("template", "https://books.example/pages/%7BpageNumber%7D", nil),
            ("page", page, OPDSStreamMetadata(readingOrder: [OPDSReadingOrderLink(url: URL(string: page)!)])),
            ("downloaded", "https://books.example/files/3", nil),
            ("begun", "https://books.example/files/4", nil),
            ("not asked", "https://books.example/files/5", nil),
        ]
        let series = Series(id: "all", sourceID: Self.sourceID, title: "All")
        try catalog.upsertCatalog(sourceID: Self.sourceID, series: [series], volumes: volumes.map { volume in
            Volume(
                id: volume.id, sourceID: Self.sourceID, seriesID: series.id, title: volume.id,
                editions: [Edition(
                    id: "\(volume.id):default", key: "default", label: "CBZ", pageCount: 20, isDefault: true,
                    volumeID: volume.id, remoteURL: volume.file.flatMap(URL.init(string:)), streamMetadata: volume.stream
                )]
            )
        })
        try await store([Self.reading(Self.entry("a"), Set(volumes.map(\.id)))])
        try DownloadStore(database: database).enqueue(sourceID: Self.sourceID, volumeID: "downloaded", editionKey: "default")
        try ProgressStore(database: database).saveProgress(
            ReadingProgress(volumeID: "begun", editionKey: "default", pageIndex: 3, totalPages: 20)
        )
        let files = try await catalog.opdsFiles(sourceID: Self.sourceID)
        #expect(Set(files.keys) == ["file", "file and pages", "downloaded", "begun", "not asked"])
        #expect(files["file"]?.absoluteString == "https://books.example/files/1")
        let notInUse = try await catalog.opdsVolumesNotInUse(
            among: ["file", "downloaded", "begun", "page"], sourceID: Self.sourceID
        )
        #expect(notInUse == ["file", "page"])
    }

    /// What a crawl that did not read everything can tell is only of the volumes.
    @Test func goneVolumesTakeNothingElseAlong() async throws {
        try catalog.upsertCatalog(
            sourceID: Self.sourceID,
            series: ["a", "b", "empty"].map { Series(id: $0, sourceID: Self.sourceID, title: $0) },
            volumes: ["a-1", "b-1", "b-2"].map {
                Volume(id: $0, sourceID: Self.sourceID, seriesID: String($0.prefix(1)), title: $0)
            },
            pruneMissing: false
        )
        let library = OPDSLibrary(sourceID: Self.sourceID, remoteKey: "manga", name: "Manga")
        try await database.dbQueue.write { db in
            try db.execute(
                sql: "INSERT INTO opds_libraries (id, sourceID, remoteKey, name) VALUES (?, ?, ?, ?)",
                arguments: [library.id, library.sourceID, library.remoteKey, library.name]
            )
        }
        func seriesIDs() async throws -> [String] {
            try await database.dbQueue.read { try String.fetchAll($0, sql: "SELECT id FROM series ORDER BY id") }
        }
        try catalog.finishCompleteCrawl(sourceID: Self.sourceID, goneVolumeIDs: ["a-1", "b-1"], openVolumeIDs: [])
        #expect(try await seriesIDs() == ["b", "empty"])
        #expect(try catalog.fetchVolume(id: "b-2") != nil && catalog.fetchVolume(id: "b-1") == nil)
        #expect(try catalog.fetchOPDSLibraries(sourceID: Self.sourceID) == [library])
        // A complete one takes an empty series away.
        try catalog.finishCompleteCrawl(
            sourceID: Self.sourceID, goneVolumeIDs: [], openVolumeIDs: [], crawledSeriesIDs: ["b"]
        )
        #expect(try await seriesIDs() == ["b"])
    }

    // MARK: - The IDs of a crawl

    /// Stores a complete crawl of one series with these books, all of them named by their addresses on a server.
    private func crawl(_ server: String, _ numbers: [Int]) async throws -> StoredCrawl {
        let series = Series(id: "\(Self.sourceID):series:\(server)/series/1", sourceID: Self.sourceID, title: "Dune")
        let volumes = numbers.map { number in
            let id = "\(Self.sourceID):vol:\(server)/books/\(number)"
            return Volume(
                id: id, sourceID: Self.sourceID, seriesID: series.id, title: "Dune \(number)",
                volumeNumber: Double(number),
                editions: [Edition(
                    id: "\(id):default", key: "default", label: "CBZ", pageCount: 20, isDefault: true, volumeID: id,
                    remoteURL: URL(string: "\(server)/files/\(number).cbz")
                )],
                author: "Aoki"
            )
        }
        return try await catalog.addCrawled(
            series: [series], volumes: volumes, sourceID: Self.sourceID, isComplete: true,
            formerAddresses: [URL(string: "https://old.example/opds")!]
        )
    }

    @Test func crawlTellsTheIDsInTheLibrary() async throws {
        let (old, new) = ("\(Self.sourceID):vol:https://old.example/books/", "\(Self.sourceID):vol:https://books.example/books/")
        let before = try await crawl("https://old.example", [1])
        #expect(before.idsByListing == [old + "1": old + "1"])

        let after = try await crawl("https://books.example", [1, 2])
        #expect(after.idsByListing == [new + "1": old + "1", new + "2": new + "2"])
        #expect(after.volumeIDs == [old + "1", new + "2"])
    }

    /// The one at its former address would be a new book.
    @Test func movedBookIsKnown() async throws {
        let (old, new) = ("\(Self.sourceID):vol:https://old.example/books/", "\(Self.sourceID):vol:https://books.example/books/")
        _ = try await crawl("https://old.example", [1])
        #expect(try await catalog.opdsListingsOfFoundVolumes(sourceID: Self.sourceID).isEmpty)
        let after = try await crawl("https://books.example", [1, 2, 3])
        try #require(after.idsByListing[new + "1"] == old + "1")
        // The library has the third, and no refresh has found it.
        try await catalog.storeOPDSReadings(
            [Self.reading(Self.entry("a"), [new + "1"])], otherVolumeIDs: [new + "2"], ids: after.idsByListing,
            sourceID: Self.sourceID, isFull: true, at: Self.first
        )
        #expect(try await catalog.opdsListingsOfFoundVolumes(sourceID: Self.sourceID) == [new + "1", new + "2"])
        #expect(try await catalog.opdsListingsOfFoundVolumes(sourceID: "opds-2").isEmpty)
    }

    @Test func firstSeenIsTheTimeOfTheFirstSighting() async throws {
        try Self.addVolumes(["a-1", "loose", "opened"], to: catalog)
        let other = Source(id: "opds-2", kind: .opds, name: "Other")
        try catalog.upsertSources([other])
        try await store([Self.reading(Self.entry("a"), ["a-1"])], others: ["loose"])
        try await store([Self.reading(Self.entry("a"), ["a-1"])], others: ["loose"], at: Self.second)
        #expect(try await catalog.opdsVolumesFirstSeen(sourceID: Self.sourceID) == ["a-1": Self.first, "loose": Self.first])
        #expect(try await catalog.opdsVolumesFirstSeen(sourceID: other.id).isEmpty)
    }

    @Test func listingsAreLookedUpWithoutChangingThem() async throws {
        // The book moved to another address and keeps its ID, which the other book has for its address now.
        let series = Series(id: "\(Self.sourceID):series:all", sourceID: Self.sourceID, title: "All")
        func volume(_ id: String, listedAs listing: String) -> Volume {
            Volume(
                id: id, sourceID: Self.sourceID, seriesID: series.id, title: id,
                editions: [Edition(id: "\(listing):default", key: "default", label: "CBZ", pageCount: 1, isDefault: true, volumeID: id)]
            )
        }
        try catalog.upsertCatalog(
            sourceID: Self.sourceID, series: [series], volumes: [volume("old", listedAs: "new"), volume("old#", listedAs: "old")]
        )
        let count = try await database.dbQueue.read { $0.totalChangesCount }
        #expect(try await catalog.opdsVolumeIDs(listedAs: ["new", "old", "unknown"]) == ["new": "old", "old": "old#"])
        #expect(try await database.dbQueue.read { $0.totalChangesCount } == count)
    }

    /// A read that the app asks for in the meantime waits for one step, and not for the whole catalog.
    @Test func listingsAreLookedUpInSteps() async throws {
        /// Used on the queue of the database alone.
        final class Order: @unchecked Sendable {
            var lookups = 0
            var lookupsBeforeTheOther: Int?
        }
        let before = try await crawl("https://books.example", Array(1...450))
        let order = Order()
        let database = database
        try await database.dbQueue.write { db in
            db.trace { event in
                guard case .statement(let statement) = event, statement.sql.contains("FROM editions") else { return }
                order.lookups += 1
                guard order.lookups == 1 else { return }
                database.dbQueue.asyncRead { _ in order.lookupsBeforeTheOther = order.lookups }
            }
        }
        #expect(try await catalog.opdsVolumeIDs(listedAs: Array(before.idsByListing.keys)) == before.idsByListing)
        let (lookups, lookupsBeforeTheOther) = try await database.dbQueue.read { _ in
            (order.lookups, order.lookupsBeforeTheOther)
        }
        #expect(lookups == 450)
        #expect(lookupsBeforeTheOther == 200)
    }

    @Test func joinedVolumesKeepTheirPlaceInTheIDs() throws {
        var crawl = StoredCrawl(duplicates: [])
        crawl.idsByListing = ["1": "listed", "2": "other", "3": "third", "4": "listed"]
        crawl.volumeIDs = ["listed", "other", "third"]
        // The second drops what the first kept.
        let joins = try [("listed", "downloaded"), ("downloaded", "kept"), ("third", "fourth")].map { listed, other in
            try #require(VolumeJoin(
                DuplicateVolume(listedID: listed, otherID: other), listedDownload: .remote,
                otherDownload: .completed(localPath: "1.cbz", byteSize: 1), openVolumeIDs: []
            ))
        }
        crawl.note(joins)
        #expect(crawl.idsByListing == ["1": "kept", "2": "other", "3": "fourth", "4": "kept"])
        #expect(crawl.volumeIDs == ["kept", "other", "fourth"])
    }

    // MARK: - Migration

    @Test func migrationFromV20() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v21-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("pre-v21.sqlite")
        do {
            let old = try DatabaseManager.onDisk(url: url)
            let catalog = CatalogStore(database: old)
            try catalog.upsertSources([Self.source])
            try Self.addVolumes(["a-1"], to: catalog)
            try await old.dbQueue.write { db in
                try db.execute(sql: "DROP TABLE opds_volume_sightings")
                try db.execute(sql: "DROP TABLE opds_series_entries")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v21_opds_series_entries'")
                #expect(db.changesCount == 1)
            }
        }

        let catalog = CatalogStore(database: try DatabaseManager.onDisk(url: url))
        #expect(try catalog.fetchVolume(id: "a-1")?.title == "a-1")
        #expect(try await catalog.opdsEntries(sourceID: Self.sourceID).isEmpty)
        try await catalog.storeOPDSReadings(
            [Self.reading(Self.entry("a"), ["a-1"])], otherVolumeIDs: [], ids: ["a-1": "a-1"],
            sourceID: Self.sourceID, isFull: true, at: Self.first
        )
        #expect(try await catalog.opdsEntries(sourceID: Self.sourceID).map(\.volumeIDs) == [["a-1"]])
    }
}
