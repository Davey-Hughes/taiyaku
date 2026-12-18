import Foundation
import Testing
@testable import AppUI
import CoreModels
@testable import ReaderEngine
import Storage
import TaiyakuAPI

@Suite("Cross-edition and cross-media-kind offer acceptance", .serialized)
@MainActor
struct CrossEditionOfferTests {
    private func makeEdition(_ key: String, mediaKind: MediaKind, pageCount: Int = 200, isDefault: Bool = false) -> Edition {
        Edition(
            id: "home:vol-1:\(key)",
            key: key,
            label: key.uppercased(),
            pageCount: pageCount,
            isDefault: isDefault,
            mediaKind: mediaKind,
            volumeID: "home:work:vol-1"
        )
    }

    @Test("Same-edition offer resolves sameModeTarget with landAtEnd on finish")
    func testSameEditionOfferResolvesSameModeTargetWithLandAtEndOnFinish() {
        let comicRaw = makeEdition("raw", mediaKind: .comic, pageCount: 180, isDefault: true)
        let comicFinish = ReadingProgress(
            volumeID: "home:work:vol-1",
            editionKey: "raw",
            pageIndex: 179,
            totalPages: 180,
            isCompleted: true
        )
        let comicDest = ReconciledOfferDestination.resolve(
            accepted: comicFinish,
            currentEditionKey: "raw",
            isBookSession: false,
            hydratedEditions: [comicRaw],
            allVolumeEditions: [comicRaw]
        )
        if case .sameModeTarget(let target) = comicDest {
            #expect(target.editionKey == "raw")
            #expect(target.pageIndex == 179)
            #expect(target.landAtEnd == true)
            #expect(target.bookProgress == nil)
        } else {
            Issue.record("Expected .sameModeTarget for same-edition comic finish, got \(comicDest)")
        }

        let bookEn = makeEdition("en", mediaKind: .epub, pageCount: 200, isDefault: true)
        let bookFinish = ReadingProgress(
            volumeID: "home:work:vol-1",
            editionKey: "en",
            pageIndex: 199,
            totalPages: 200,
            isCompleted: true,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.96)
        )
        let bookDest = ReconciledOfferDestination.resolve(
            accepted: bookFinish,
            currentEditionKey: "en",
            isBookSession: true,
            hydratedEditions: [bookEn],
            allVolumeEditions: [bookEn]
        )
        if case .sameModeTarget(let target) = bookDest {
            #expect(target.editionKey == "en")
            #expect(target.landAtEnd == true)
            #expect(target.bookProgress == 1.0)
        } else {
            Issue.record("Expected .sameModeTarget for same-edition book finish, got \(bookDest)")
        }
    }

    @Test("Cross-edition EPUB finish resolves switchBookEdition with landAtEnd and bookProgress 1.0")
    func testCrossEditionBookFinishResolvesSwitchBookEdition() {
        let en = makeEdition("en", mediaKind: .epub, pageCount: 200, isDefault: true)
        let jp = makeEdition("jp", mediaKind: .epub, pageCount: 240)
        let finish = ReadingProgress(
            volumeID: "home:work:vol-1",
            editionKey: "jp",
            pageIndex: 239,
            totalPages: 240,
            isCompleted: true,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.98)
        )

        let destination = ReconciledOfferDestination.resolve(
            accepted: finish,
            currentEditionKey: "en",
            isBookSession: true,
            hydratedEditions: [en, jp],
            allVolumeEditions: [en, jp]
        )

        if case .switchBookEdition(let edition, let target) = destination {
            #expect(edition.key == "jp")
            #expect(target.editionKey == "jp")
            #expect(target.landAtEnd == true)
            #expect(target.bookProgress == 1.0)
        } else {
            Issue.record("Expected .switchBookEdition, got \(destination)")
        }
    }

    @Test("Cross-edition comic finish resolves sameModeTarget targeting the finished comic edition")
    func testCrossEditionComicFinishResolvesSameModeTarget() {
        let raw = makeEdition("raw", mediaKind: .comic, pageCount: 200, isDefault: true)
        let en = makeEdition("en", mediaKind: .comic, pageCount: 196)
        let finish = ReadingProgress(
            volumeID: "home:work:vol-1",
            editionKey: "en",
            pageIndex: 195,
            totalPages: 196,
            isCompleted: true
        )

        let destination = ReconciledOfferDestination.resolve(
            accepted: finish,
            currentEditionKey: "raw",
            isBookSession: false,
            hydratedEditions: [raw, en],
            allVolumeEditions: [raw, en]
        )

        if case .sameModeTarget(let target) = destination {
            #expect(target.editionKey == "en")
            #expect(target.pageIndex == 195)
            #expect(target.landAtEnd == true)
            #expect(target.bookProgress == nil)
        } else {
            Issue.record("Expected .sameModeTarget for cross-edition comic finish, got \(destination)")
        }
    }

    @Test("Cross-media-kind finish switches between comic mode and book mode")
    func testCrossMediaKindFinishSwitchesReaderMode() {
        let raw = makeEdition("raw", mediaKind: .comic, pageCount: 200, isDefault: true)
        let novel = makeEdition("novel", mediaKind: .epub, pageCount: 300)

        let novelFinish = ReadingProgress(
            volumeID: "home:work:vol-1",
            editionKey: "novel",
            pageIndex: 299,
            totalPages: 300,
            isCompleted: true,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 1.0)
        )
        let toBook = ReconciledOfferDestination.resolve(
            accepted: novelFinish,
            currentEditionKey: "raw",
            isBookSession: false,
            hydratedEditions: [raw],
            allVolumeEditions: [raw, novel]
        )
        if case .switchToBookMode(let edition, let target) = toBook {
            #expect(edition.key == "novel")
            #expect(target.editionKey == "novel")
            #expect(target.landAtEnd == true)
            #expect(target.bookProgress == 1.0)
        } else {
            Issue.record("Expected .switchToBookMode, got \(toBook)")
        }

        let comicFinish = ReadingProgress(
            volumeID: "home:work:vol-1",
            editionKey: "raw",
            pageIndex: 199,
            totalPages: 200,
            isCompleted: true
        )
        let toComic = ReconciledOfferDestination.resolve(
            accepted: comicFinish,
            currentEditionKey: "novel",
            isBookSession: true,
            hydratedEditions: [novel],
            allVolumeEditions: [raw, novel]
        )
        if case .switchToComicMode(let edition, let target) = toComic {
            #expect(edition.key == "raw")
            #expect(target.editionKey == "raw")
            #expect(target.pageIndex == 199)
            #expect(target.landAtEnd == true)
            #expect(target.bookProgress == nil)
        } else {
            Issue.record("Expected .switchToComicMode, got \(toComic)")
        }
    }

    @Test("Unavailable cross-edition finish falls back to current edition end")
    func testUnavailableCrossEditionFinishFallsBackToCurrentEditionEnd() {
        let raw = makeEdition("raw", mediaKind: .comic, pageCount: 200, isDefault: true)
        let missingFinish = ReadingProgress(
            volumeID: "home:work:vol-1",
            editionKey: "deleted-epub",
            pageIndex: 999,
            totalPages: 1000,
            isCompleted: true,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 1.0)
        )

        let destination = ReconciledOfferDestination.resolve(
            accepted: missingFinish,
            currentEditionKey: "raw",
            isBookSession: false,
            hydratedEditions: [raw],
            allVolumeEditions: [raw]
        )
        #expect(destination == .fallbackCurrentEditionEnd(editionKey: "raw", isBook: false))
    }

    @Test("Cross-edition finish offer flow sends 0 PUTs on accept and lists finish save id on next turn", arguments: ["en", "novel"])
    func testCrossEditionFinishOfferFlowSendsZeroPuts(otherEdition: String) async throws {
        let suiteName = "taiyaku.cross-edition.\(UUID().uuidString)"
        let userDefaults = try #require(UserDefaults(suiteName: suiteName))
        let database = try DatabaseManager.inMemory()
        let server = ProgressServerStub(checkedSaves: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let env = AppEnvironment(
            database: database,
            userDefaults: userDefaults,
            urlSession: URLSession(configuration: config),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await env.storedPathRewrite?.value
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let source = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(server.host)")!)
        try env.catalogStore.upsertSources([source])
        let volumeID = TaiyakuClient.volumeID(sourceID: source.id, slug: "vol-1")
        let editions = [
            Edition(id: "home:vol-1:raw", key: "raw", label: "Raw", pageCount: 200, isDefault: true, mediaKind: .comic, volumeID: volumeID),
            Edition(id: "home:vol-1:en", key: "en", label: "English", pageCount: 200, isDefault: false, mediaKind: .comic, volumeID: volumeID),
            Edition(id: "home:vol-1:novel", key: "novel", label: "Novel", pageCount: 200, isDefault: false, mediaKind: .epub, volumeID: volumeID),
        ]
        let series = Series(id: "home:series:vol-1", sourceID: source.id, title: "vol-1", volumeCount: 1, unreadCount: 1)
        let volume = Volume(id: volumeID, sourceID: source.id, seriesID: series.id, title: "vol-1", mediaKind: .comic, editions: editions)
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: editions,
            pruneMissing: false
        )
        env.reloadFromStore()

        let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
        server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: baseTime, save: "w1")

        let session = env.makeReaderSession(volume: volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        reader.show(ReadingProgress(volumeID: volumeID, editionKey: "raw", pageIndex: 10, totalPages: 200))
        reader.opened(with: prepared)
        await env.waitForPendingProgressSyncs()

        // Another device finishes another edition ("en" comic or "novel" epub).
        server.hold(
            slug: "vol-1",
            edition: otherEdition,
            slot: 199,
            updated: baseTime.addingTimeInterval(60),
            isCompleted: true,
            save: "finish-other"
        )

        // Phone turns a page in "raw" -> 409 offers the cross-edition finish.
        reader.readerMoved(to: ReadingProgress(volumeID: volumeID, editionKey: "raw", pageIndex: 11, totalPages: 200))
        await env.waitForPendingProgressSyncs()

        let offered = try #require(reader.offer)
        #expect(offered.editionKey == otherEdition)
        #expect(offered.isCompleted == true)
        #expect(ServerPositionOffer.title(for: offered) == "Finished on another device. Go to the last page")
        #expect(server.puts.count == 1)
        #expect(server.puts[0].status == 409)

        // Accepting the cross-edition finish sends 0 additional PUTs.
        let accepted = try #require(reader.acceptOffer())
        #expect(accepted.editionKey == otherEdition)
        #expect(accepted.isCompleted == true)
        await env.waitForPendingProgressSyncs()
        await env.syncPendingProgress()
        #expect(server.puts.count == 1)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // A subsequent turn in the accepted edition lists the finish's save id in knew and succeeds with 204.
        let nextTurn = ReadingProgress(
            volumeID: volumeID,
            editionKey: otherEdition,
            pageIndex: 198,
            totalPages: 200,
            isCompleted: false,
            bookLocator: otherEdition == "novel"
                ? BookLocator(chapterIndex: 9, chapterProgress: 0.9, bookProgress: 198.0 / 199.0)
                : nil
        )
        reader.readerMoved(to: nextTurn)
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.count == 2)
        #expect(server.puts[1].status == 204)
        #expect(server.puts[1].body.edition == otherEdition)
        #expect(server.puts[1].body.knew?[otherEdition] == ["finish-other"])
        reader.close()
    }
}
