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
        let userDefaults = InMemoryUserDefaults(suiteName: suiteName)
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

    private func makeMultiEditionEnv() async throws -> (
        env: AppEnvironment,
        server: ProgressServerStub,
        source: Source,
        volume: Volume,
        editions: [Edition],
        cleanup: () -> Void
    ) {
        let suiteName = "taiyaku.cross-edition.\(UUID().uuidString)"
        let userDefaults = InMemoryUserDefaults(suiteName: suiteName)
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
        return (env, server, source, volume, editions, {
            userDefaults.removePersistentDomain(forName: suiteName)
        })
    }

    @Test("prepareTaiyakuReader offers unknown newer non-finish in another edition without adopting it")
    func testPrepareTaiyakuReaderOffersUnknownNewerNonFinishInOtherEdition() async throws {
        let fix = try await makeMultiEditionEnv()
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_000_000)

        try fix.env.progressStore.recordServerPositionKnown(
            volumeID: fix.volume.id,
            sourceID: fix.source.id,
            editionKey: "en",
            saveID: "w1",
            seqFloor: 0
        )
        let waiting = ReadingProgress(
            volumeID: fix.volume.id,
            editionKey: "en",
            pageIndex: 11,
            totalPages: 200,
            updatedAt: baseTime.addingTimeInterval(30)
        )
        let seq = try fix.env.progressStore.nextSaveSequence(volumeID: fix.volume.id)
        try fix.env.progressStore.saveProgress(
            waiting,
            needsSync: true,
            metadata: PendingProgressSaveMetadata(
                saveID: "p-en",
                turnKnew: ["en": ["w1"]],
                mayHaveArrived: false,
                saveSeq: seq
            )
        )
        try fix.env.progressStore.recordOwnSaveSent(
            volumeID: fix.volume.id,
            sourceID: fix.source.id,
            editionKey: "en",
            saveID: "p-en",
            seq: seq
        )

        fix.server.hold(slug: "vol-1", edition: "en", slot: 10, updated: baseTime, isCompleted: false, save: "w1")
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 89,
            updated: baseTime.addingTimeInterval(60),
            isCompleted: false,
            save: "r2"
        )

        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: fix.editions,
            explicitEditionKey: nil
        )

        let offer = try #require(prepared.pendingOffersByEdition["en"])
        #expect(offer.refusedEditionKey == "en")
        #expect(offer.offeredPosition.editionKey == "raw")
        #expect(offer.offeredPosition.pageIndex == 89)
        #expect(offer.offeredPosition.isCompleted == false)
        #expect(offer.offeredSaveID == "r2")
        #expect(prepared.resolvedEditionKey == "en")
        #expect(prepared.resolvedPageIndex == 11)
        let storedRows = try fix.env.progressStore.fetchProgress(volumeID: fix.volume.id)
        #expect(storedRows.first(where: { $0.editionKey == "raw" }) == nil)
    }

    @Test("readServerPosition offers unknown newer non-finish in another edition")
    func testReadServerPositionOffersUnknownNewerNonFinishInOtherEdition() async throws {
        let fix = try await makeMultiEditionEnv()
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_000_000)

        try fix.env.progressStore.recordServerPositionKnown(
            volumeID: fix.volume.id,
            sourceID: fix.source.id,
            editionKey: "en",
            saveID: "w1",
            seqFloor: 0
        )
        fix.server.hold(slug: "vol-1", edition: "en", slot: 10, updated: baseTime, isCompleted: false, save: "w1")
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 89,
            updated: baseTime.addingTimeInterval(60),
            isCompleted: false,
            save: "r2"
        )

        let owner = UUID()
        fix.env.holdProgress(volumeID: fix.volume.id, owner: owner)
        let reading = try #require(await fix.env.readServerPosition(
            for: fix.volume,
            editionKey: "en",
            owner: owner
        ))

        guard case .conflicting(let offered) = reading.answer else {
            Issue.record("Expected .conflicting for unknown newer non-finish in raw, got \(reading.answer)")
            return
        }
        #expect(offered.editionKey == "raw")
        #expect(offered.pageIndex == 89)
        #expect(offered.isCompleted == false)
        let pendingOffer = try #require(reading.pendingOffer)
        #expect(pendingOffer.refusedEditionKey == "en")
        #expect(pendingOffer.offeredPosition.editionKey == "raw")
        #expect(pendingOffer.offeredSaveID == "r2")
    }

    @Test("Live 409 cross-edition non-finish accepts with 0 extra PUTs across comic and EPUB, and dismiss sends knew")
    func testLiveRefusalCrossEditionNonFinishAcceptAndDismiss() async throws {
        // Comic -> comic and comic -> EPUB accept flows.
        for otherEdition in ["raw", "novel"] {
            let fix = try await makeMultiEditionEnv()
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
            fix.server.hold(slug: "vol-1", edition: "en", slot: 10, updated: baseTime, save: "w1")

            let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "en")
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            let prepared = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: session.editions,
                explicitEditionKey: "en"
            )
            reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "en", pageIndex: 10, totalPages: 200))
            reader.opened(with: prepared)
            await fix.env.waitForPendingProgressSyncs()

            let targetSlot = otherEdition == "novel" ? 149 : 89
            fix.server.hold(
                slug: "vol-1",
                edition: otherEdition,
                slot: targetSlot,
                updated: baseTime.addingTimeInterval(60),
                isCompleted: false,
                save: "other-2"
            )

            reader.readerMoved(to: ReadingProgress(volumeID: fix.volume.id, editionKey: "en", pageIndex: 11, totalPages: 200))
            await fix.env.waitForPendingProgressSyncs()

            let offered = try #require(reader.offer)
            #expect(offered.editionKey == otherEdition)
            #expect(offered.isCompleted == false)
            #expect(fix.server.puts.count == 1)
            #expect(fix.server.puts[0].status == 409)

            let accepted = try #require(reader.acceptOffer())
            let destination = ReconciledOfferDestination.resolve(
                accepted: accepted,
                currentEditionKey: "en",
                isBookSession: false,
                hydratedEditions: fix.editions.filter { $0.mediaKind == .comic },
                allVolumeEditions: fix.editions
            )
            if otherEdition == "raw" {
                guard case .sameModeTarget(let target) = destination else {
                    Issue.record("Expected .sameModeTarget for comic->comic non-finish, got \(destination)")
                    return
                }
                #expect(target.editionKey == "raw")
                #expect(target.pageIndex == 89)
                #expect(target.landAtEnd == false)
            } else {
                guard case .switchToBookMode(let edition, let target) = destination else {
                    Issue.record("Expected .switchToBookMode for comic->EPUB non-finish, got \(destination)")
                    return
                }
                #expect(edition.key == "novel")
                #expect(target.editionKey == "novel")
                #expect(target.landAtEnd == false)
                #expect(target.bookProgress == 149.0 / 199.0)
            }

            await fix.env.waitForPendingProgressSyncs()
            await fix.env.syncPendingProgress()
            #expect(fix.server.puts.count == 1)
            #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
            reader.close()
        }

        // EPUB -> comic accept flow.
        do {
            let fix = try await makeMultiEditionEnv()
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
            fix.server.hold(slug: "vol-1", edition: "novel", slot: 20, updated: baseTime, save: "n1")

            let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "novel", preferredMediaKind: .epub)
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            let prepared = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: session.editions,
                explicitEditionKey: "novel",
                preferredMediaKind: .epub
            )
            reader.show(ReadingProgress(
                volumeID: fix.volume.id,
                editionKey: "novel",
                pageIndex: 20,
                totalPages: 200,
                bookLocator: BookLocator(chapterIndex: 1, chapterProgress: 0.0, bookProgress: 20.0 / 199.0)
            ))
            reader.opened(with: prepared)
            await fix.env.waitForPendingProgressSyncs()

            fix.server.hold(
                slug: "vol-1",
                edition: "raw",
                slot: 89,
                updated: baseTime.addingTimeInterval(60),
                isCompleted: false,
                save: "r2"
            )
            reader.readerMoved(to: ReadingProgress(
                volumeID: fix.volume.id,
                editionKey: "novel",
                pageIndex: 24,
                totalPages: 200,
                bookLocator: BookLocator(chapterIndex: 1, chapterProgress: 0.2, bookProgress: 24.0 / 199.0)
            ))
            await fix.env.waitForPendingProgressSyncs()

            let offered = try #require(reader.offer)
            #expect(offered.editionKey == "raw")
            #expect(offered.isCompleted == false)
            let accepted = try #require(reader.acceptOffer())
            let destination = ReconciledOfferDestination.resolve(
                accepted: accepted,
                currentEditionKey: "novel",
                isBookSession: true,
                hydratedEditions: fix.editions.filter { $0.mediaKind == .epub },
                allVolumeEditions: fix.editions
            )
            guard case .switchToComicMode(let edition, let target) = destination else {
                Issue.record("Expected .switchToComicMode for EPUB->comic non-finish, got \(destination)")
                return
            }
            #expect(edition.key == "raw")
            #expect(target.editionKey == "raw")
            #expect(target.pageIndex == 89)
            #expect(target.landAtEnd == false)
            await fix.env.waitForPendingProgressSyncs()
            await fix.env.syncPendingProgress()
            #expect(fix.server.puts.count == 1)
            #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
            reader.close()
        }

        // Dismiss flow sends "en" with "raw"'s save id in knew (204).
        do {
            let fix = try await makeMultiEditionEnv()
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
            fix.server.hold(slug: "vol-1", edition: "en", slot: 10, updated: baseTime, save: "w1")

            let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "en")
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            let prepared = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: session.editions,
                explicitEditionKey: "en"
            )
            reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "en", pageIndex: 10, totalPages: 200))
            reader.opened(with: prepared)
            await fix.env.waitForPendingProgressSyncs()

            fix.server.hold(
                slug: "vol-1",
                edition: "raw",
                slot: 89,
                updated: baseTime.addingTimeInterval(60),
                isCompleted: false,
                save: "r2"
            )
            reader.readerMoved(to: ReadingProgress(volumeID: fix.volume.id, editionKey: "en", pageIndex: 11, totalPages: 200))
            await fix.env.waitForPendingProgressSyncs()

            let offered = try #require(reader.offer)
            #expect(offered.editionKey == "raw")
            reader.markOfferDrawn()
            reader.dismissOffer()
            await fix.env.waitForPendingProgressSyncs()

            #expect(fix.server.puts.count == 2)
            #expect(fix.server.puts[0].status == 409)
            #expect(fix.server.puts[1].status == 204)
            #expect(fix.server.puts[1].body.edition == "en")
            #expect(fix.server.puts[1].body.knew?["raw"] == ["r2"])
            reader.close()
        }
    }

    @Test("ServerPositionOffer title includes edition label only for cross-edition non-finish offers")
    func testServerPositionOfferTitleIncludesEditionLabelOnlyWhenCrossEditionNonFinish() {
        let comic = ReadingProgress(volumeID: "home:work:vol-1", editionKey: "raw", pageIndex: 89, totalPages: 200)
        let book = ReadingProgress(
            volumeID: "home:work:vol-1",
            editionKey: "raw",
            pageIndex: 149,
            totalPages: 200,
            bookLocator: BookLocator(chapterIndex: 3, chapterProgress: 0.5, bookProgress: 0.75)
        )
        let finished = ReadingProgress(
            volumeID: "home:work:vol-1",
            editionKey: "raw",
            pageIndex: 199,
            totalPages: 200,
            isCompleted: true
        )

        #expect(ServerPositionOffer.title(for: comic, editionLabel: "Japanese") == "Continue from page 90 (Japanese)")
        #expect(ServerPositionOffer.title(for: book, editionLabel: "Japanese") == "Continue from 75% (Japanese)")
        #expect(ServerPositionOffer(position: comic, editionLabel: "  Japanese  ", onAccept: {}, onDismiss: {}).title == "Continue from page 90 (Japanese)")
        // Blank or whitespace labels passed directly never render empty "()".
        #expect(ServerPositionOffer.title(for: comic, editionLabel: "") == "Continue from page 90")
        #expect(ServerPositionOffer.title(for: comic, editionLabel: "   \t  ") == "Continue from page 90")
        #expect(ServerPositionOffer.title(for: book, editionLabel: "   ") == "Continue from 75%")
        // Same-edition and finish titles remain unchanged.
        #expect(ServerPositionOffer.title(for: comic) == "Continue from page 90")
        #expect(ServerPositionOffer.title(for: book) == "Continue from 75%")
        #expect(ServerPositionOffer.title(for: finished, editionLabel: "Japanese") == "Finished on another device. Go to the last page")

        let blankEdition = Edition(
            id: "home:vol-1:raw",
            key: "raw",
            label: "   \t ",
            pageCount: 200,
            isDefault: true,
            mediaKind: .comic,
            volumeID: "home:work:vol-1"
        )
        let emptyEdition = Edition(
            id: "home:vol-1:raw",
            key: "raw",
            label: "",
            pageCount: 200,
            isDefault: true,
            mediaKind: .comic,
            volumeID: "home:work:vol-1"
        )
        let labeledEdition = Edition(
            id: "home:vol-1:raw",
            key: "raw",
            label: "Japanese",
            pageCount: 200,
            isDefault: true,
            mediaKind: .comic,
            volumeID: "home:work:vol-1"
        )
        let blankSidecar = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Work", reading: .rtl),
            editions: [
                "raw": TaiyakuSidecarEdition(label: "  ", members: [], spreads: [], credits: [], book: false)
            ],
            hub: "raw"
        )
        let labeledSidecar = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Work", reading: .rtl),
            editions: [
                "raw": TaiyakuSidecarEdition(label: "Japanese", members: [], spreads: [], credits: [], book: false)
            ],
            hub: "raw"
        )

        let whitespaceFallback = ReconciledOfferDestination.offerEditionLabel(
            for: comic,
            currentEditionKey: "en",
            editions: [blankEdition],
            workDetail: blankSidecar
        )
        #expect(whitespaceFallback == "raw")
        #expect(ServerPositionOffer.title(for: comic, editionLabel: whitespaceFallback) == "Continue from page 90 (raw)")

        let emptyFallback = ReconciledOfferDestination.offerEditionLabel(
            for: book,
            currentEditionKey: "en",
            editions: [emptyEdition],
            workDetail: nil
        )
        #expect(emptyFallback == "raw")
        #expect(ServerPositionOffer.title(for: book, editionLabel: emptyFallback) == "Continue from 75% (raw)")

        let sidecarFallback = ReconciledOfferDestination.offerEditionLabel(
            for: comic,
            currentEditionKey: "en",
            editions: [blankEdition],
            workDetail: labeledSidecar
        )
        #expect(sidecarFallback == "Japanese")

        #expect(
            ReconciledOfferDestination.offerEditionLabel(
                for: comic,
                currentEditionKey: "en",
                editions: [labeledEdition],
                workDetail: nil
            ) == "Japanese"
        )
        #expect(
            ReconciledOfferDestination.offerEditionLabel(
                for: comic,
                currentEditionKey: "raw",
                editions: [labeledEdition],
                workDetail: labeledSidecar
            ) == nil
        )
        #expect(
            ReconciledOfferDestination.offerEditionLabel(
                for: finished,
                currentEditionKey: "en",
                editions: [labeledEdition],
                workDetail: labeledSidecar
            ) == nil
        )
        #expect(
            ReconciledOfferDestination.offerEditionLabel(
                for: comic,
                currentEditionKey: nil,
                editions: [labeledEdition],
                workDetail: labeledSidecar
            ) == nil
        )
    }

    @Test("Offline reopen surfaces persisted cross-media non-finish offer scoped by refused edition media kind")
    func testPersistedCrossMediaNonFinishOfferSurfacesOnRefusedEditionOffline() async throws {
        let fix = try await makeMultiEditionEnv()
        defer { fix.cleanup() }

        let novelPosition = ReadingProgress(
            volumeID: fix.volume.id,
            editionKey: "novel",
            pageIndex: 149,
            totalPages: 200,
            isCompleted: false,
            bookLocator: BookLocator(chapterIndex: 3, chapterProgress: 0.5, bookProgress: 0.75)
        )
        let crossMediaOffer = PendingPositionOffer(
            volumeID: fix.volume.id,
            sourceID: fix.source.id,
            refusedEditionKey: "en",
            offeredPosition: novelPosition,
            offeredSaveID: "novel-149",
            answerPositions: [PositionSaveAnswerEntry(edition: "novel", saveID: "novel-149")],
            seqFloor: 0
        )
        try fix.env.progressStore.savePendingOffer(crossMediaOffer)

        #expect(fix.env.persistedPendingOffer(for: fix.volume.id, editionKey: "en", mediaKind: .comic)?.offeredSaveID == "novel-149")
        #expect(fix.env.persistedPendingOffer(for: fix.volume.id, editionKey: "en", mediaKind: .epub) == nil)
        #expect(fix.env.persistedPendingOffer(for: fix.volume.id, editionKey: "novel", mediaKind: .epub) == nil)

        let offlineSession = fix.env.makeReaderSession(volume: fix.volume, editionKey: "en", preferredMediaKind: .comic)
        let offlineReader = ReaderProgressSession(environment: fix.env, session: offlineSession)
        offlineReader.open()
        offlineReader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "en", pageIndex: 10, totalPages: 200))
        offlineReader.openedWithoutAnswer()

        let offered = try #require(offlineReader.offer)
        #expect(offered.editionKey == "novel")
        #expect(offered.isCompleted == false)
        offlineReader.close()
    }

    @Test("Closing a drawn cross-edition offer preserves unsynced local progress in the offered edition")
    func testClosingCrossEditionOfferPreservesUnsyncedFinishInOfferedEdition() async throws {
        let fix = try await makeMultiEditionEnv()
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
        fix.server.hold(slug: "vol-1", edition: "raw", slot: 5, updated: baseTime, isCompleted: false, save: "raw-5")

        // Open `raw` and settle on `raw: 5`.
        let rawSession = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let rawReader = ReaderProgressSession(environment: fix.env, session: rawSession)
        rawReader.open()
        let prep = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: rawSession.editions,
            explicitEditionKey: "raw"
        )
        rawReader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 5, totalPages: 200))
        rawReader.opened(with: prep)
        await fix.env.waitForPendingProgressSyncs()

        // Another device writes `en: 102`; meanwhile this device finishes `en` offline (`en: 199F` stays unsynced).
        fix.server.hold(
            slug: "vol-1",
            edition: "en",
            slot: 102,
            updated: baseTime.addingTimeInterval(60),
            isCompleted: false,
            save: "en-102"
        )
        fix.server.setFailing(["PUT /api/works/vol-1/progress"])
        fix.env.completeVolumeForHandoff(
            volume: fix.volume,
            editionKey: "en",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )
        await fix.env.waitForPendingProgressSyncs()

        // Network recovers and a turn in `raw` hits 409 offering `en: 102` on the open `raw` reader.
        fix.server.setFailing([])
        rawReader.readerMoved(to: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 10, totalPages: 200))
        await fix.env.waitForPendingProgressSyncs()

        let offered = try #require(rawReader.offer)
        #expect(offered.editionKey == "en")
        #expect(offered.pageIndex == 102)
        rawReader.markOfferDrawn()

        // Closing `raw` without answering must abandon `raw: 10` but keep `en: 199F` unsynced.
        rawReader.close()
        await fix.env.waitForPendingProgressSyncs()

        let storedRaw = try #require(try fix.env.progressStore.fetchStoredProgress(volumeID: fix.volume.id, editionKey: "raw"))
        #expect(storedRaw.needsSync == false)
        #expect(fix.env.persistedPendingOffer(for: fix.volume.id, editionKey: "raw", mediaKind: .comic) == nil)

        let storedEn = try #require(try fix.env.progressStore.fetchStoredProgress(volumeID: fix.volume.id, editionKey: "en"))
        #expect(storedEn.progress.pageIndex == 199)
        #expect(storedEn.progress.isCompleted == true)
        #expect(storedEn.needsSync == true)

        await fix.env.syncPendingProgress()
        await fix.env.waitForPendingProgressSyncs()
        #expect(fix.server.isFinished("en"))
        #expect(fix.server.current("en") == 199)
    }

    @Test("Superseded cross-edition waiting turn does not re-offer an already confirmed passed position")
    func testSupersededCrossEditionWaitingTurnDoesNotReofferConfirmedPassedPosition() async throws {
        // Part 1: verify `persistedPendingOffer`, `readServerPosition`, and `prepareTaiyakuReader`.
        do {
            let fix = try await makeMultiEditionEnv()
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
            fix.server.hold(slug: "vol-1", edition: "raw", slot: 102, updated: baseTime, isCompleted: false, save: "raw-102")

            // Open `en`, turn to `en: 2` -> 409 offers `raw: 102`, draw it, then switch edition to `raw`.
            let enSession = fix.env.makeReaderSession(volume: fix.volume, editionKey: "en")
            let reader = ReaderProgressSession(environment: fix.env, session: enSession)
            reader.open()
            let prep = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: enSession.editions,
                explicitEditionKey: "en"
            )
            reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "en", pageIndex: 0, totalPages: 200))
            reader.opened(with: prep)
            reader.readerMoved(to: ReadingProgress(volumeID: fix.volume.id, editionKey: "en", pageIndex: 2, totalPages: 200))
            await fix.env.waitForPendingProgressSyncs()

            let enOffer = try #require(reader.offer)
            #expect(enOffer.editionKey == "raw")
            #expect(enOffer.pageIndex == 102)
            reader.markOfferDrawn()

            // Switch to `raw` (leaving `en: 2` unsynced with stale `turnKnew`), then move past `raw: 102` while PUT fails.
            fix.server.setFailing(["PUT /api/works/vol-1/progress"])
            reader.readerMoved(to: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 102, totalPages: 200))
            while let task = reader.serverCheck { await task.value }
            reader.readerMoved(to: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 5, totalPages: 200))
            await fix.env.waitForPendingProgressSyncs()

            // 1. Offline reopen helper must not return the stale `en -> raw: 102` persisted offer.
            #expect(fix.env.persistedPendingOffer(for: fix.volume.id, editionKey: "en", mediaKind: .comic) == nil)

            // 2. Switching back to `en` (`readServerPosition`) must not re-offer `raw: 102`.
            let owner = UUID()
            fix.env.holdProgress(volumeID: fix.volume.id, owner: owner)
            let reading = try #require(await fix.env.readServerPosition(
                for: fix.volume,
                editionKey: "en",
                owner: owner
            ))
            #expect(reading.answer == .notNewer)
            #expect(reading.pendingOffer == nil)
            reader.close()

            // 3. Reopening `en` (`prepareTaiyakuReader`) drops superseded `en: 2` instead of re-offering `raw: 102`.
            let reopenPrep = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: enSession.editions,
                explicitEditionKey: "en"
            )
            #expect(reopenPrep.pendingOffersByEdition["en"] == nil)
            #expect(try fix.env.progressStore.fetchUnsyncedStoredProgress(volumeID: fix.volume.id, editionKey: "en") == nil)
        }

        // Part 2: verify `handleCheckedSaveConflict` drops superseded `en: 2` on live 409 without re-offering `raw: 102`.
        do {
            let fix = try await makeMultiEditionEnv()
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
            fix.server.hold(slug: "vol-1", edition: "raw", slot: 102, updated: baseTime, isCompleted: false, save: "raw-102")

            // Save `en: 2` offline with empty `turnKnew` (`saveSeq = 1`) and an earlier timestamp so
            // `syncPendingProgress()` (`updatedAt ASC`) syncs `en: 2` before `raw: 5`.
            fix.server.setFailing(["PUT /api/works/vol-1/progress"])
            fix.env.saveProgress(
                ReadingProgress(
                    volumeID: fix.volume.id,
                    editionKey: "en",
                    pageIndex: 2,
                    totalPages: 200,
                    updatedAt: baseTime.addingTimeInterval(10)
                ),
                sourceID: fix.source.id,
                seriesID: fix.volume.seriesID,
                debounceSync: false
            )
            await fix.env.waitForPendingProgressSyncs()

            // Device confirms `raw-102` known and advances to `raw: 5` (`saveSeq = 2`), failing PUT so server stays at `raw: 102`.
            try fix.env.progressStore.recordServerPositionKnown(
                volumeID: fix.volume.id,
                sourceID: fix.source.id,
                editionKey: "raw",
                saveID: "raw-102",
                seqFloor: 1
            )
            fix.env.saveProgress(
                ReadingProgress(
                    volumeID: fix.volume.id,
                    editionKey: "raw",
                    pageIndex: 5,
                    totalPages: 200,
                    updatedAt: baseTime.addingTimeInterval(20)
                ),
                sourceID: fix.source.id,
                seriesID: fix.volume.seriesID,
                debounceSync: false
            )
            await fix.env.waitForPendingProgressSyncs()

            // Re-enable PUTs: `en: 2` syncs first (`updatedAt ASC`), drops on 409 without offering `raw: 102`,
            // and `raw: 5` lands cleanly.
            fix.server.setFailing([])
            await fix.env.syncPendingProgress()
            await fix.env.waitForPendingProgressSyncs()

            let storedEn = try #require(try fix.env.progressStore.fetchStoredProgress(volumeID: fix.volume.id, editionKey: "en"))
            #expect(storedEn.needsSync == false)
            #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: fix.volume.id).isEmpty)
            #expect(fix.server.current("en") == nil)
            #expect(fix.server.current("raw") == 5)
        }

        // Part 3: a volume-superseded finish in `en` (`mayHaveArrived == true`) must not re-offer
        // an already confirmed passed `raw` position across `readServerPosition`, `persistedPendingOffer`,
        // `prepareTaiyakuReader`, or `handleCheckedSaveConflict`, and must preserve both `en` finish and `raw: 5`.
        do {
            let fix = try await makeMultiEditionEnv()
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
            fix.server.hold(slug: "vol-1", edition: "raw", slot: 106, updated: baseTime, isCompleted: false, save: "raw-106")

            // Complete `en` under 502 so `en: 199F` gets `mayHaveArrived == true` (`saveSeq = 1`, empty `turnKnew`).
            fix.server.setFailing(["PUT /api/works/vol-1/progress"])
            fix.server.setFailingStatus(502)
            fix.env.completeVolumeForHandoff(
                volume: fix.volume,
                editionKey: "en",
                mediaKind: .comic,
                totalPages: 200,
                finalChapterIndex: nil
            )
            await fix.env.waitForPendingProgressSyncs()

            // Persist a stale `en -> raw: 106` offer, then confirm `raw-106` known and move to `raw: 5` (`saveSeq = 2`).
            try fix.env.progressStore.savePendingOffer(PendingPositionOffer(
                volumeID: fix.volume.id,
                sourceID: fix.source.id,
                refusedEditionKey: "en",
                offeredPosition: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 106, totalPages: 200),
                offeredSaveID: "raw-106",
                answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "raw-106")],
                seqFloor: 0
            ))
            try fix.env.progressStore.recordServerPositionKnown(
                volumeID: fix.volume.id,
                sourceID: fix.source.id,
                editionKey: "raw",
                saveID: "raw-106",
                seqFloor: 1
            )
            fix.server.setFailingStatus(503)
            fix.env.saveProgress(
                ReadingProgress(
                    volumeID: fix.volume.id,
                    editionKey: "raw",
                    pageIndex: 5,
                    totalPages: 200,
                    updatedAt: Date().addingTimeInterval(10)
                ),
                sourceID: fix.source.id,
                seriesID: fix.volume.seriesID,
                debounceSync: false
            )
            await fix.env.waitForPendingProgressSyncs()

            // 1. `persistedPendingOffer` prunes the stale `en -> raw: 106` offer.
            #expect(fix.env.persistedPendingOffer(for: fix.volume.id, editionKey: "en", mediaKind: .comic) == nil)

            // 2. `readServerPosition` returns `.notNewer` instead of re-offering `raw: 106`.
            let owner = UUID()
            fix.env.holdProgress(volumeID: fix.volume.id, owner: owner)
            let reading = try #require(await fix.env.readServerPosition(
                for: fix.volume,
                editionKey: "en",
                owner: owner
            ))
            #expect(reading.answer == .notNewer)
            #expect(reading.pendingOffer == nil)
            fix.env.releaseProgress(of: fix.volume, owner: owner, sendingSaved: false)

            // 3. `prepareTaiyakuReader` does not re-offer `raw: 106` for `en: 199F`.
            let enSession = fix.env.makeReaderSession(volume: fix.volume, editionKey: "en")
            let prep = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: enSession.editions,
                explicitEditionKey: "en"
            )
            #expect(prep.pendingOffersByEdition["en"] == nil)

            // 4. Syncing uploads both `en: 199F` (at its original saveSeq) and `raw: 5` (newest) with zero offers.
            fix.server.setFailing([])
            await fix.env.syncPendingProgress()
            await fix.env.waitForPendingProgressSyncs()
            #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: fix.volume.id).isEmpty)
            #expect(fix.server.isFinished("en"))
            #expect(fix.server.current("en") == 199)
            #expect(fix.server.current("raw") == 5)
            #expect(fix.server.newestEdition() == "raw")
        }
    }

    @Test("Drawing a cross-edition offer updates a stale unshown snapshot so moving off it does not clobber the newer save")
    func testRecordOfferDrawnUpdatesStaleAdoptedSnapshotSoSettledLeaveCannotClobberNewerKnownSave() async throws {
        let fix = try await makeMultiEditionEnv()
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_000_000)

        // Adopt `en: 102` as an unshown snapshot (`saveSeq == 0`) while opening `raw`.
        fix.server.hold(slug: "vol-1", edition: "en", slot: 102, updated: baseTime, isCompleted: false, save: "en-102")
        fix.server.hold(slug: "vol-1", edition: "raw", slot: 3, updated: baseTime.addingTimeInterval(10), isCompleted: false, save: "raw-3")

        let rawSession = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let rawReader = ReaderProgressSession(environment: fix.env, session: rawSession)
        rawReader.open()
        let rawPrep = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: rawSession.editions,
            explicitEditionKey: "raw"
        )
        rawReader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 3, totalPages: 200))
        rawReader.opened(with: rawPrep)

        // Another device moves `en` to 104; user sees and dismisses `en: 104` while in `raw`.
        fix.server.hold(slug: "vol-1", edition: "en", slot: 104, updated: baseTime.addingTimeInterval(60), isCompleted: false, save: "en-104")
        rawReader.readerMoved(to: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 4, totalPages: 200))
        await fix.env.waitForPendingProgressSyncs()
        #expect(rawReader.offer?.editionKey == "en")
        #expect(rawReader.offer?.pageIndex == 104)
        rawReader.markOfferDrawn()
        rawReader.dismissOffer()
        await fix.env.waitForPendingProgressSyncs()
        rawReader.close()

        // Reopen `en` and move before `prepareTaiyakuReader` returns; `en-104` must remain known (no re-offer).
        let enSession = fix.env.makeReaderSession(volume: fix.volume, editionKey: "en")
        let enReader = ReaderProgressSession(environment: fix.env, session: enSession)
        enReader.open()
        enReader.readerMoved(to: ReadingProgress(volumeID: fix.volume.id, editionKey: "en", pageIndex: 6, totalPages: 200))
        let enPrep = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: enSession.editions,
            explicitEditionKey: "en"
        )
        enReader.opened(with: enPrep)
        #expect(enReader.offer == nil)
        #expect(enPrep.pendingOffersByEdition["en"] == nil)
        enReader.close()
    }

    @Test("Non-following open does not offer this device's own unconfirmed save back as a conflict")
    func testNonFollowingOpenDoesNotOfferOwnUnconfirmedServerSave() async throws {
        let fix = try await makeMultiEditionEnv()
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_000_000)

        // Record an own save that landed on the server (`raw: 2`) while local store holds an older adopted row.
        try fix.env.progressStore.recordOwnSaveSent(
            volumeID: fix.volume.id,
            sourceID: fix.source.id,
            editionKey: "raw",
            saveID: "own-raw-2",
            seq: 1
        )
        fix.server.hold(slug: "vol-1", edition: "raw", slot: 2, updated: baseTime, isCompleted: false, save: "own-raw-2")

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw", landAtEnd: true)
        let reader = ReaderProgressSession(environment: fix.env, session: session, hasBeenScrolled: { true })
        reader.open()
        let prep = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200))
        reader.opened(with: prep)

        #expect(reader.offer == nil)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(
            volumeID: fix.volume.id,
            editionKey: "raw",
            saveID: "own-raw-2"
        ))
        reader.close()
    }

    @Test("A book's report of where it opened leaves an unshown finish unknown, and a turn makes it known", arguments: [false, true])
    func testReportOfTheOpeningPlaceLeavesAnUnshownFinishUnknown(turns: Bool) async throws {
        let fix = try await makeMultiEditionEnv()
        defer { fix.cleanup() }
        let finish = ReadingProgress(
            volumeID: fix.volume.id,
            editionKey: "raw",
            pageIndex: 198,
            totalPages: 200,
            isCompleted: true,
            updatedAt: Date(timeIntervalSince1970: 1_797_000_000)
        )
        try fix.env.progressStore.saveProgress(
            finish,
            needsSync: false,
            metadata: PendingProgressSaveMetadata(saveID: "raw-198f")
        )
        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        reader.openedWithoutAnswer()

        var start = finish
        start.pageIndex = 0
        start.isCompleted = false
        reader.readerMoved(to: start, began: turns ? .infinity : nil)

        #expect(try fix.env.progressStore.isSaveConfirmedKnown(
            volumeID: fix.volume.id,
            editionKey: "raw",
            saveID: "raw-198f"
        ) == turns)
        #expect(try fix.env.progressStore.fetchProgress(volumeID: fix.volume.id, editionKey: "raw")?.isCompleted == !turns)
    }

    @Test("Opening offline at an unshown in-progress position marks it shown without hiding an unshown finish")
    func testOfflineOpenAtUnshownInProgressPositionMarksItShown() async throws {
        // In-progress stored position opened offline becomes confirmed known.
        do {
            let fix = try await makeMultiEditionEnv()
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
            try fix.env.progressStore.saveProgress(
                ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 104, totalPages: 200, updatedAt: baseTime),
                needsSync: false,
                metadata: PendingProgressSaveMetadata(saveID: "raw-104")
            )

            let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            reader.openedWithoutAnswer()
            reader.close()

            #expect(try fix.env.progressStore.isSaveConfirmedKnown(
                volumeID: fix.volume.id,
                editionKey: "raw",
                saveID: "raw-104"
            ))
        }

        // Unshown finished position opened offline at page 0 stays unknown so the finish notice can still appear online.
        do {
            let fix = try await makeMultiEditionEnv()
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
            try fix.env.progressStore.saveProgress(
                ReadingProgress(
                    volumeID: fix.volume.id,
                    editionKey: "raw",
                    pageIndex: 198,
                    totalPages: 200,
                    isCompleted: true,
                    updatedAt: baseTime
                ),
                needsSync: false,
                metadata: PendingProgressSaveMetadata(saveID: "raw-198f")
            )

            let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            reader.openedWithoutAnswer()
            reader.close()

            #expect(try !fix.env.progressStore.isSaveConfirmedKnown(
                volumeID: fix.volume.id,
                editionKey: "raw",
                saveID: "raw-198f"
            ))
        }

        // `opened(with:)` when `GET /progress` fails follows the same rule for in-progress vs finished rows.
        do {
            let fix = try await makeMultiEditionEnv()
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_000_000)
            try fix.env.progressStore.saveProgress(
                ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 104, totalPages: 200, updatedAt: baseTime),
                needsSync: false,
                metadata: PendingProgressSaveMetadata(saveID: "raw-104")
            )
            fix.server.setFailing(["GET /api/works/vol-1/progress"])

            let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            let prep = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: session.editions,
                explicitEditionKey: "raw"
            )
            #expect(!prep.didReadServerPositions)
            reader.opened(with: prep)
            reader.close()

            #expect(try fix.env.progressStore.isSaveConfirmedKnown(
                volumeID: fix.volume.id,
                editionKey: "raw",
                saveID: "raw-104"
            ))
        }
    }
}
