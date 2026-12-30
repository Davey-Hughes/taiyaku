import CoreModels
import Foundation
import Storage
import Testing
@testable import AppUI

@Suite(.timeLimit(.minutes(1)))
struct DirectionIdentityEdgeTests {
    private let catalog: CatalogStore
    private let identity: DirectionIdentity
    private let home = Source(id: "home", kind: .taiyaku, name: "Home")
    private let device = Source(id: "device", kind: .local, name: "On Device")

    /// A server whose list of series is known, and none of whose books are.
    init() throws {
        catalog = CatalogStore(database: try DatabaseManager.inMemory())
        identity = DirectionIdentity(catalogStore: catalog)
        try catalog.upsertSources([home, device])
        try catalog.upsertCatalog(sourceID: home.id, series: [
            Series(id: "home:series:10", sourceID: home.id, title: "Moon Tide", volumeCount: 2),
            Series(id: "home:unfiled:harbour", sourceID: home.id, title: "Moon Harbour", itemKind: .book),
        ], volumes: [])
        let library = TaiyakuLibrary(id: "home:library:3", sourceID: home.id, remoteID: 3, name: "Manga")
        try catalog.upsertTaiyakuLibraries(sourceID: home.id, libraries: [library], seriesMemberships: [
            .init(libraryID: library.id, seriesID: "home:series:10", sourceID: home.id),
            .init(libraryID: library.id, seriesID: "home:unfiled:harbour", sourceID: home.id),
        ], volumeMemberships: [])
    }

    private func volume(_ id: String, in seriesID: String, of source: Source) -> Volume {
        Volume(id: id, sourceID: source.id, seriesID: seriesID, title: "Moon")
    }

    /// A finished download that keeps what was known of its book's direction when it was made.
    private func download(_ volumeID: String, of source: Source, saved: DirectionContext?) -> DownloadRecord {
        DownloadRecord(
            sourceID: source.id, volumeID: volumeID, editionKey: "raw",
            state: .completed(localPath: "/tmp/moon.cbz", byteSize: 1), directionContext: saved
        )
    }

    // MARK: - A server whose books are not known yet

    @Test func aBookNotListedYetTakesTheLibrariesOfItsSeriesNotThoseOfItsDownload() {
        let old = DirectionContext(target: .series(10), libraries: [.library(1)])
        let context = identity.context(
            for: volume("home:work:tide-1", in: "home:series:10", of: home),
            source: home, download: download("home:work:tide-1", of: home, saved: old)
        )
        #expect(context == DirectionContext(target: .series(10), libraries: [.library(3)]))
    }

    @Test(arguments: [DirectionTarget.series(10), .work(slug: "harbour")])
    func aDownloadLearnsTheLibrariesThatItsSeriesIsInNow(target: DirectionTarget) {
        let record = download("home:work:1", of: home, saved: .init(target: target, libraries: [.library(1)]))
        #expect(
            identity.authoritativeCatalogContext(for: record, source: home)
                == DirectionContext(target: target, libraries: [.library(3)])
        )
    }

    @Test(arguments: [DirectionTarget.series(11), .work(slug: "gone"), .global, nil])
    func aDownloadKeepsWhatItHasWhenTheLibraryDoesNotKnowItsSeries(target: DirectionTarget?) {
        let record = download("home:work:1", of: home, saved: .init(target: target, libraries: [.library(1)]))
        #expect(identity.authoritativeCatalogContext(for: record, source: home) == nil)
    }

    @Test func aSingleBookIsKnownByItsNameOnTheServerBeforeItsVolumeIs() {
        let book = Series(id: "home:unfiled:harbour", sourceID: home.id, title: "Moon Harbour", itemKind: .book)
        #expect(
            identity.context(for: book, source: home)
                == DirectionContext(target: .work(slug: "harbour"), libraries: [.library(3)])
        )
    }

    // MARK: - What a download kept of another kind of source

    @Test func aDownloadFromAServerIgnoresChoicesOfTheDevice() {
        let saved = DirectionContext(target: .localSeries("moon"), libraries: [.library(3), .localSource])
        let context = identity.context(
            for: volume("home:work:1", in: "home:offline-downloads", of: home),
            source: home, download: download("home:work:1", of: home, saved: saved)
        )
        #expect(context == DirectionContext(target: nil, libraries: [.library(3)]))
    }

    @Test(arguments: [
        (DirectionTarget.localTitle("moon"), DirectionTarget.localTitle("moon")),
        (.localSeries("moon"), .localSeries("moon")),
        (.series(10), nil),
        (nil, nil),
    ] as [(DirectionTarget?, DirectionTarget?)])
    func anImportIgnoresChoicesOfAServer(saved: DirectionTarget?, used: DirectionTarget?) {
        let context = identity.context(
            for: volume("device:1", in: "device:offline-downloads", of: device),
            source: device, download: download("device:1", of: device, saved: .init(target: saved, libraries: [.library(3)]))
        )
        #expect(context == DirectionContext(target: used, libraries: [.localSource]))
    }

    @Test(arguments: [
        ("device:imports", DirectionTarget.localTitle("device:1")),
        ("device:series: ", nil),
        ("device:standalone: ", nil),
    ] as [(String, DirectionTarget?)])
    func anImportWithoutANamedSeriesNeverSharesAChoiceUnderABlankName(seriesID: String, target: DirectionTarget?) {
        let context = identity.context(for: volume("device:1", in: seriesID, of: device), source: device)
        #expect(context == DirectionContext(target: target, libraries: [.localSource]))
    }
}
