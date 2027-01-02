import CoreModels
import Foundation
import GRDB
import Testing
@testable import Storage

struct LiveSourceStoreTests {
    enum Use: CaseIterable {
        case finished, readToAPage, readByLocator, downloaded, queued, paused, failed, open
    }

    private static let sourceID = "opds-1"
    private static let otherID = "opds-2"

    private let database: DatabaseManager
    private let catalog: CatalogStore
    private let downloads: DownloadStore
    private let progress: ProgressStore
    private let directions: DirectionStore

    init() throws {
        database = try DatabaseManager.inMemory()
        catalog = CatalogStore(database: database)
        downloads = DownloadStore(database: database)
        progress = ProgressStore(database: database)
        directions = DirectionStore(database: database)
        try catalog.upsertSources([Self.source(Self.sourceID), Self.source(Self.otherID)])
    }

    private static func source(_ id: String) -> Source {
        Source(id: id, kind: .opds, name: id, baseURL: URL(string: "https://books.example/opds"))
    }

    private static func seriesID(_ key: String, in sourceID: String = sourceID) -> String {
        "\(sourceID):series:\(key)"
    }

    /// Adds a series with three volumes, "<key>-1" to "<key>-3".
    private func addSeries(_ key: String, in sourceID: String = sourceID, id: String? = nil) throws {
        let series = Series(id: id ?? Self.seriesID(key, in: sourceID), sourceID: sourceID, title: key)
        try catalog.upsertCatalog(
            sourceID: sourceID, series: [series],
            volumes: (1...3).map { Volume(id: "\(key)-\($0)", sourceID: sourceID, seriesID: series.id, title: key) },
            pruneMissing: false
        )
    }

    private func read(_ volumeID: String, page: Int = 0, isCompleted: Bool = false, locator: BookLocator? = nil) throws {
        try progress.saveProgress(ReadingProgress(
            volumeID: volumeID, editionKey: "default", pageIndex: page, totalPages: 10, isCompleted: isCompleted,
            bookLocator: locator
        ))
    }

    private func choose(_ direction: ReadingDirection, _ target: DirectionTarget, in sourceID: String = sourceID) throws {
        try directions.edit(target, direction: direction, scope: .local(sourceID: sourceID))
    }

    private func choices(in sourceID: String = sourceID) throws -> [DirectionTarget: ReadingDirection] {
        try directions.choices(in: .local(sourceID: sourceID))
    }

    private func execute(_ sql: String, _ arguments: StatementArguments = []) throws {
        try database.dbQueue.write { try $0.execute(sql: sql, arguments: arguments) }
    }

    private func addLibrary(_ key: String, with seriesID: String, in sourceID: String = sourceID) throws {
        let id = OPDSLibrary.makeID(sourceID: sourceID, remoteKey: key)
        try execute(
            "INSERT INTO opds_libraries (id, sourceID, remoteKey, name) VALUES (?, ?, ?, ?)", [id, sourceID, key, key]
        )
        try execute(
            "INSERT INTO opds_library_series (libraryID, seriesID, sourceID) VALUES (?, ?, ?)", [id, seriesID, sourceID]
        )
    }

    private func addEntry(_ key: String, in sourceID: String = sourceID) throws {
        try execute(
            "INSERT INTO opds_series_entries (sourceID, libraryID, address, title, listedAt) VALUES (?, '', ?, ?, 0)",
            [sourceID, "https://books.example/opds/series/\(key)", key]
        )
    }

    private func seriesIDs(in sourceID: String = sourceID) throws -> Set<String> {
        try database.dbQueue.read { db in
            try String.fetchSet(db, sql: "SELECT id FROM series WHERE sourceID = ?", arguments: [sourceID])
        }
    }

    private func volumeIDs(in sourceID: String = sourceID) throws -> Set<String> {
        try database.dbQueue.read { db in
            try String.fetchSet(db, sql: "SELECT id FROM volumes WHERE sourceID = ?", arguments: [sourceID])
        }
    }

    private func browsesLive() throws -> Bool? {
        try catalog.fetchSources().first { $0.id == Self.sourceID }?.browsesLive
    }

    @Test(arguments: Use.allCases)
    func aSeriesWithOneVolumeInUseStaysWhole(_ use: Use) throws {
        try addSeries("a")
        var open: Set<String> = []
        func download(_ state: DownloadState) throws {
            try downloads.updateState(sourceID: Self.sourceID, volumeID: "a-2", editionKey: "default", state: state)
        }
        switch use {
        case .finished: try read("a-2", isCompleted: true)
        case .readToAPage: try read("a-2", page: 3)
        case .readByLocator:
            try read("a-2", locator: BookLocator(chapterIndex: 0, chapterProgress: 0.5, bookProgress: 0))
        case .downloaded: try download(.completed(localPath: "a-2.cbz", byteSize: 1))
        case .queued: try downloads.enqueue(sourceID: Self.sourceID, volumeID: "a-2", editionKey: "default")
        case .paused: try download(.paused)
        case .failed: try download(.failed(reason: "no"))
        case .open: open = ["a-2"]
        }

        #expect(try catalog.unusedSeriesCount(sourceID: Self.sourceID, openVolumeIDs: open) == 0)
        #expect(try catalog.removeUnusedSeries(sourceID: Self.sourceID, openVolumeIDs: open) == 0)
        try catalog.storeAsLive(Self.source(Self.sourceID), openVolumeIDs: open, directions: [:])

        #expect(try volumeIDs() == ["a-1", "a-2", "a-3"])
    }

    @Test func theOthersGoWithTheirDirections() throws {
        try addSeries("used")
        try read("used-1", page: 1)
        try addSeries("b")
        try addSeries("c", id: "\(Self.sourceID):standalone:c")
        try addSeries("d")
        try read("d-1")
        try downloads.updateState(sourceID: Self.sourceID, volumeID: "d-2", editionKey: "default", state: .remote)
        try choose(.rtl, .localSeries("used"))
        try choose(.rtl, .localSeries("b"))
        try choose(.rtl, .localTitle("c"))
        try addLibrary("manga", with: Self.seriesID("b"))
        try addEntry("b")
        try choose(.rtl, .localLibrary("manga"))

        #expect(try catalog.unusedSeriesCount(sourceID: Self.sourceID, openVolumeIDs: []) == 3)
        #expect(try catalog.removeUnusedSeries(sourceID: Self.sourceID, openVolumeIDs: []) == 3)

        #expect(try seriesIDs() == [Self.seriesID("used")])
        #expect(try volumeIDs() == ["used-1", "used-2", "used-3"])
        #expect(try choices() == [.localSeries("used"): .rtl, .localLibrary("manga"): .rtl])
        // The start of the app takes series only.
        #expect(try catalog.fetchOPDSLibraries(sourceID: Self.sourceID).map(\.remoteKey) == ["manga"])
        #expect(try database.dbQueue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM opds_series_entries") } == 1)
        #expect(try browsesLive() == false)
    }

    @Test func anotherSourceKeepsEverything() async throws {
        try addSeries("a")
        try addSeries("z", in: Self.otherID)
        try addLibrary("manga", with: Self.seriesID("z", in: Self.otherID), in: Self.otherID)
        try addEntry("z", in: Self.otherID)
        try choose(.rtl, .localSeries("z"), in: Self.otherID)
        try choose(.rtl, .localLibrary("manga"), in: Self.otherID)

        try catalog.storeAsLive(Self.source(Self.sourceID), openVolumeIDs: [], directions: [:])

        #expect(try seriesIDs() == [])
        #expect(try volumeIDs(in: Self.otherID) == ["z-1", "z-2", "z-3"])
        #expect(try catalog.fetchOPDSLibraries(sourceID: Self.otherID).count == 1)
        #expect(try await catalog.opdsEntries(sourceID: Self.otherID).count == 1)
        #expect(try choices(in: Self.otherID) == [.localSeries("z"): .rtl, .localLibrary("manga"): .rtl])
    }

    @Test func makingASourceLiveTakesItsLibrariesAndEntriesAndKeepsTheDirectionsOfTheLibraries() async throws {
        try addSeries("a")
        try read("a-1", page: 1)
        try addSeries("gone")
        try choose(.ltr, .localSeries("gone"))
        try addLibrary("manga", with: Self.seriesID("a"))
        try addEntry("a")
        try choose(.rtl, .localLibrary("manga"))

        try catalog.storeAsLive(Self.source(Self.sourceID), openVolumeIDs: [], directions: [:])

        #expect(try catalog.fetchOPDSLibraries(sourceID: Self.sourceID).isEmpty)
        #expect(try await catalog.opdsEntries(sourceID: Self.sourceID).isEmpty)
        #expect(try choices() == [.localLibrary("manga"): .rtl])
        #expect(try browsesLive() == true)
        #expect(try seriesIDs() == [Self.seriesID("a")])
    }

    @Test func aDownloadWithoutAVolumeKeepsTheDirectionsItOpensIn() throws {
        try addSeries("gone")
        try addSeries("other")
        try addLibrary("manga", with: Self.seriesID("gone"))
        try choose(.rtl, .localSeries("gone"))
        try choose(.rtl, .localSeries("other"))
        try choose(.rtl, .localLibrary("manga"))
        try downloads.enqueue(
            sourceID: Self.sourceID, volumeID: "elsewhere", editionKey: "default",
            directionContext: DirectionContext(target: .localSeries("gone"), libraries: [.localLibrary("manga")])
        )

        try catalog.storeAsLive(Self.source(Self.sourceID), openVolumeIDs: [], directions: [:])

        #expect(try seriesIDs() == [])
        #expect(try choices() == [.localSeries("gone"): .rtl, .localLibrary("manga"): .rtl])
    }

    @Test(arguments: [false, true])
    func aCompleteReadTakesTheDirectionsOfLibrariesThatItDidNotFind(findsASeries: Bool) throws {
        try catalog.storeAsLive(Self.source(Self.sourceID), openVolumeIDs: [], directions: [:])
        try catalog.upsertSources([Self.source(Self.sourceID)])
        try choose(.ltr, .localSource)
        for key in ["found", "gone", "noted"] {
            try choose(.rtl, .localLibrary(key))
        }
        try choose(.rtl, .localLibrary("gone"), in: Self.otherID)
        try downloads.enqueue(
            sourceID: Self.sourceID, volumeID: "elsewhere", editionKey: "default",
            directionContext: DirectionContext(target: nil, libraries: [.localLibrary("noted")])
        )
        if findsASeries {
            try addSeries("a")
            try addLibrary("found", with: Self.seriesID("a"))
        }
        let all = try choices()

        try catalog.finishCompleteCrawl(sourceID: Self.sourceID, goneVolumeIDs: [], openVolumeIDs: [])
        #expect(try choices() == all)
        try catalog.finishCompleteCrawl(
            sourceID: Self.sourceID, goneVolumeIDs: [], openVolumeIDs: [],
            crawledLibraryIDs: Set(catalog.fetchOPDSLibraries(sourceID: Self.sourceID).map(\.id)),
            crawledSeriesIDs: seriesIDs()
        )

        #expect(try choices() == (findsASeries
            ? [.localSource: .ltr, .localLibrary("found"): .rtl, .localLibrary("noted"): .rtl] : all))
        #expect(try choices(in: Self.otherID) == [.localLibrary("gone"): .rtl])
    }

    @Test func aSourceThatWasNeverLiveLosesTheDirectionOfAGoneLibraryOnceNoDownloadNotesIt() throws {
        try addSeries("a")
        try addLibrary("found", with: Self.seriesID("a"))
        try addLibrary("gone", with: Self.seriesID("a"))
        try choose(.rtl, .localLibrary("found"))
        try choose(.rtl, .localLibrary("gone"))
        try downloads.enqueue(
            sourceID: Self.sourceID, volumeID: "elsewhere", editionKey: "default",
            directionContext: DirectionContext(target: nil, libraries: [.localLibrary("gone")])
        )
        func finishCrawl() throws {
            try catalog.finishCompleteCrawl(
                sourceID: Self.sourceID, goneVolumeIDs: [], openVolumeIDs: [],
                crawledLibraryIDs: [OPDSLibrary.makeID(sourceID: Self.sourceID, remoteKey: "found")],
                crawledSeriesIDs: [Self.seriesID("a")]
            )
        }

        try finishCrawl()
        #expect(try catalog.fetchOPDSLibraries(sourceID: Self.sourceID).map(\.remoteKey) == ["found"])
        #expect(try choices() == [.localLibrary("found"): .rtl, .localLibrary("gone"): .rtl])

        try execute("DELETE FROM downloads WHERE volumeID = 'elsewhere'")
        try finishCrawl()
        #expect(try choices() == [.localLibrary("found"): .rtl])
    }

    /// The book that is stored is from before the move or was opened at the new address since. The crawl does not find it.
    @Test(arguments: [false, true])
    func aSourceThatWasNeverLiveLosesTheDirectionsAfterAMoveOnlyWithABookFromBefore(isFromBefore: Bool) async throws {
        let (old, new) = (URL(string: "https://old.example/opds")!, URL(string: "https://new.example/opds")!)
        func book(_ key: String, at address: URL) -> (series: Series, volume: Volume) {
            let series = Series(id: Self.seriesID(key), sourceID: Self.sourceID, title: key)
            let id = "\(Self.sourceID):vol:\(address.absoluteString)/book/\(key)"
            return (series, Volume(id: id, sourceID: Self.sourceID, seriesID: series.id, title: key))
        }
        let stored = book("stored", at: isFromBefore ? old : new)
        let found = book("found", at: new)
        try catalog.upsertCatalog(
            sourceID: Self.sourceID, series: [stored.series], volumes: [stored.volume], pruneMissing: false
        )
        try catalog.upsertSources([Source(id: Self.sourceID, kind: .opds, name: "a", baseURL: new)])
        try choose(.rtl, .localLibrary("manga"))

        try await catalog.addCrawled(
            series: [found.series], volumes: [found.volume], sourceID: Self.sourceID, isComplete: true,
            formerAddresses: [old], serversBeforeMove: [#require(WebOrigin(old))]
        )

        #expect(try choices() == (isFromBefore ? [:] : [.localLibrary("manga"): .rtl]))
    }

    /// The second is the last step of the write, so that no step before it can be in a write of its own.
    @Test(arguments: ["DELETE ON series", "INSERT ON direction_clean_choices"])
    func aFailureInTheWriteLeavesTheWholeCopy(step: String) async throws {
        try addSeries("used")
        try read("used-1", page: 1)
        try addSeries("b")
        try addLibrary("manga", with: Self.seriesID("b"))
        try addEntry("b")
        try choose(.rtl, .localLibrary("manga"))
        try execute("CREATE TRIGGER fail BEFORE \(step) BEGIN SELECT RAISE(ABORT, 'no'); END")

        #expect(throws: DatabaseError.self) {
            try catalog.storeAsLive(
                Self.source(Self.sourceID), openVolumeIDs: [], directions: [Self.seriesID("used"): .rtl]
            )
        }

        #expect(try seriesIDs() == [Self.seriesID("used"), Self.seriesID("b")])
        #expect(try volumeIDs().count == 6)
        #expect(try catalog.fetchOPDSLibraries(sourceID: Self.sourceID).count == 1)
        #expect(try await catalog.opdsEntries(sourceID: Self.sourceID).count == 1)
        #expect(try choices() == [.localLibrary("manga"): .rtl])
        #expect(try browsesLive() == false)
    }

    @Test func aKeptSeriesGetsTheDirectionGivenUnlessItHasItsOwn() throws {
        try addSeries("a")
        try addSeries("b")
        try addSeries("c", id: "\(Self.sourceID):standalone:c")
        try addSeries("gone")
        for volume in ["a-1", "b-1", "c-1"] {
            try read(volume, page: 1)
        }
        try choose(.ltr, .localSeries("b"))

        try catalog.storeAsLive(
            Self.source(Self.sourceID), openVolumeIDs: [],
            directions: [
                Self.seriesID("a"): .rtl, Self.seriesID("b"): .rtl, "\(Self.sourceID):standalone:c": .rtl,
                Self.seriesID("gone"): .rtl,
            ]
        )

        #expect(try choices() == [.localSeries("a"): .rtl, .localSeries("b"): .ltr, .localTitle("c"): .rtl])
    }
}
