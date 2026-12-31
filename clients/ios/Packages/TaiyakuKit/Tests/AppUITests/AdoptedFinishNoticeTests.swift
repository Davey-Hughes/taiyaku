import Foundation
import GRDB
import Testing
@testable import AppUI
import CoreModels
@testable import ReaderEngine
import Storage
import TaiyakuAPI

@Suite("iOS newly adopted finish notice and priorWasFinished suppression", .serialized)
@MainActor
struct AdoptedFinishNoticeTests {
    private static let finishBannerCopy = "Finished on another device. Go to the last page"

    private struct Fixture {
        let env: AppEnvironment
        let database: DatabaseManager
        let userDefaults: UserDefaults
        let server: ProgressServerStub
        let source: Source
        let series: Series
        let volume: Volume
        let editions: [Edition]
        let cleanup: () -> Void

        func pendingOfferRowCount() throws -> Int {
            try database.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_position_offers") ?? 0
            }
        }
    }

    private func makeFixture(
        checkedSaves: Bool = true,
        serverReadState: ServerReadState? = .inProgress,
        mediaKind: MediaKind = .comic,
        editions customEditions: [Edition]? = nil
    ) async throws -> Fixture {
        let suiteName = "taiyaku.adopted-finish.\(UUID().uuidString)"
        let userDefaults = InMemoryUserDefaults(suiteName: suiteName)
        let database = try DatabaseManager.inMemory()
        let server = ProgressServerStub(checkedSaves: checkedSaves)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let env = AppEnvironment(
            database: database,
            userDefaults: userDefaults,
            urlSession: URLSession(configuration: config),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await env.storedPathRewrite?.value

        let source = Source(
            id: "home",
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://\(server.host)")!
        )
        try env.catalogStore.upsertSources([source])
        let volumeID = TaiyakuClient.volumeID(sourceID: source.id, slug: "vol-1")
        let editions = customEditions ?? [
            Edition(
                id: "home:vol-1:raw",
                key: "raw",
                label: "Raw",
                pageCount: 200,
                isDefault: true,
                mediaKind: .comic,
                volumeID: volumeID
            ),
            Edition(
                id: "home:vol-1:en",
                key: "en",
                label: "English",
                pageCount: 200,
                isDefault: false,
                mediaKind: .comic,
                volumeID: volumeID
            ),
            Edition(
                id: "home:vol-1:novel",
                key: "novel",
                label: "Novel",
                pageCount: 200,
                isDefault: false,
                mediaKind: .epub,
                volumeID: volumeID
            ),
        ]
        let series = Series(
            id: "home:series:vol-1",
            sourceID: source.id,
            title: "vol-1",
            volumeCount: 1,
            unreadCount: serverReadState == .finished ? 0 : 1
        )
        let volume = Volume(
            id: volumeID,
            sourceID: source.id,
            seriesID: series.id,
            title: "vol-1",
            mediaKind: mediaKind,
            editions: editions,
            serverReadState: serverReadState
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: editions,
            pruneMissing: false
        )
        env.reloadFromStore()
        return Fixture(
            env: env,
            database: database,
            userDefaults: userDefaults,
            server: server,
            source: source,
            series: series,
            volume: volume,
            editions: editions,
            cleanup: { userDefaults.removePersistentDomain(forName: suiteName) }
        )
    }

    @Test("Newly adopted finish shows notice and accept jumps to last page with zero PUTs")
    func testNewlyAdoptedFinishShowsNoticeAndAcceptJumpsToLastPageWithZeroPuts() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: "fin1"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )

        #expect(prepared.priorWasFinished == false)
        #expect(prepared.adoptedFinishPosition?.isCompleted == true)
        #expect(prepared.adoptedFinishPosition?.editionKey == "raw")
        #expect(prepared.adoptedFinishOffer?.offeredSaveID == "fin1")
        #expect(try fix.pendingOfferRowCount() == 0)

        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
        reader.opened(with: prepared)

        let offered = try #require(reader.offer)
        #expect(offered.editionKey == "raw")
        #expect(offered.isCompleted == true)
        #expect(ServerPositionOffer.title(for: offered) == Self.finishBannerCopy)
        #expect(try fix.pendingOfferRowCount() == 0)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == false)

        reader.markOfferDrawn()
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == true)

        let accepted = try #require(reader.acceptOffer())
        #expect(accepted.editionKey == "raw")
        #expect(accepted.isCompleted == true)
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.isEmpty)
        #expect(fix.server.isFinished("raw"))
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == true)
        #expect(try fix.pendingOfferRowCount() == 0)
        reader.close()
    }

    @Test("Newly adopted finish dismiss on unmoved open sends zero PUTs and next turn starts reread")
    func testNewlyAdoptedFinishDismissOnUnmovedOpenSendsZeroPutsAndNextTurnStartsReread() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: "fin1"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session, hasBeenScrolled: { false })
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
        reader.opened(with: prepared)

        #expect(reader.offer?.isCompleted == true)
        #expect(try fix.pendingOfferRowCount() == 0)

        reader.dismissOffer()
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.isEmpty)
        #expect(fix.server.isFinished("raw"))
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == true)

        reader.readerMoved(
            to: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 1, totalPages: 200),
            began: ProcessInfo.processInfo.systemUptime
        )
        await fix.env.waitForPendingProgressSyncs()

        #expect(fix.server.puts.count == 1)
        #expect(fix.server.puts[0].status == 204)
        #expect(fix.server.puts[0].body.slot == 1)
        #expect(fix.server.puts[0].body.knew?["raw"] == ["fin1"])
        #expect(fix.server.isFinished("raw") == false)
        reader.close()
    }

    @Test("Newly adopted finish turn after offer starts reread while earlier scroll is ignored")
    func testNewlyAdoptedFinishTurnAfterOfferStartsRereadWhileEarlierScrollIgnored() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: "fin1"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))

        let scrollStartedBeforeOffer = ProcessInfo.processInfo.systemUptime
        reader.opened(with: prepared)
        #expect(reader.offer?.isCompleted == true)

        reader.readerMoved(
            to: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 1, totalPages: 200),
            began: scrollStartedBeforeOffer
        )
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(reader.offer?.isCompleted == true)
        #expect(fix.server.puts.isEmpty)
        #expect(fix.server.isFinished("raw"))

        let turnStartedAfterOffer = ProcessInfo.processInfo.systemUptime + 1.0
        reader.readerMoved(
            to: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 2, totalPages: 200),
            began: turnStartedAfterOffer
        )
        await fix.env.waitForPendingProgressSyncs()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.count == 1)
        #expect(fix.server.puts[0].status == 204)
        #expect(fix.server.puts[0].body.slot == 2)
        #expect(fix.server.puts[0].body.knew?["raw"] == ["fin1"])
        #expect(fix.server.isFinished("raw") == false)
        reader.close()
    }

    @Test("Newly adopted finish close without answering sends zero PUTs and next open is silent")
    func testNewlyAdoptedFinishCloseWithoutAnsweringSendsZeroPutsAndNextOpenIsSilent() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: "fin1"
        )

        let session1 = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader1 = ReaderProgressSession(environment: fix.env, session: session1)
        reader1.open()
        let prepared1 = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session1.editions,
            explicitEditionKey: "raw"
        )
        reader1.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
        reader1.opened(with: prepared1)
        #expect(reader1.offer?.isCompleted == true)

        reader1.markOfferDrawn()
        reader1.close()
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(fix.server.puts.isEmpty)
        #expect(fix.server.isFinished("raw"))
        #expect(try fix.pendingOfferRowCount() == 0)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == true)

        let session2 = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader2 = ReaderProgressSession(environment: fix.env, session: session2)
        reader2.open()
        let prepared2 = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session2.editions,
            explicitEditionKey: "raw"
        )
        #expect(prepared2.priorWasFinished == true)
        #expect(prepared2.adoptedFinishPosition == nil)
        #expect(prepared2.adoptedFinishOffer == nil)

        reader2.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
        reader2.opened(with: prepared2)
        #expect(reader2.offer == nil)
        reader2.close()
    }

    @Test("Newly adopted finish on old server without save IDs shows notice and unmoved dismiss sends zero PUTs")
    func testNewlyAdoptedFinishOnOldServerWithoutSaveIDs() async throws {
        let fix = try await makeFixture(checkedSaves: false, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: nil
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session, hasBeenScrolled: { false })
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )

        #expect(prepared.usesCheckedSaves == false)
        #expect(prepared.priorWasFinished == false)
        #expect(prepared.adoptedFinishPosition?.isCompleted == true)
        #expect(prepared.adoptedFinishOffer == nil)
        #expect(try fix.pendingOfferRowCount() == 0)

        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
        reader.opened(with: prepared)

        let offered = try #require(reader.offer)
        #expect(offered.isCompleted == true)
        #expect(ServerPositionOffer.title(for: offered) == Self.finishBannerCopy)

        reader.dismissOffer()
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.isEmpty)
        #expect(fix.server.isFinished("raw"))

        reader.readerMoved(
            to: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 1, totalPages: 200),
            began: ProcessInfo.processInfo.systemUptime
        )
        await fix.env.waitForPendingProgressSyncs()
        #expect(fix.server.puts.count == 1)
        #expect(fix.server.puts[0].body.edition == "raw")
        #expect(fix.server.puts[0].body.slot == 1)
        reader.close()
    }

    @Test("Already finished volume suppresses banner across all reread paths")
    func testAlreadyFinishedVolumeSuppressesBannerAcrossAllRereadPaths() async throws {
        // Subcase A: local finish followed by normal open (follows: true).
        do {
            let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
            defer { fix.cleanup() }
            let localFinish = ReadingProgress(
                volumeID: fix.volume.id,
                editionKey: "raw",
                pageIndex: 199,
                totalPages: 200,
                isCompleted: true
            )
            fix.env.saveProgress(
                localFinish,
                sourceID: fix.source.id,
                seriesID: fix.series.id,
                refreshUI: false,
                debounceSync: false
            )
            await fix.env.waitForPendingProgressSyncs()
            #expect(try fix.env.catalogStore.fetchVolume(id: fix.volume.id, includeEPUB: true)?.serverReadState == .finished)

            let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            let prepared = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: session.editions,
                explicitEditionKey: "raw"
            )
            #expect(prepared.priorWasFinished == true)
            #expect(prepared.adoptedFinishPosition == nil)
            reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
            reader.opened(with: prepared)
            #expect(reader.offer == nil)
            reader.close()
        }

        // Subcase B: local markVolume(_:completed: true) followed by late-open (followsServer: false).
        do {
            let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress, mediaKind: .epub)
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
            fix.env.markVolume(fix.volume, completed: true)
            await fix.env.waitForPendingProgressSyncs()
            #expect(try fix.env.catalogStore.fetchVolume(id: fix.volume.id, includeEPUB: true)?.serverReadState == .finished)

            // Simulate the server holding a finish under a different save id after the local mark.
            try fix.env.progressStore.deleteAllProgress(volumeID: fix.volume.id)
            fix.server.hold(
                slug: "vol-1",
                edition: "novel",
                slot: 199,
                updated: baseTime.addingTimeInterval(30),
                isCompleted: true,
                save: "fin-late"
            )

            let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "novel", preferredMediaKind: .epub)
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            let prepared = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: session.editions,
                explicitEditionKey: "novel",
                preferredMediaKind: .epub
            )
            #expect(prepared.priorWasFinished == true)
            #expect(prepared.adoptedFinishPosition == nil)
            reader.show(ReadingProgress(
                volumeID: fix.volume.id,
                editionKey: "novel",
                pageIndex: 0,
                totalPages: 200,
                bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0)
            ))
            reader.opened(with: prepared, followsServer: false)

            #expect(reader.offer == nil)
            #expect(try fix.pendingOfferRowCount() == 0)
            #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "novel", saveID: "fin-late") == true)
            reader.close()
        }

        // Subcase C: catalog refresh (reconcileServerReadStates(.finished)) with early-scroll comic.
        do {
            let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
            try fix.env.catalogStore.setServerReadState(.finished, forVolumeID: fix.volume.id)
            _ = try fix.env.progressStore.reconcileServerReadStates([(fix.volume.id, .finished)])
            fix.server.hold(
                slug: "vol-1",
                edition: "raw",
                slot: 199,
                updated: baseTime,
                isCompleted: true,
                save: "fin-refreshed"
            )

            let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
            let reader = ReaderProgressSession(environment: fix.env, session: session, hasBeenScrolled: { true })
            reader.open()
            let prepared = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: session.editions,
                explicitEditionKey: "raw"
            )
            #expect(prepared.priorWasFinished == true)
            #expect(prepared.adoptedFinishPosition == nil)
            reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
            reader.opened(with: prepared)

            #expect(reader.offer == nil)
            #expect(try fix.pendingOfferRowCount() == 0)
            #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin-refreshed") == true)
            reader.close()
        }

        // Subcase D: cross-edition reread (explicitEditionKey: "en" when "raw" holds the finish).
        do {
            let fix = try await makeFixture(checkedSaves: true, serverReadState: .finished)
            defer { fix.cleanup() }
            let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
            fix.server.hold(
                slug: "vol-1",
                edition: "raw",
                slot: 199,
                updated: baseTime,
                isCompleted: true,
                save: "fin-raw"
            )

            let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "en")
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            let prepared = try await fix.env.prepareTaiyakuReader(
                for: fix.volume,
                currentEditions: session.editions,
                explicitEditionKey: "en"
            )
            #expect(prepared.priorWasFinished == true)
            reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "en", pageIndex: 0, totalPages: 200))
            reader.opened(with: prepared)

            #expect(reader.offer == nil)
            #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin-raw") == true)

            reader.readerMoved(
                to: ReadingProgress(volumeID: fix.volume.id, editionKey: "en", pageIndex: 1, totalPages: 200),
                began: ProcessInfo.processInfo.systemUptime
            )
            await fix.env.waitForPendingProgressSyncs()

            #expect(reader.offer == nil)
            #expect(fix.server.puts.count == 1)
            #expect(fix.server.puts[0].status == 204)
            #expect(fix.server.puts[0].body.edition == "en")
            #expect(fix.server.puts[0].body.knew?["raw"] == ["fin-raw"])
            reader.close()
        }
    }

    /// An answer from before the finish can be stored over the read state that the finish left.
    @Test("A volume finished here shows no banner, whatever read state is stored")
    func aVolumeFinishedHereShowsNoBannerUnderAnOlderReadState() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        try fix.env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: fix.volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true,
                updatedAt: baseTime
            ),
            needsSync: false
        )
        fix.server.hold(
            slug: "vol-1", edition: "en", slot: 199, updated: baseTime.addingTimeInterval(60), isCompleted: true,
            save: "fin-en"
        )
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume, currentEditions: fix.editions, explicitEditionKey: "raw"
        )
        #expect(prepared.adoptedProgress["en"]?.isCompleted == true)
        #expect(prepared.priorWasFinished)
        #expect(prepared.adoptedFinishPosition == nil)
        #expect(prepared.adoptedFinishOffer == nil)
    }

    /// A sync takes over a newer place for a turn from before checked saves, and nobody has seen it yet.
    @Test("A finish on another device that a sync took over still shows the banner")
    func aFinishTakenOverByASyncStillShowsTheBanner() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        try fix.env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: fix.volume.id, editionKey: "raw", pageIndex: 20, totalPages: 200, updatedAt: baseTime
            ),
            needsSync: true
        )
        fix.server.hold(
            slug: "vol-1", edition: "raw", slot: 199, updated: baseTime.addingTimeInterval(60), isCompleted: true,
            save: "fin-other"
        )
        await fix.env.syncPendingProgress()
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
        let stored = try #require(try fix.env.catalogStore.fetchVolume(id: fix.volume.id, includeEPUB: true))
        #expect(stored.progress?.isCompleted == true)

        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume, currentEditions: fix.editions, explicitEditionKey: "raw"
        )
        #expect(!prepared.priorWasFinished)
        #expect(prepared.adoptedFinishPosition?.isCompleted == true)
        #expect(prepared.adoptedFinishOffer?.offeredSaveID == "fin-other")
    }

    @Test("Landing at end on finished edition shows no banner")
    func testLandAtEndOnFinishedEditionShowsNoBanner() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: "fin1"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw", landAtEnd: true)
        #expect(session.landAtEnd == true)
        let reader = ReaderProgressSession(
            environment: fix.env,
            session: session,
            isShowing: { progress in
                progress.editionKey == "raw" && progress.pageIndex == 199
            }
        )
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200))
        reader.opened(with: prepared)

        #expect(reader.offer == nil)
        #expect(try fix.pendingOfferRowCount() == 0)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == true)
        reader.close()
    }

    @Test("Waiting turn conflict takes precedence over priorWasFinished suppression")
    func testWaitingTurnConflictTakesPrecedenceOverPriorWasFinished() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .finished)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)

        try fix.env.progressStore.recordServerPositionKnown(
            volumeID: fix.volume.id,
            sourceID: fix.source.id,
            editionKey: "raw",
            saveID: "r1",
            seqFloor: 0
        )
        let seq = try fix.env.progressStore.nextSaveSequence(volumeID: fix.volume.id)
        try fix.env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: fix.volume.id,
                editionKey: "raw",
                pageIndex: 15,
                totalPages: 200,
                updatedAt: baseTime.addingTimeInterval(30)
            ),
            needsSync: true,
            metadata: PendingProgressSaveMetadata(
                saveID: "p-raw",
                turnKnew: ["raw": ["r1"]],
                mayHaveArrived: false,
                saveSeq: seq
            )
        )
        try fix.env.progressStore.recordOwnSaveSent(
            volumeID: fix.volume.id,
            sourceID: fix.source.id,
            editionKey: "raw",
            saveID: "p-raw",
            seq: seq
        )
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 199,
            updated: baseTime.addingTimeInterval(60),
            isCompleted: true,
            save: "fin-conflict"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )

        #expect(prepared.priorWasFinished == true)
        #expect(prepared.pendingOffersByEdition["raw"]?.offeredSaveID == "fin-conflict")
        #expect(prepared.adoptedFinishPosition == nil)

        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 15, totalPages: 200))
        reader.opened(with: prepared)

        let offered = try #require(reader.offer)
        #expect(offered.isCompleted == true)
        #expect(ServerPositionOffer.title(for: offered) == Self.finishBannerCopy)
        #expect(try fix.pendingOfferRowCount() == 1)
        reader.close()
    }

    @Test("Late server finish on local book at page 100 keeps standard dismiss")
    func testLateServerFinishOnLocalBookAtPage100KeepsStandardDismiss() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress, mediaKind: .epub)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "novel",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: "fin-late"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "novel", preferredMediaKind: .epub)
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "novel",
            preferredMediaKind: .epub
        )
        #expect(prepared.priorWasFinished == false)
        #expect(prepared.adoptedFinishPosition?.isCompleted == true)
        #expect(prepared.adoptedFinishOffer?.offeredSaveID == "fin-late")
        #expect(try fix.pendingOfferRowCount() == 0)

        reader.show(ReadingProgress(
            volumeID: fix.volume.id,
            editionKey: "novel",
            pageIndex: 100,
            totalPages: 200,
            bookLocator: BookLocator(chapterIndex: 5, chapterProgress: 0.2, bookProgress: 100.0 / 199.0)
        ))
        reader.opened(with: prepared, followsServer: false)

        let offered = try #require(reader.offer)
        #expect(offered.editionKey == "novel")
        #expect(offered.isCompleted == true)
        #expect(ServerPositionOffer.title(for: offered) == Self.finishBannerCopy)
        #expect(try fix.pendingOfferRowCount() == 0)

        reader.dismissOffer()
        await fix.env.waitForPendingProgressSyncs()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.count == 1)
        #expect(fix.server.puts[0].status == 204)
        #expect(fix.server.puts[0].body.edition == "novel")
        #expect(fix.server.puts[0].body.slot == 100)
        #expect(fix.server.puts[0].body.knew?["novel"] == ["fin-late"])
        reader.close()
    }

    @Test("Conflict offer replacing adopted-finish notice after foreground return uses standard dismiss")
    func testConflictOfferReplacingAdoptedFinishNoticeUsesStandardDismiss() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: "fin1"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session, hasBeenScrolled: { false })
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
        reader.opened(with: prepared)

        #expect(reader.offer?.isCompleted == true)
        #expect(try fix.pendingOfferRowCount() == 0)

        reader.sceneLeftForeground()
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 80,
            updated: baseTime.addingTimeInterval(60),
            isCompleted: false,
            save: "r2"
        )
        reader.sceneReturnedToForeground()
        while let check = reader.serverCheck {
            await check.value
        }

        let replacedOffer = try #require(reader.offer)
        #expect(replacedOffer.pageIndex == 80)
        #expect(replacedOffer.isCompleted == false)
        #expect(try fix.pendingOfferRowCount() == 1)

        reader.dismissOffer()
        await fix.env.waitForPendingProgressSyncs()

        #expect(reader.offer == nil)
        #expect(try fix.pendingOfferRowCount() == 0)
        #expect(fix.server.puts.count == 1)
        #expect(fix.server.puts[0].status == 204)
        #expect(fix.server.puts[0].body.slot == 0)
        #expect(fix.server.puts[0].body.knew?["raw"] == ["r2"])
        reader.close()
    }

    @Test("Cross-edition newly adopted finish marks opened edition position known without marking finish known until drawn")
    func testCrossEditionNewlyAdoptedFinishRecordsOpenedEditionPositionKnown() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 5,
            updated: baseTime,
            isCompleted: false,
            save: "r5"
        )
        fix.server.hold(
            slug: "vol-1",
            edition: "novel",
            slot: 199,
            updated: baseTime.addingTimeInterval(60),
            isCompleted: true,
            save: "fin-novel"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session, hasBeenScrolled: { false })
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )

        #expect(prepared.priorWasFinished == false)
        #expect(prepared.resolvedEditionKey == "raw")
        #expect(prepared.resolvedPageIndex == 5)
        #expect(prepared.adoptedProgress["raw"]?.pageIndex == 5)
        #expect(prepared.adoptedFinishPosition?.editionKey == "novel")
        #expect(prepared.adoptedFinishPosition?.isCompleted == true)
        #expect(prepared.adoptedFinishOffer?.offeredSaveID == "fin-novel")

        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 5, totalPages: 200))
        reader.opened(with: prepared)

        let offered = try #require(reader.offer)
        #expect(offered.editionKey == "novel")
        #expect(offered.isCompleted == true)
        #expect(ServerPositionOffer.title(for: offered) == Self.finishBannerCopy)
        #expect(try fix.pendingOfferRowCount() == 0)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "r5") == true)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "novel", saveID: "fin-novel") == false)

        reader.markOfferDrawn()
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "novel", saveID: "fin-novel") == true)

        reader.dismissOffer()
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.isEmpty)
        #expect(fix.server.isFinished("novel"))

        reader.readerMoved(
            to: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 6, totalPages: 200),
            began: ProcessInfo.processInfo.systemUptime
        )
        await fix.env.waitForPendingProgressSyncs()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.count == 1)
        #expect(fix.server.puts[0].status == 204)
        #expect(fix.server.puts[0].body.edition == "raw")
        #expect(fix.server.puts[0].body.slot == 6)
        #expect(fix.server.puts[0].body.knew?["novel"] == ["fin-novel"])
        #expect(fix.server.puts[0].body.knew?["raw"] == ["r5"])
        reader.close()
    }

    @Test("Try Again re-prepare preserves undrawn adopted-finish notice and unmoved dismiss sends zero PUTs")
    func testTryAgainRePreparePreservesUndrawnAdoptedFinishNoticeWhenFollowing() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: "fin1"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session, hasBeenScrolled: { false })
        reader.open()
        let prep1 = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        #expect(prep1.priorWasFinished == false)
        #expect(prep1.adoptedFinishOffer?.offeredSaveID == "fin1")
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
        reader.opened(with: prep1, followsServer: true)
        #expect(reader.offer?.isCompleted == true)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == false)

        // Simulate "Try Again" re-opening before the first notice could draw.
        reader.open()
        let prep2 = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        #expect(prep2.priorWasFinished == true)
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
        reader.opened(with: prep2, followsServer: true)

        let offered = try #require(reader.offer)
        #expect(offered.editionKey == "raw")
        #expect(offered.isCompleted == true)
        #expect(ServerPositionOffer.title(for: offered) == Self.finishBannerCopy)
        #expect(try fix.pendingOfferRowCount() == 0)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == false)

        reader.dismissOffer()
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.isEmpty)
        #expect(fix.server.isFinished("raw"))
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == true)
        reader.close()
    }

    @Test("Try Again re-prepare preserves undrawn adopted-finish notice and keeps standard dismiss when not following")
    func testTryAgainRePreparePreservesUndrawnAdoptedFinishNoticeWithStandardDismissWhenNotFollowing() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: "fin1"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session, hasBeenScrolled: { false })
        reader.open()
        let prep1 = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        #expect(prep1.priorWasFinished == false)
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
        reader.opened(with: prep1, followsServer: true)
        #expect(reader.offer?.isCompleted == true)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == false)

        // Simulate "Try Again" finishing without following the server after prep1 wrote .finished.
        reader.open()
        let prep2 = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        #expect(prep2.priorWasFinished == true)
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 0, totalPages: 200))
        reader.opened(with: prep2, followsServer: false)

        let offered = try #require(reader.offer)
        #expect(offered.editionKey == "raw")
        #expect(offered.isCompleted == true)
        #expect(ServerPositionOffer.title(for: offered) == Self.finishBannerCopy)
        #expect(try fix.pendingOfferRowCount() == 0)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "fin1") == false)

        reader.dismissOffer()
        await fix.env.waitForPendingProgressSyncs()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.count == 1)
        #expect(fix.server.puts[0].status == 204)
        #expect(fix.server.puts[0].body.edition == "raw")
        #expect(fix.server.puts[0].body.slot == 0)
        #expect(fix.server.puts[0].body.knew?["raw"] == ["fin1"])
        #expect(fix.server.isFinished("raw") == false)
        reader.close()
    }

    @Test("Try Again re-prepare preserves undrawn cross-edition adopted-finish notice and records opened edition known")
    func testTryAgainRePreparePreservesUndrawnCrossEditionAdoptedFinishNotice() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 5,
            updated: baseTime,
            isCompleted: false,
            save: "r5"
        )
        fix.server.hold(
            slug: "vol-1",
            edition: "novel",
            slot: 199,
            updated: baseTime.addingTimeInterval(60),
            isCompleted: true,
            save: "fin-novel"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: fix.env, session: session, hasBeenScrolled: { false })
        reader.open()
        let prep1 = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        #expect(prep1.priorWasFinished == false)
        #expect(prep1.adoptedFinishPosition?.editionKey == "novel")
        #expect(prep1.adoptedFinishOffer?.offeredSaveID == "fin-novel")
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 5, totalPages: 200))
        reader.opened(with: prep1, followsServer: true)
        #expect(reader.offer?.editionKey == "novel")
        #expect(reader.offer?.isCompleted == true)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "novel", saveID: "fin-novel") == false)

        // Advance raw before re-prepare so prep2 must record the newly opened raw save itself.
        fix.server.hold(
            slug: "vol-1",
            edition: "raw",
            slot: 6,
            updated: baseTime.addingTimeInterval(30),
            isCompleted: false,
            save: "r6"
        )
        reader.open()
        let prep2 = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "raw"
        )
        #expect(prep2.priorWasFinished == true)
        reader.show(ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 6, totalPages: 200))
        reader.opened(with: prep2, followsServer: true)

        let offered = try #require(reader.offer)
        #expect(offered.editionKey == "novel")
        #expect(offered.isCompleted == true)
        #expect(ServerPositionOffer.title(for: offered) == Self.finishBannerCopy)
        #expect(try fix.pendingOfferRowCount() == 0)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "raw", saveID: "r6") == true)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "novel", saveID: "fin-novel") == false)

        reader.dismissOffer()
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.isEmpty)
        #expect(fix.server.isFinished("novel"))
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "novel", saveID: "fin-novel") == true)

        reader.readerMoved(
            to: ReadingProgress(volumeID: fix.volume.id, editionKey: "raw", pageIndex: 7, totalPages: 200),
            began: ProcessInfo.processInfo.systemUptime
        )
        await fix.env.waitForPendingProgressSyncs()

        #expect(reader.offer == nil)
        #expect(fix.server.puts.count == 1)
        #expect(fix.server.puts[0].status == 204)
        #expect(fix.server.puts[0].body.edition == "raw")
        #expect(fix.server.puts[0].body.slot == 7)
        #expect(fix.server.puts[0].body.knew?["raw"] == ["r6"])
        #expect(fix.server.puts[0].body.knew?["novel"] == ["fin-novel"])
        reader.close()
    }

    @Test("Closing drawn late-open adopted finish clears unshownPositions with zero PUTs")
    func testClosingDrawnLateOpenAdoptedFinishClearsUnshownPositions() async throws {
        let fix = try await makeFixture(checkedSaves: true, serverReadState: .inProgress, mediaKind: .epub)
        defer { fix.cleanup() }
        let baseTime = Date(timeIntervalSince1970: 1_797_100_000)
        fix.server.hold(
            slug: "vol-1",
            edition: "novel",
            slot: 199,
            updated: baseTime,
            isCompleted: true,
            save: "fin-late"
        )

        let session = fix.env.makeReaderSession(volume: fix.volume, editionKey: "novel", preferredMediaKind: .epub)
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: fix.volume,
            currentEditions: session.editions,
            explicitEditionKey: "novel",
            preferredMediaKind: .epub
        )
        let unshownKey = "\(fix.volume.id)\0novel"
        #expect((fix.userDefaults.stringArray(forKey: AppEnvironment.unshownPositionsDefaultsKey) ?? []).contains(unshownKey))
        #expect(prepared.adoptedFinishOffer?.offeredSaveID == "fin-late")
        #expect(try fix.pendingOfferRowCount() == 0)

        reader.show(ReadingProgress(
            volumeID: fix.volume.id,
            editionKey: "novel",
            pageIndex: 100,
            totalPages: 200,
            bookLocator: BookLocator(chapterIndex: 5, chapterProgress: 0.2, bookProgress: 100.0 / 199.0)
        ))
        reader.opened(with: prepared, followsServer: false)

        let offered = try #require(reader.offer)
        #expect(offered.editionKey == "novel")
        #expect(offered.isCompleted == true)
        #expect(try fix.pendingOfferRowCount() == 0)

        reader.markOfferDrawn()
        reader.close()
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(fix.server.puts.isEmpty)
        #expect(fix.server.isFinished("novel"))
        #expect(try fix.pendingOfferRowCount() == 0)
        #expect(try fix.env.progressStore.isSaveConfirmedKnown(volumeID: fix.volume.id, editionKey: "novel", saveID: "fin-late") == true)
        #expect(!(fix.userDefaults.stringArray(forKey: AppEnvironment.unshownPositionsDefaultsKey) ?? []).contains(unshownKey))
    }
}
