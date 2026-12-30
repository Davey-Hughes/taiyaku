import CoreModels
import Foundation
import GRDB
import Testing
@testable import Storage

@Suite(.timeLimit(.minutes(1)))
struct CatalogStoreEdgeTests {
    private let database: DatabaseManager
    private let catalog: CatalogStore
    private let day = Date(timeIntervalSince1970: 1_700_000_000)

    init() throws {
        database = try DatabaseManager.inMemory()
        catalog = CatalogStore(database: database)
    }

    private func series(
        _ id: String, _ title: String? = nil, in source: String = "s", at date: Date? = nil, kind: CatalogItemKind = .series,
        standalone: String? = nil, addedOrder: Int? = nil
    ) -> Series {
        Series(
            id: id, sourceID: source, title: title ?? id, updatedAt: date ?? day, itemKind: kind,
            standaloneVolumeID: standalone, addedOrder: addedOrder
        )
    }

    private func volume(
        _ id: String, in series: String, title: String? = nil, number: Double? = 1, cover: URL? = nil
    ) -> Volume {
        let edition = Edition(id: "\(id):default", key: "default", label: "", pageCount: 10, isDefault: true, volumeID: id)
        return Volume(
            id: id, sourceID: "s", seriesID: series, title: title ?? id, volumeNumber: number, coverURL: cover, editions: [edition]
        )
    }

    private func execute(_ sql: String, _ arguments: StatementArguments = []) throws {
        try database.dbQueue.write { try $0.execute(sql: sql, arguments: arguments) }
    }

    // MARK: - Deleting imports

    @Test func deletingAnImportThatIsGoneLeavesTheOthers() throws {
        try catalog.upsertSources([Source(id: "s", kind: .local, name: "Local")])
        try catalog.upsertCatalog(sourceID: "s", series: [series("a")], volumes: [volume("a1", in: "a"), volume("a2", in: "a", number: 2)])
        let result = try catalog.deleteLocalVolumes(sourceID: "s", volumeIDs: ["gone"])
        #expect(result.deletedVolumeIDs.isEmpty)
        #expect(result.remainingSourceVolumeCount == 2)
        #expect(try catalog.fetchVolumes(seriesID: "a").map(\.id) == ["a1", "a2"])
    }

    /// The cover of the series still has the path it had before iOS moved the app's container.
    @Test(arguments: [(2, 1), (1, 2), (3, 2)])
    func aSeriesLosesItsCoverOnlyWithTheBookItIsFrom(deleted: Int, shown: Int) throws {
        func cover(_ number: Int, in container: String) -> URL {
            URL(fileURLWithPath: "/\(container)/LocalLibrary/local/00000000-0000-4000-8000-00000000000\(number)/cover.img")
        }
        let files = AppFileDirectories(localLibrary: URL(fileURLWithPath: "/new/LocalLibrary", isDirectory: true))
        let catalog = CatalogStore(database: database, files: files)
        try catalog.upsertSources([Source(id: "s", kind: .local, name: "Local")])
        let volumes = (1...3).map { volume("a\($0)", in: "a", number: Double($0), cover: cover($0, in: "new")) }
        try catalog.upsertCatalog(sourceID: "s", series: [series("a")], volumes: volumes)
        try execute("UPDATE series SET coverURL = ?", [cover(2, in: "old").absoluteString])

        _ = try catalog.deleteLocalVolumes(sourceID: "s", volumeIDs: ["a\(deleted)"])
        #expect(try catalog.fetchSeries(sourceID: "s").map(\.coverURL) == [cover(shown, in: "new")])
    }

    // MARK: - Writes that come too late

    @Test func theDetailOfASeriesIsNotStoredForASourceThatIsGone() async throws {
        await #expect(throws: CancellationError.self) {
            try await catalog.upsertSeriesDetailAsync(sourceID: "s", series: series("a"), volumes: [volume("a1", in: "a")])
        }
        #expect(try catalog.fetchVolumes(seriesID: "a").isEmpty)
    }

    @Test func theDetailOfASeriesIsTakenBackWhenItsSourceChangesDuringTheWrite() async throws {
        try catalog.upsertSources([Source(id: "s", kind: .taiyaku, name: "Server")])
        await #expect(throws: CancellationError.self) {
            try await catalog.upsertSeriesDetailAsync(
                sourceID: "s", series: series("a"), volumes: [volume("a1", in: "a")],
                // Asked inside the write, so it sees what that has stored: the source changes once the volume is there.
                shouldWrite: { [database] in
                    // A count that fails lets the write go on, so that the test fails.
                    ((try? database.dbQueue.unsafeReentrantRead { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM volumes") }) ?? 0) == 0
                }
            )
        }
        #expect(try catalog.fetchVolumes(seriesID: "a").isEmpty)

        try await catalog.upsertSeriesDetailAsync(
            sourceID: "s", series: series("a"), volumes: [volume("a1", in: "a")], shouldWrite: { true }
        )
        #expect(try catalog.fetchVolumes(seriesID: "a").map(\.id) == ["a1"])
    }

    // MARK: - One book that is there twice

    private func join(_ listed: String, _ other: String, keepsOther: Bool = false) throws -> VolumeJoin {
        try #require(VolumeJoin(
            DuplicateVolume(listedID: listed, otherID: other), listedDownload: .remote,
            otherDownload: keepsOther ? .queued : .remote, openVolumeIDs: []
        ))
    }

    @Test func aBookThatIsGoneIsNotJoinedAndTheOthersAre() throws {
        try catalog.upsertSources([Source(id: "s", kind: .opds, name: "Server")])
        try catalog.upsertCatalog(
            sourceID: "s", series: [series("a")], volumes: ["a1", "a2", "a3", "a4"].map { volume($0, in: "a") }
        )
        try catalog.join([join("gone", "a1"), join("a2", "gone"), join("a3", "a4")])
        #expect(try catalog.fetchVolumes(seriesID: "a").map(\.id) == ["a1", "a2", "a3"])
    }

    @Test func aBookIsFoundByTheAddressThatTheServerListsNow() throws {
        try catalog.upsertSources([Source(id: "s", kind: .opds, name: "Server")])
        try catalog.upsertCatalog(sourceID: "s", series: [series("a")], volumes: [volume("new", in: "a"), volume("old", in: "a")])
        #expect(try catalog.hasVolume(listedAs: "new"))
        #expect(try !catalog.hasVolume(listedAs: "gone"))

        try catalog.join([join("new", "old", keepsOther: true)])
        #expect(try catalog.fetchVolumes(seriesID: "a").map(\.id) == ["old"])
        #expect(try catalog.hasVolume(listedAs: "new"))
    }

    // MARK: - Order

    @Test func seriesOfOneTitleKeepTheirOrderFromZToA() throws {
        try catalog.upsertSources([Source(id: "s", kind: .opds, name: "Server")])
        try catalog.upsertCatalog(sourceID: "s", series: [series("3", "A"), series("1", "A"), series("2", "A"), series("0", "B")], volumes: [])
        #expect(try catalog.fetchSeries(sortOrder: .titleDescending).map(\.id) == ["0", "1", "2", "3"])
    }

    @Test func seriesThatChangedAtOneTimeComeByTitle() throws {
        try catalog.upsertSources([Source(id: "s", kind: .opds, name: "Server")])
        try catalog.upsertCatalog(
            sourceID: "s", series: [series("Cat"), series("Ant"), series("Zebra", at: day + 60), series("Bee")], volumes: []
        )
        for source in ["s", nil] {
            let shown = try catalog.fetchSeries(sourceID: source, sortOrder: .recentlyUpdated).map(\.id)
            #expect(shown == ["Zebra", "Ant", "Bee", "Cat"])
        }
    }

    /// Those that the server gives no place come last.
    @Test func seriesOfATaiyakuServerComeInItsOrderAndThenByTitle() throws {
        try catalog.upsertSources([Source(id: "s", kind: .taiyaku, name: "Server")])
        try catalog.upsertCatalog(
            sourceID: "s",
            series: [
                series("Fox", at: day + 60), series("Cat", addedOrder: 1), series("Dog", addedOrder: 2),
                series("Ant"), series("Bee", addedOrder: 1),
            ],
            volumes: []
        )
        for source in ["s", nil] {
            let shown = try catalog.fetchSeries(sourceID: source, sortOrder: .recentlyUpdated).map(\.id)
            #expect(shown == ["Dog", "Bee", "Cat", "Ant", "Fox"])
        }
    }

    /// Stores the volumes of one series in the order given.
    private func storeSeries(_ stored: [(id: String, title: String, number: Double?)]) throws {
        try catalog.upsertSources([Source(id: "s", kind: .taiyaku, name: "Server")])
        try catalog.upsertCatalog(
            sourceID: "s", series: [series("a", kind: .book)],
            volumes: stored.map { volume($0.id, in: "a", title: $0.title, number: $0.number) }
        )
    }

    /// As text, #10 comes before #2.
    @Test func volumesWithoutANumberComeByTheNumbersInTheirTitles() throws {
        try storeSeries([("a", "X #10", nil), ("b", "X #2", nil), ("c", "X #1", nil)])
        #expect(try catalog.fetchVolumes(seriesID: "a").map(\.title) == ["X #1", "X #2", "X #10"])
    }

    /// All but the numbers compares as bytes, whatever language the device is set to. By a Japanese one's rules
    /// 下巻 comes before 上巻 and 後編 before 前編, and by an English one's `x #2` before `X #10`.
    @Test func titlesCompareAlikeInEveryLanguage() throws {
        let titles = [
            "X", "X #2", "X #2 b", "X #010", "X #10a", "X #99999999999999999999", "X #100000000000000000000",
            "X 上巻", "X 下巻", "X 前編", "X 後編", "x #2",
        ]
        try storeSeries(titles.enumerated().reversed().map { ("\(99 - $0.offset)", $0.element, nil) })
        #expect(try catalog.fetchVolumes(seriesID: "a").map(\.title) == titles)
    }

    @Test func volumesWithANumberComeFirstAndByIt() throws {
        try storeSeries([("a", "X #10", nil), ("b", "X #2", nil), ("c", "Y", 10), ("d", "Z", 2)])
        #expect(try catalog.fetchVolumes(seriesID: "a").map(\.title) == ["Z", "Y", "X #2", "X #10"])
    }

    @Test func volumesOfOneTitleComeByTheirID() throws {
        try storeSeries([("c", "X #2", nil), ("b", "X #2", nil), ("a", "X #10", nil)])
        #expect(try catalog.fetchVolumes(seriesID: "a").map(\.id) == ["b", "c", "a"])
    }

    /// A book that names no volume of its own shows the one that its series would list first.
    @Test(arguments: [
        ([("a", "X #10", nil), ("b", "X #2", nil)], "b"),
        ([("a", "X 下巻", nil), ("b", "X 上巻", nil)], "b"),
        ([("a", "x #2", nil), ("b", "X #10", nil)], "b"),
        ([("a", "X #2", nil), ("b", "Y", 10), ("c", "Z", 2)], "c"),
        ([("c", "X #2", nil), ("b", "X #2", nil), ("a", "X #10", nil)], "b"),
    ] as [([(id: String, title: String, number: Double?)], String)])
    func aBookOfSeveralVolumesShowsTheFirst(stored: [(id: String, title: String, number: Double?)], first: String) throws {
        try storeSeries(stored)
        #expect(try catalog.fetchStandaloneVolumes(for: [series("a", kind: .book)])["a"]?.id == first)
    }

    // MARK: - Rows of a newer version

    enum Column: String, CaseIterable, Sendable {
        case sourceKind = "sources.kind"
        case seriesKind = "series.itemKind"
        case volumeKind = "volumes.mediaKind"
        case readState = "volumes.serverReadState"
        case editionKind = "editions.mediaKind"
        case mark = "pending_library_marks.action"
    }

    /// A guess in its place would show a book as something that it is not.
    @Test(arguments: Column.allCases)
    func aValueThatThisVersionDoesNotKnowIsAnErrorThatNamesIt(column: Column) throws {
        try catalog.upsertSources([Source(id: "s", kind: .taiyaku, name: "Server")])
        try catalog.upsertCatalog(sourceID: "s", series: [series("a")], volumes: [volume("a1", in: "a")])
        try catalog.upsertPendingLibraryMark(PendingLibraryMark(volumeID: "a1", sourceID: "s", remoteWorkID: 1, action: .read))

        let reads: [() throws -> Void] = switch column {
        case .sourceKind: [{ _ = try catalog.fetchSources() }, { _ = try catalog.fetchSeries() }]
        case .seriesKind: [{ _ = try catalog.fetchSeries() }]
        case .volumeKind, .readState: [{ _ = try catalog.fetchVolumes(seriesID: "a") }]
        case .editionKind: [{ _ = try catalog.fetchEditions(volumeID: "a1") }]
        case .mark: [{ _ = try catalog.fetchPendingLibraryMarks(sourceID: "s") }]
        }
        for read in reads { try read() }

        let name = column.rawValue.split(separator: ".")
        try execute("UPDATE \(name[0]) SET \(name[1]) = 'newer'")
        for read in reads {
            #expect { try read() } throws: { error in
                guard case StorageError.invalidEnumValue(column.rawValue, "newer") = error else { return false }
                return true
            }
        }
    }

    // MARK: - Unread books

    @Test(arguments: ["b1", nil])
    func aBookOfItsOwnIsUnreadUntilItsVolumeIsFinished(standalone: String?) throws {
        try catalog.upsertSources([Source(id: "s", kind: .taiyaku, name: "Server")])
        try catalog.upsertCatalog(
            sourceID: "s", series: [series("a", kind: .book, standalone: standalone), series("b")],
            volumes: [volume("a1", in: "a"), volume("b1", in: "b")]
        )
        func unread() throws -> Int? {
            try catalog.recalculateUnreadCount(seriesID: "a")
            return try catalog.fetchSeries().first { $0.id == "a" }?.unreadCount
        }
        #expect(try unread() == 1)
        // The volume can belong to another series, and that of the entry itself then says nothing.
        try catalog.setServerReadState(.finished, forVolumeID: standalone == nil ? "b1" : "a1")
        #expect(try unread() == 1)
        try catalog.setServerReadState(.finished, forVolumeID: standalone ?? "a1")
        #expect(try unread() == 0)
    }
}
