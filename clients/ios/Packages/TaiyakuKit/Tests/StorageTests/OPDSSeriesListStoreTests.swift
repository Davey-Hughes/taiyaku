import CoreModels
import Foundation
import GRDB
import Testing
@testable import Storage

/// What becomes of the books on a list when a person opens one of them.
struct OPDSSeriesListStoreTests {
    private static let sourceID = "opds-1"
    private static let seriesID = "opds-1:series:moon"

    private let database: DatabaseManager
    private let catalog: CatalogStore
    private let directions: DirectionStore

    init() throws {
        database = try DatabaseManager.inMemory()
        catalog = CatalogStore(database: database)
        directions = DirectionStore(database: database)
        try catalog.upsertSources([
            Source(id: Self.sourceID, kind: .opds, name: "Shelf", baseURL: URL(string: "https://books.example/opds")),
        ])
    }

    private static func id(_ name: String) -> String { "\(sourceID):vol:\(name)" }

    private static func url(_ path: String, on host: String = "books.example") -> URL {
        URL(string: "https://\(host)/\(path)")!
    }

    private static let series = Series(id: seriesID, sourceID: sourceID, title: "Moon Tide", itemKind: .series)

    private static func volume(
        _ name: String, title: String? = nil, number: Double? = nil, cover: URL? = nil, file: URL? = nil, pages: Int = 0,
        stream: OPDSStreamMetadata? = nil, in seriesID: String = seriesID
    ) -> Volume {
        Volume(
            id: id(name), sourceID: sourceID, seriesID: seriesID, title: title ?? name, volumeNumber: number, coverURL: cover,
            mediaKind: .comic,
            editions: [Edition(
                id: "\(id(name)):default", key: "default", label: "CBZ", pageCount: pages, isDefault: true,
                mediaKind: .comic, volumeID: id(name), remoteURL: file, streamMetadata: stream
            )]
        )
    }

    private func store(_ volumes: [Volume], in series: Series = series) throws {
        try catalog.upsertCatalog(sourceID: Self.sourceID, series: [series], volumes: volumes, pruneMissing: false)
    }

    /// Saves a book in an entry of its own, and returns the ID of that.
    @discardableResult
    private func storeAlone(_ name: String, cover: URL? = nil, direction: ReadingDirection? = nil) throws -> String {
        let id = "\(Self.sourceID):standalone:\(name)"
        try store([Self.volume(name, cover: cover, in: id)], in: Series(
            id: id, sourceID: Self.sourceID, title: name, coverURL: cover, volumeCount: 1, itemKind: .book,
            standaloneVolumeID: Self.id(name)
        ))
        if let direction { try choose(direction, .localTitle(name)) }
        return id
    }

    private func choose(_ direction: ReadingDirection, _ target: DirectionTarget) throws {
        try directions.edit(target, direction: direction, scope: .local(sourceID: Self.sourceID))
    }

    private func choices() throws -> [DirectionTarget: ReadingDirection] {
        try directions.choices(in: .local(sourceID: Self.sourceID))
    }

    private func volumes(in seriesID: String = seriesID) throws -> [Volume] {
        try catalog.fetchVolumes(seriesID: seriesID, includeEPUB: true)
    }

    private func allSeries() throws -> [String: Series] {
        let series = try catalog.fetchSeries(sourceID: Self.sourceID, includeEPUBOnly: true)
        return Dictionary(uniqueKeysWithValues: series.map { ($0.id, $0) })
    }

    @Test(arguments: [false, true])
    func missingVolumesAreAdded(ofLiveSource: Bool) throws {
        try store([Self.volume("1", number: 1)])

        let changed = try catalog.saveSeriesList(
            [Self.volume("1", number: 1), Self.volume("2", number: 2), Self.volume("3", number: 3)], in: Self.series,
            ofLiveSource: ofLiveSource
        )

        #expect(changed == [Self.id("2"), Self.id("3")])
        #expect(try volumes().map(\.id) == [Self.id("1"), Self.id("2"), Self.id("3")])
        #expect(try volumes().map { $0.editions.count } == [1, 1, 1])
        #expect(try allSeries()[Self.seriesID]?.volumeCount == 3)
        #expect(try allSeries()[Self.seriesID]?.unreadCount == 3)
    }

    /// The order of the library by date would otherwise change with each book that a list brings.
    @Test(arguments: [false, true])
    func aSeriesThatIsThereKeepsItsDate(ofLiveSource: Bool) throws {
        var series = Self.series
        for (day, name) in [2.0: "1", 1: "2", 3: "3"].sorted(by: { $0.value < $1.value }) {
            series.updatedAt = Date(timeIntervalSince1970: day * 86_400)
            #expect(try catalog.saveSeriesList([Self.volume(name)], in: series, ofLiveSource: ofLiveSource) == [Self.id(name)])
            #expect(try allSeries()[Self.seriesID]?.updatedAt == Date(timeIntervalSince1970: 2 * 86_400))
        }
    }

    @Test(arguments: [false, true])
    func aBookWithoutASeriesGetsAnEntryOfItsOwn(ofLiveSource: Bool) throws {
        let id = "\(Self.sourceID):standalone:1"
        let series = Series(
            id: id, sourceID: Self.sourceID, title: "1", volumeCount: 1, itemKind: .book, standaloneVolumeID: Self.id("1")
        )
        let listed = Self.volume("1", in: id)
        #expect(try catalog.saveSeriesList([listed], in: series, ofLiveSource: ofLiveSource) == [Self.id("1")])
        #expect(try catalog.saveSeriesList([listed], in: series, ofLiveSource: ofLiveSource) == [])
        #expect(try allSeries().values.map(\.itemKind) == [.book])
        #expect(try allSeries().values.map(\.volumeCount) == [1])
    }

    @Test func aSavedVolumeTakesOverWhatTheListHasOfIt() throws {
        let cover = Self.url("covers/1")
        var series = Self.series
        series.coverURL = cover
        try store([Self.volume("1", title: "Old", number: 1, cover: cover, file: Self.url("1.cbz"), pages: 10)], in: series)
        let listed = Self.volume(
            "1", title: "New", number: 2, cover: Self.url("covers/1", on: "new.example"),
            file: Self.url("1.cbz", on: "new.example"), pages: 12,
            stream: OPDSStreamMetadata(manifestURL: Self.url("1/manifest", on: "new.example"))
        )

        #expect(try catalog.saveSeriesList([listed], in: series, ofLiveSource: true) == [Self.id("1")])

        let stored = try #require(try volumes().first)
        #expect(stored.title == "New")
        #expect(stored.volumeNumber == 2)
        #expect(stored.coverURL == listed.coverURL)
        #expect(stored.editions == listed.editions)
        // It was that of its volume.
        #expect(try allSeries()[Self.seriesID]?.coverURL == listed.coverURL)
        #expect(try allSeries()[Self.seriesID]?.title == "Moon Tide")
        #expect(try catalog.saveSeriesList([listed], in: series, ofLiveSource: true) == [])
    }

    @Test func aSeriesTakesOverTheCoverThatItsListHas() throws {
        var series = Self.series
        series.coverURL = Self.url("covers/moon")
        try store([Self.volume("1", cover: Self.url("covers/1"))], in: series)
        series.coverURL = Self.url("covers/moon", on: "new.example")

        _ = try catalog.saveSeriesList(
            [Self.volume("1", cover: Self.url("covers/1", on: "new.example"))], in: series, ofLiveSource: true
        )

        #expect(try allSeries()[Self.seriesID]?.coverURL == series.coverURL)
    }

    @Test func theEntryOfASingleBookShowsTheBook() throws {
        let id = try storeAlone("1", cover: Self.url("covers/1"))
        let series = try #require(try allSeries()[id])
        let listed = Self.volume("1", title: "New", cover: Self.url("covers/new"), in: id)

        #expect(try catalog.saveSeriesList([listed], in: series, ofLiveSource: true) == [Self.id("1")])

        #expect(try allSeries().mapValues(\.title) == [id: "New"])
        #expect(try allSeries()[id]?.coverURL == listed.coverURL)
        #expect(try allSeries()[id]?.itemKind == .book)
    }

    @Test func whatAListDoesNotSayStays() throws {
        let stored = Self.volume(
            "1", number: 1, cover: Self.url("covers/1"), file: Self.url("1.cbz"), pages: 10,
            stream: OPDSStreamMetadata(manifestURL: Self.url("1/manifest"))
        )
        try store([stored])
        #expect(try catalog.saveSeriesList([Self.volume("1")], in: Self.series, ofLiveSource: true) == [])
        #expect(try volumes() == [stored])
    }

    enum Address: CaseIterable {
        case same, sameWithoutAFile, anotherFile, anotherManifest
    }

    /// The app has the pages and their count from the manifest of the book, and the list says less.
    @Test(arguments: Address.allCases)
    func whatTheManifestSaidStaysAsLongAsTheAddressDoes(address: Address) throws {
        let pages = [OPDSReadingOrderLink(url: Self.url("1/pages/1"))]
        let stored = Self.volume(
            "1", file: Self.url("1.cbz"), pages: 180,
            stream: OPDSStreamMetadata(readingOrder: pages, manifestURL: Self.url("1/manifest"))
        )
        try store([stored])
        let file: URL? = switch address {
        case .sameWithoutAFile: nil
        case .anotherFile: Self.url("other.cbz")
        case .same, .anotherManifest: Self.url("1.cbz")
        }
        let stream = OPDSStreamMetadata(manifestURL: Self.url(address == .anotherManifest ? "other/manifest" : "1/manifest"))

        let changed = try catalog.saveSeriesList(
            [Self.volume("1", file: file, stream: stream)], in: Self.series, ofLiveSource: true
        )

        let isAnother = [.anotherFile, .anotherManifest].contains(address)
        #expect(changed == (isAnother ? [Self.id("1")] : []))
        let edition = try #require(try volumes().first?.editions.first)
        #expect(edition.remoteURL == (isAnother ? file : Self.url("1.cbz")))
        #expect(edition.streamMetadata == (isAnother ? stream : stored.editions.first?.streamMetadata))
        // The list does not know it.
        #expect(edition.pageCount == 180)
    }

    @Test func aStreamAloneTellsTheAddressToo() throws {
        func stream(on host: String) -> OPDSStreamMetadata {
            OPDSStreamMetadata(pseStreamTemplate: "https://\(host)/1/{pageNumber}", psePageCount: 10)
        }
        try store([Self.volume("1", pages: 10, stream: stream(on: "books.example"))])
        let listed = Self.volume("1", pages: 10, stream: stream(on: "new.example"))
        #expect(try catalog.saveSeriesList([listed], in: Self.series, ofLiveSource: true) == [Self.id("1")])
        #expect(try volumes() == [listed])
        #expect(try catalog.saveSeriesList([listed], in: Self.series, ofLiveSource: true) == [])
    }

    @Test func aVolumeWithoutAnEditionGetsOne() throws {
        try store([Volume(id: Self.id("1"), sourceID: Self.sourceID, seriesID: Self.seriesID, title: "1")])
        let listed = Self.volume("1", file: Self.url("1.cbz"))
        #expect(try catalog.saveSeriesList([listed], in: Self.series, ofLiveSource: true) == [Self.id("1")])
        #expect(try volumes() == [listed])
    }

    /// A full read gives such a book the address of its listing, and it keeps the ID it had.
    @Test func aVolumeUnderAnotherIDIsFoundByItsListing() throws {
        var present = Self.volume("new", title: "Old")
        present = present.named(Self.id("old"))
        try store([present])
        let changed = try catalog.saveSeriesList([Self.volume("new", title: "New")], in: Self.series, ofLiveSource: true)
        #expect(changed == [Self.id("old")])
        #expect(try volumes().map(\.id) == [Self.id("old")])
        #expect(try volumes().map(\.title) == ["New"])
    }

    enum Direction: CaseIterable {
        case none, ofTheBook, ofBoth, ofTwoBooks
    }

    @Test(arguments: Direction.allCases)
    func aVolumeSavedByItselfMovesWithItsDirection(direction: Direction) throws {
        try storeAlone("1", direction: direction == .none ? nil : .rtl)
        try storeAlone("2", direction: direction == .ofTwoBooks ? .ltr : nil)
        if direction == .ofBoth {
            try store([Self.volume("3")])
            try choose(.ltr, .localSeries("moon"))
        }

        let changed = try catalog.saveSeriesList(
            [Self.volume("1"), Self.volume("2")], in: Self.series, ofLiveSource: true
        )

        #expect(changed == [Self.id("1"), Self.id("2")])
        #expect(try allSeries().keys.sorted() == [Self.seriesID])
        let count = direction == .ofBoth ? 3 : 2
        #expect(try volumes().count == count)
        #expect(try allSeries()[Self.seriesID]?.volumeCount == count)
        #expect(try allSeries()[Self.seriesID]?.itemKind == .series)
        let expected: [DirectionTarget: ReadingDirection] = switch direction {
        case .none: [:]
        case .ofTheBook, .ofTwoBooks: [.localSeries("moon"): .rtl]
        case .ofBoth: [.localSeries("moon"): .ltr]
        }
        #expect(try choices() == expected)
    }

    /// The list is not that of the series which has the volume.
    @Test func aVolumeInAnotherSeriesStaysThereWithItsTitle() throws {
        let other = Series(id: "\(Self.sourceID):series:ferry", sourceID: Self.sourceID, title: "Night Ferry", volumeCount: 1)
        try store([Self.volume("1", number: 1, in: other.id)], in: other)
        let listed = Self.volume("1", title: "New", number: 2, file: Self.url("new.cbz"))
        let changed = try catalog.saveSeriesList([listed, Self.volume("2")], in: Self.series, ofLiveSource: true)
        #expect(changed == [Self.id("1"), Self.id("2")])
        let stored = try volumes(in: other.id)
        #expect(stored.map(\.title) == ["1"])
        #expect(stored.map(\.volumeNumber) == [1])
        #expect(stored.map { $0.editions.first?.remoteURL } == [Self.url("new.cbz")])
        #expect(try volumes().map(\.id) == [Self.id("2")])
    }

    /// The volumes of a series go by number and title, and a mixed list can write both in another way.
    @Test func aVolumeOfASeriesKeepsTitleAndNumberInAMixedList() throws {
        try store([Self.volume("1", title: "Chapter 1", cover: Self.url("covers/1"), file: Self.url("1.cbz"))])
        func listed(on host: String) -> Volume {
            Self.volume(
                "1", title: "Moon Tide Vol. 9 - Chapter 1", number: 9, cover: Self.url("covers/1", on: host),
                file: Self.url("1.cbz", on: host)
            )
        }
        func save(_ volume: Volume) throws -> Set<String> {
            try catalog.saveSeriesList([volume], in: Self.series, ofLiveSource: true, isListOfSeries: false)
        }

        #expect(try save(listed(on: "books.example")) == [])
        #expect(try save(listed(on: "new.example")) == [Self.id("1")])

        let stored = try #require(try volumes().first)
        #expect(stored.title == "Chapter 1")
        #expect(stored.volumeNumber == nil)
        #expect(stored.coverURL == Self.url("covers/1", on: "new.example"))
        #expect(stored.editions == listed(on: "new.example").editions)
    }

    @Test func aBookThatStandsByItselfTakesOverOnlyTheTitleFromAMixedList() throws {
        let id = try storeAlone("1")
        let series = try #require(try allSeries()[id])
        let changed = try catalog.saveSeriesList(
            [Self.volume("1", title: "New Vol. 9", number: 9, in: id)], in: series, ofLiveSource: true, isListOfSeries: false
        )
        #expect(changed == [Self.id("1")])
        #expect(try volumes(in: id).map(\.title) == ["New Vol. 9"])
        #expect(try volumes(in: id).map(\.volumeNumber) == [nil])
        #expect(try allSeries().mapValues(\.title) == [id: "New Vol. 9"])
    }

    /// The number before can be from a mixed list that the volume was saved from.
    @Test(arguments: [nil, 5.0])
    func aNewTitleInTheListOfTheSeriesBringsTheNumberOfThatList(number: Double?) throws {
        try store([Self.volume("1", title: "Tin Harbour Vol. 2 - Issue 5", number: 2)])
        let listed = Self.volume("1", title: "Issue 5", number: number)
        #expect(try catalog.saveSeriesList([listed], in: Self.series, ofLiveSource: true) == [Self.id("1")])
        #expect(try volumes().map(\.title) == ["Issue 5"])
        #expect(try volumes().map(\.volumeNumber) == [number])
    }

    /// The other volumes have theirs from the same list. A book by itself can have had its new title from a mixed list
    /// before, and its number from the title before that.
    @Test(arguments: ["Issue 5", "Tin Harbour Vol. 2 - Issue 5"])
    func aVolumeThatMovesHasTheNumberOfTheList(title: String) throws {
        let id = "\(Self.sourceID):standalone:1"
        try store([Self.volume("1", title: title, number: 2, in: id)], in: Series(
            id: id, sourceID: Self.sourceID, title: title, volumeCount: 1, itemKind: .book, standaloneVolumeID: Self.id("1")
        ))
        _ = try catalog.saveSeriesList([Self.volume("1", title: "Issue 5")], in: Self.series, ofLiveSource: true)
        #expect(try volumes().map(\.title) == ["Issue 5"])
        #expect(try volumes().map(\.volumeNumber) == [nil])
    }

    @Test func aCopyKeepsItsSavedVolumesAsTheyAre() throws {
        let cover = Self.url("covers/1")
        let alone = try storeAlone("1", cover: cover, direction: .rtl)
        try store([Self.volume("2", cover: cover, file: Self.url("2.cbz"))])
        let (series, first, second) = (try allSeries(), try volumes(in: alone), try volumes())
        var listedSeries = Self.series
        listedSeries.coverURL = Self.url("covers/moon")

        let changed = try catalog.saveSeriesList(
            ["1", "2"].map { Self.volume($0, title: "New", number: 9, cover: Self.url("new"), file: Self.url("new.cbz")) },
            in: listedSeries, ofLiveSource: false
        )

        #expect(changed == [])
        #expect(try allSeries() == series)
        #expect(try volumes(in: alone) == first)
        #expect(try volumes() == second)
        #expect(try choices() == [.localTitle("1"): .rtl])
    }

    @Test func oneSeriesIsFoundByItsID() throws {
        try storeAlone("1", cover: Self.url("cover"))
        try store([Self.volume("2")])
        for (id, series) in try allSeries() {
            #expect(try catalog.fetchSeries(id: id, sourceID: Self.sourceID) == series)
            #expect(try catalog.fetchSeries(id: id, sourceID: "another") == nil)
        }
        #expect(try catalog.fetchSeries(id: "\(Self.sourceID):series:none", sourceID: Self.sourceID) == nil)
    }

    @Test func aFailureLeavesEverythingAsItWas() throws {
        try storeAlone("1", direction: .rtl)
        let series = try allSeries()
        try database.dbQueue.write { db in
            try db.execute(sql: "CREATE TRIGGER fail BEFORE UPDATE OF title ON volumes BEGIN SELECT RAISE(ABORT, 'no'); END")
        }
        #expect(throws: DatabaseError.self) {
            try catalog.saveSeriesList(
                [Self.volume("1", title: "New"), Self.volume("2")], in: Self.series, ofLiveSource: true
            )
        }
        #expect(try allSeries() == series)
        #expect(try choices() == [.localTitle("1"): .rtl])
    }
}
