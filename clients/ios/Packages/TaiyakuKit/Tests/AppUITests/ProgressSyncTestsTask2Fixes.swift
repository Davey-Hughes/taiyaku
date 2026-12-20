import Foundation
import Testing
@testable import AppUI
import CoreModels
@testable import ReaderEngine
import Storage
import TaiyakuAPI

@Suite("Checked position save offer lifecycle and multi-edition regression tests", .serialized)
@MainActor
struct ProgressSyncTestsTask2Fixes {
    private let localTime = Date(timeIntervalSince1970: 1_797_000_000.6)

    @MainActor
    private final class Fixture {
        let server: ProgressServerStub
        let database: DatabaseManager
        let defaults: EphemeralUserDefaults
        var env: AppEnvironment
        let source: Source

        init(clockOffset: TimeInterval = 0, checkedSaves: Bool = true) async throws {
            self.server = ProgressServerStub(checkedSaves: checkedSaves)
            if clockOffset != 0 {
                self.server.setClock { Date().addingTimeInterval(clockOffset) }
            }
            self.database = try DatabaseManager.inMemory()
            self.defaults = EphemeralUserDefaults(prefix: "taiyaku.t2fix")
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [AppUITestURLProtocol.self]
            self.env = AppEnvironment(
                database: database,
                userDefaults: defaults.defaults,
                urlSession: URLSession(configuration: config),
                progressSyncDebounceInterval: .milliseconds(1)
            )
            await env.storedPathRewrite?.value
            self.source = Source(
                id: "home",
                kind: .taiyaku,
                name: "Home",
                baseURL: URL(string: "https://\(server.host)")!
            )
            try env.catalogStore.upsertSources([source])
            env.reloadFromStore()
        }

        func relaunch() async throws {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [AppUITestURLProtocol.self]
            let next = AppEnvironment(
                database: database,
                userDefaults: defaults.defaults,
                urlSession: URLSession(configuration: config),
                progressSyncDebounceInterval: .milliseconds(1)
            )
            await next.storedPathRewrite?.value
            next.reloadFromStore()
            self.env = next
        }

        func addVolume(
            _ slug: String,
            comicEditions: [String] = ["raw", "en"],
            bookEditions: [String] = [],
            pageCount: Int = 200
        ) throws -> Volume {
            let id = TaiyakuClient.volumeID(sourceID: source.id, slug: slug)
            var editions: [Edition] = []
            var sidecarEditions: [String: String] = [:]
            for (idx, key) in comicEditions.enumerated() {
                let ed = Edition(
                    id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: key),
                    key: key,
                    label: key,
                    pageCount: pageCount,
                    isDefault: idx == 0,
                    mediaKind: .comic,
                    volumeID: id
                )
                editions.append(ed)
                let count = pageCount > 0 ? pageCount : 200
                sidecarEditions[key] = """
                "\(key)": { "label": "\(key)", "members": [{ "path": "\(key).cbz", "sha256": "\(key)", "pages": \(count) }], "spreads": [] }
                """
            }
            for (idx, key) in bookEditions.enumerated() {
                let ed = Edition(
                    id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: key),
                    key: key,
                    label: key,
                    pageCount: pageCount,
                    isDefault: comicEditions.isEmpty && idx == 0,
                    mediaKind: .epub,
                    volumeID: id
                )
                editions.append(ed)
                let count = pageCount > 0 ? pageCount : 200
                sidecarEditions[key] = """
                "\(key)": { "label": "\(key)", "members": [{ "path": "\(key).epub", "sha256": "book-\(key)", "pages": \(count) }], "spreads": [], "book": true }
                """
            }
            let hub = comicEditions.first ?? bookEditions.first ?? "raw"
            let sidecar = """
            {
              "taiyaku": 1,
              "work": { "title": "Work", "reading": "rtl" },
              "editions": { \(sidecarEditions.values.joined(separator: ",")) },
              "hub": "\(hub)",
              "alignments": []
            }
            """
            server.setCustomSidecar(sidecar, forSlug: slug)
            let primaryKind: MediaKind = comicEditions.isEmpty && !bookEditions.isEmpty ? .epub : .comic
            let series = Series(id: "home:series:\(slug)", sourceID: source.id, title: slug, volumeCount: 1, unreadCount: 1)
            let volume = Volume(
                id: id,
                sourceID: source.id,
                seriesID: series.id,
                title: slug,
                mediaKind: primaryKind,
                editions: editions
            )
            try env.catalogStore.upsertCatalog(
                sourceID: source.id,
                series: [series],
                volumes: [volume],
                editions: editions,
                pruneMissing: false
            )
            env.reloadFromStore()
            return volume
        }

        func turn(
            _ volume: Volume,
            edition: String = "raw",
            to page: Int,
            totalPages: Int = 200,
            isCompleted: Bool = false,
            isBook: Bool = false
        ) -> ReadingProgress {
            let fraction = totalPages > 1 ? Double(page) / Double(totalPages - 1) : 1.0
            return ReadingProgress(
                volumeID: volume.id,
                editionKey: edition,
                pageIndex: page,
                totalPages: totalPages,
                isCompleted: isCompleted,
                updatedAt: Date(),
                bookLocator: isBook ? BookLocator(chapterIndex: 3, chapterProgress: 0.5, bookProgress: fraction) : nil
            )
        }

        func openReader(
            _ volume: Volume,
            edition: String? = "raw",
            at page: Int? = nil,
            landAtEnd: Bool = false,
            isBook: Bool = false,
            isShowing: @escaping @MainActor (ReadingProgress) -> Bool = { _ in false }
        ) async throws -> ReaderProgressSession {
            let session = env.makeReaderSession(
                volume: volume,
                editionKey: edition,
                page: page,
                preferredMediaKind: isBook ? .epub : .comic,
                landAtEnd: landAtEnd
            )
            let reader = ReaderProgressSession(environment: env, session: session, isShowing: isShowing)
            reader.open()
            let prepared = try await env.prepareTaiyakuReader(
                for: volume,
                currentEditions: session.editions,
                explicitEditionKey: session.explicitEditionKey,
                explicitPage: session.explicitPage,
                preferredMediaKind: session.preferredMediaKind
            )
            let shownPage = page ?? (landAtEnd ? 199 : prepared.resolvedPageIndex)
            let shownEdition = prepared.resolvedEditionKey ?? edition ?? "raw"
            reader.show(turn(volume, edition: shownEdition, to: shownPage, isBook: isBook))
            reader.opened(with: prepared)
            await env.waitForPendingProgressSyncs()
            return reader
        }

        func cleanup() {
            defaults.cleanup()
        }
    }

    // MARK: - Multi-edition opening and offer-drawn knowledge

    @Test("recordOfferDrawn marks only the offered position known without confirming older unseen editions, while dropping missing refused editions")
    func testRecordOfferDrawnDoesNotMarkUnseenOlderEditionsKnown() async throws {
        // Case A (seed=532): server holds [raw 104, en 102]. Opening raw at own page 5 draws raw 104 offer;
        // en 102 must remain unknown so switching to en offers en 102 instead of silently overwriting it.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-offer-drawn-isolation")

            fix.server.hold(slug: "vol-offer-drawn-isolation", edition: "en", slot: 102, updated: localTime.addingTimeInterval(-30), save: "en-102")
            fix.server.hold(slug: "vol-offer-drawn-isolation", edition: "raw", slot: 104, updated: localTime, save: "raw-104")

            let reader = try await fix.openReader(volume, edition: "raw", at: 5)
            #expect(reader.offer?.editionKey == "raw")
            #expect(reader.offer?.pageIndex == 104)
            reader.markOfferDrawn()

            let knewAfterDraw = try fix.env.progressStore.buildTurnKnew(volumeID: volume.id)
            #expect(knewAfterDraw["raw"] == ["raw-104"])
            #expect(knewAfterDraw["en"] == nil)

            // Switch edition to en: checkServer must offer en 102 rather than treating it as already known.
            reader.readerMoved(to: fix.turn(volume, edition: "en", to: 4))
            while let check = reader.serverCheck { await check.value }
            #expect(reader.offer?.editionKey == "en")
            #expect(reader.offer?.pageIndex == 102)
            #expect(fix.server.storedPosition(slug: "vol-offer-drawn-isolation", edition: "en")?.slot == 102)
            reader.close()
        }

        // Case B: missing refused edition in cross-edition finish offer is dropped up to seqFloor when drawn,
        // while preserving matching already-confirmed own save id on the offered edition.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-offer-drop-refused")

            // Confirm own save on en ("en-own-fin") at seq 1 and raw ("raw-old") at seq 2.
            let seq1 = try fix.env.progressStore.nextSaveSequence(volumeID: volume.id)
            try fix.env.progressStore.recordOwnSaveConfirmed(
                volumeID: volume.id,
                sourceID: fix.source.id,
                editionKey: "en",
                saveID: "en-own-fin",
                seq: seq1
            )
            let seq2 = try fix.env.progressStore.nextSaveSequence(volumeID: volume.id)
            try fix.env.progressStore.recordServerPositionKnown(
                volumeID: volume.id,
                sourceID: fix.source.id,
                editionKey: "raw",
                saveID: "raw-old",
                seqFloor: seq2
            )

            // Cross-edition finish offer on raw where answer only lists en (raw was cleared on server).
            let offer = PendingPositionOffer(
                volumeID: volume.id,
                sourceID: fix.source.id,
                refusedEditionKey: "raw",
                offeredPosition: fix.turn(volume, edition: "en", to: 199, isCompleted: true),
                offeredSaveID: "en-own-fin",
                answerPositions: [PositionSaveAnswerEntry(edition: "en", saveID: "en-own-fin")],
                seqFloor: seq2
            )
            fix.env.recordOfferDrawn(offer)

            let knew = try fix.env.progressStore.buildTurnKnew(volumeID: volume.id)
            #expect(knew["en"] == ["en-own-fin"])
            #expect(knew["raw"] == nil)

            // Own save metadata (isOwn = 1, seq = 1) must be preserved so it still acts as laterOwn for seq 0.
            let ctx = try fix.env.progressStore.fetchRefusalContext(
                volumeID: volume.id,
                saveSeq: 0,
                excludingSaveID: "older"
            )
            #expect(ctx.laterOwn.contains("en-own-fin"))
        }
    }

    @Test("opened(with:) with follows == true does not mark older unseen editions in remotePositions known")
    func testOpenedFollowsDoesNotMarkOlderUnseenEditionsKnown() async throws {
        // Reproduces ProgressFuzz seed=83: server holds [en 199F, raw 199].
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-open-follows-isolation")

        fix.server.hold(slug: "vol-open-follows-isolation", edition: "raw", slot: 199, updated: localTime.addingTimeInterval(-30), isCompleted: false, save: "raw-199")
        fix.server.hold(slug: "vol-open-follows-isolation", edition: "en", slot: 199, updated: localTime, isCompleted: true, save: "en-199F")
        try fix.env.catalogStore.setServerReadState(.finished, forVolumeID: volume.id)

        // Open en from library (follows == true, no explicitPage) on an already-finished volume.
        let reader = try await fix.openReader(volume, edition: "en", at: nil)
        #expect(reader.offer == nil)

        let knewAfterOpen = try fix.env.progressStore.buildTurnKnew(volumeID: volume.id)
        #expect(knewAfterOpen["en"] == ["en-199F"])
        #expect(knewAfterOpen["raw"] == nil)

        // Switching to raw must offer unseen raw 199 rather than overwriting it on the next turn.
        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 8))
        while let check = reader.serverCheck { await check.value }
        #expect(reader.offer?.editionKey == "raw")
        #expect(reader.offer?.pageIndex == 199)
        #expect(fix.server.storedPosition(slug: "vol-open-follows-isolation", edition: "raw")?.slot == 199)
        reader.close()
    }

    // MARK: - Close, handoff, edition-switch drift, and last-page dismiss

    @Test("close() after completeVolumeForHandoff preserves the completion instead of reverting to the drawn offer")
    func testCloseAfterCompleteVolumeForHandoffPreservesCompletion() async throws {
        // Reproduces ProgressFuzz seed=506/596.
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-handoff-offer")

        fix.server.hold(slug: "vol-handoff-offer", edition: "raw", slot: 150, updated: localTime, save: "srv-150")
        let reader = try await fix.openReader(volume, edition: "raw", at: 10)
        #expect(reader.offer?.pageIndex == 150)

        reader.markOfferDrawn()
        fix.env.completeVolumeForHandoff(
            volume: volume,
            editionKey: "raw",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )
        reader.close()
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(fix.server.storedPosition(slug: "vol-handoff-offer", edition: "raw")?.isCompleted == true)
        #expect(fix.server.storedPosition(slug: "vol-handoff-offer", edition: "raw")?.slot == 199)
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw")?.isCompleted == true)
        #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("changedEdition after drifting onto the last page under an offer preserves and sends the finish with knew")
    func testChangedEditionAfterDriftingToEndUnderOfferSendsFinishWithKnew() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-drift-switch")

        fix.server.hold(slug: "vol-drift-switch", edition: "raw", slot: 150, updated: localTime, save: "srv-150")
        let reader = try await fix.openReader(volume, edition: "raw", at: 10)
        #expect(reader.offer?.pageIndex == 150)
        reader.markOfferDrawn()

        // Scroll already under way (began: 0) drifts onto last page (199, isCompleted = true).
        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 199, isCompleted: true), began: 0)
        #expect(reader.offer?.pageIndex == 150)

        // Switching to en before closing must save & send the drifted raw finish (carrying srv-150 in knew).
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 0))
        while let check = reader.serverCheck { await check.value }
        await fix.env.waitForPendingProgressSyncs()

        let rawFinishPut = fix.server.puts.first { $0.body.edition == "raw" && $0.body.end != nil }
        let verifiedPut = try #require(rawFinishPut)
        #expect(verifiedPut.status == 204)
        #expect(verifiedPut.body.knew?["raw"]?.contains("srv-150") == true)
        #expect(fix.server.storedPosition(slug: "vol-drift-switch", edition: "raw")?.isCompleted == true)
        reader.close()
    }

    @Test("Dismissing or closing after drift on the last page under an offer sends knew so concurrent w3 triggers 409")
    func testLastPageOfferDismissAndDriftCloseIncludeKnew() async throws {
        // Case A: Dismissing an offer while on the last page sends knew containing offeredSaveID.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-dismiss-last-knew")

            let reader = try await fix.openReader(volume, edition: "raw", at: 10)
            reader.sceneLeftForeground()
            fix.server.hold(slug: "vol-dismiss-last-knew", edition: "raw", slot: 150, updated: localTime.addingTimeInterval(10), save: "w2")
            reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 199, isCompleted: true))
            reader.sceneReturnedToForeground()
            while let check = reader.serverCheck { await check.value }
            await fix.env.waitForPendingProgressSyncs()

            #expect(reader.offer?.pageIndex == 150)
            reader.markOfferDrawn()

            // Another device writes w3 while the offer w2 is on screen; dismissing on last page must NOT overwrite w3!
            fix.server.hold(slug: "vol-dismiss-last-knew", edition: "raw", slot: 180, updated: localTime.addingTimeInterval(20), save: "w3")
            reader.dismissOffer()
            await fix.env.waitForPendingProgressSyncs()

            let lastPut = try #require(fix.server.puts.last)
            #expect(lastPut.body.end != nil)
            #expect(lastPut.body.knew?["raw"]?.contains("w2") == true)
            #expect(lastPut.status == 409)
            #expect(fix.server.storedPosition(slug: "vol-dismiss-last-knew", edition: "raw")?.save == "w3")
            #expect(reader.offer?.pageIndex == 180)
            reader.close()
        }

        // Case B: Drifting onto the last page under an offer and closing sends knew containing offeredSaveID.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-drift-close-knew")

            fix.server.hold(slug: "vol-drift-close-knew", edition: "raw", slot: 150, updated: localTime, save: "w2")
            let reader = try await fix.openReader(volume, edition: "raw", at: 10)
            #expect(reader.offer?.pageIndex == 150)
            reader.markOfferDrawn()

            reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 199, isCompleted: true), began: 0)
            fix.server.hold(slug: "vol-drift-close-knew", edition: "raw", slot: 180, updated: localTime.addingTimeInterval(20), save: "w3")
            reader.close()
            await fix.env.waitForPendingProgressSyncs()

            let lastPut = try #require(fix.server.puts.last)
            #expect(lastPut.body.end != nil)
            #expect(lastPut.body.knew?["raw"]?.contains("w2") == true)
            #expect(lastPut.status == 409)
            #expect(fix.server.storedPosition(slug: "vol-drift-close-knew", edition: "raw")?.save == "w3")
        }
    }

    // MARK: - Cross-edition offers & mixed comic/book isolation

    @Test("Live 409 on another edition or media kind never pushes non-finish offer into active reader and drops cleared waiting turn")
    func testLive409ScopedByActiveReaderEditionAndMediaKind() async throws {
        // Case A (seed=67): open raw -> turn offline in raw -> switch to en -> sync raw gets 409 [raw 102].
        // Active en reader must NOT display raw 102 offer.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-cross-ed-409")

            let reader = try await fix.openReader(volume, edition: "raw", at: 0)
            fix.server.setPreFlightErrors(["PUT /api/works/vol-cross-ed-409/progress": .notConnectedToInternet])
            reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 2))
            await fix.env.waitForPendingProgressSyncs()

            // Switch active reader to en.
            fix.server.hold(slug: "vol-cross-ed-409", edition: "en", slot: 10, updated: localTime, save: "en-10")
            reader.readerMoved(to: fix.turn(volume, edition: "en", to: 10))
            while let check = reader.serverCheck { await check.value }

            // Server advances raw to 102; background flush sends raw 2 -> 409 [raw 102].
            fix.server.hold(slug: "vol-cross-ed-409", edition: "raw", slot: 102, updated: localTime.addingTimeInterval(10), save: "raw-102")
            fix.server.setPreFlightErrors([:])
            await fix.env.syncPendingProgress()

            #expect(reader.offer == nil)
            let pending = try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id)
            #expect(pending.count == 1)
            #expect(pending.first?.refusedEditionKey == "raw")
            #expect(pending.first?.offeredPosition.pageIndex == 102)
            reader.close()
        }

        // Case B: mixed comic + book volume: EPUB reader open on "novel", waiting comic turn in "raw" gets 409 [] (cleared).
        // Because "raw" is not open, openReader must be false so "raw" drops cleanly instead of resending.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-mixed-clear", comicEditions: ["raw"], bookEditions: ["novel"])

            // Seed known raw save and an offline waiting comic turn in raw.
            fix.server.hold(slug: "vol-mixed-clear", edition: "raw", slot: 10, updated: localTime, save: "raw-10")
            let rawReader = try await fix.openReader(volume, edition: "raw", at: 10)
            rawReader.close()
            fix.server.setPreFlightErrors(["PUT /api/works/vol-mixed-clear/progress": .notConnectedToInternet])
            fix.env.saveProgress(fix.turn(volume, edition: "raw", to: 15), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()

            // Open EPUB reader on "novel" while server clears raw (positions = []).
            fix.server.clear(slug: "vol-mixed-clear")
            fix.server.setPreFlightErrors([:])
            let bookReader = try await fix.openReader(volume, edition: "novel", at: 0, isBook: true)

            await fix.env.syncPendingProgress()

            #expect(bookReader.offer == nil)
            #expect(fix.server.storedPosition(slug: "vol-mixed-clear", edition: "raw") == nil)
            #expect(try fix.env.progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: "raw") == nil)
            bookReader.close()
        }
    }

    @Test("persistedPendingOffer does not leak across editions or media kinds, and overruleServerPosition clears only its edition")
    func testPersistedPendingOfferAndOverruleScopedByEdition() async throws {
        // Reproduces seed=403 + overruleServerPosition cross-edition offer wipe.
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-persist-scope", comicEditions: ["raw", "en"], bookEditions: ["novel"])

        let enOffer = PendingPositionOffer(
            volumeID: volume.id,
            sourceID: fix.source.id,
            refusedEditionKey: "en",
            offeredPosition: fix.turn(volume, edition: "en", to: 102),
            offeredSaveID: "en-102",
            answerPositions: [PositionSaveAnswerEntry(edition: "en", saveID: "en-102")],
            seqFloor: 0
        )
        try fix.env.progressStore.savePendingOffer(enOffer)

        #expect(fix.env.persistedPendingOffer(for: volume.id, editionKey: "en")?.offeredSaveID == "en-102")
        #expect(fix.env.persistedPendingOffer(for: volume.id, editionKey: "en", mediaKind: .comic)?.offeredSaveID == "en-102")
        #expect(fix.env.persistedPendingOffer(for: volume.id, editionKey: "en", mediaKind: .epub) == nil)
        #expect(fix.env.persistedPendingOffer(for: volume.id, editionKey: "raw") == nil)
        #expect(fix.env.persistedPendingOffer(for: volume.id, editionKey: "novel") == nil)
        #expect(fix.env.persistedPendingOffer(for: volume.id, editionKey: nil) == nil)

        // Opening "novel" (EPUB) offline must NOT surface comic "en"'s persisted offer.
        let offlineBookSession = fix.env.makeReaderSession(volume: volume, editionKey: "novel", preferredMediaKind: .epub)
        let offlineBookReader = ReaderProgressSession(environment: fix.env, session: offlineBookSession)
        offlineBookReader.open()
        offlineBookReader.show(fix.turn(volume, edition: "novel", to: 0, isBook: true))
        offlineBookReader.openedWithoutAnswer()
        #expect(offlineBookReader.offer == nil)
        offlineBookReader.close()

        // Opening "raw" offline must NOT surface "en"'s persisted offer.
        let offlineSession = fix.env.makeReaderSession(volume: volume, editionKey: "raw")
        let offlineReader = ReaderProgressSession(environment: fix.env, session: offlineSession)
        offlineReader.open()
        offlineReader.show(fix.turn(volume, edition: "raw", to: 0))
        offlineReader.openedWithoutAnswer()
        #expect(offlineReader.offer == nil)
        offlineReader.close()

        // Completing "raw" via completeVolumeForHandoff must NOT wipe "en"'s persisted offer.
        fix.env.completeVolumeForHandoff(
            volume: volume,
            editionKey: "raw",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )
        let remaining = try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id)
        #expect(remaining.map(\.refusedEditionKey) == ["en"])
    }

    // MARK: - Reader preparation & open/offer lifecycle

    @Test("YSeq regression pend12en O199F E P T120 L O0 R keeps opening edition on waiting turn and preserves raw finish")
    func testYSeqPend12enCrossEditionFinishKeepsWaitingEdition() async throws {
        // Reproduces YSeqSuite book sequence `pend12en O199F E P T120 L O0 R` with total=0 (1000 units).
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-pend12en", comicEditions: [], bookEditions: ["raw", "en"], pageCount: 0)
        let units = 1000

        // pend12en: seed en at 10, then leave waiting turn at en 12 offline.
        let seedSave = try #require(
            fix.server.hold(slug: "vol-pend12en", edition: "en", slot: 10, updated: localTime.addingTimeInterval(-600))
        )
        try fix.env.progressStore.saveProgress(
            fix.turn(volume, edition: "en", to: 10, totalPages: units, isBook: true),
            needsSync: false
        )
        try fix.env.progressStore.recordServerPositionKnown(
            volumeID: volume.id,
            sourceID: fix.source.id,
            editionKey: "en",
            saveID: seedSave,
            seqFloor: 0
        )

        fix.server.setFailing(["GET /api/works/vol-pend12en/progress", "PUT /api/works/vol-pend12en/progress"])
        let pendReader = ReaderProgressSession(
            environment: fix.env,
            session: fix.env.makeReaderSession(volume: volume, editionKey: "en", preferredMediaKind: .epub)
        )
        pendReader.open()
        pendReader.readerMoved(to: fix.turn(volume, edition: "en", to: 11, totalPages: units, isBook: true))
        pendReader.openedWithoutAnswer()
        pendReader.readerMoved(to: fix.turn(volume, edition: "en", to: 12, totalPages: units, isBook: true))
        pendReader.close()
        while let check = pendReader.serverCheck { await check.value }
        await fix.env.waitForPendingProgressSyncs()
        fix.server.setFailing([])

        // O199F: another device finishes raw on the server (newer timestamp than en 12 waiting turn).
        fix.server.hold(slug: "vol-pend12en", edition: "raw", slot: 199, updated: Date().addingTimeInterval(5), isCompleted: true)

        // E P: open at end without explicit edition key.
        let session = fix.env.makeReaderSession(volume: volume, preferredMediaKind: .epub, landAtEnd: true)
        #expect(session.explicitEditionKey == nil)
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: session.volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            explicitPage: session.explicitPage,
            preferredMediaKind: session.preferredMediaKind
        )

        // Must stay on "en" (waiting turn) and surface the "raw" finish offer, NOT hijack onto raw page 0.
        #expect(prepared.resolvedEditionKey == "en")
        reader.show(ReadingProgress(
            volumeID: volume.id,
            editionKey: prepared.resolvedEditionKey ?? "en",
            pageIndex: 0,
            totalPages: 0,
            bookLocator: BookLocator(chapterIndex: 7, chapterProgress: 0.5, bookProgress: 1.0)
        ))
        reader.opened(with: prepared)

        #expect(reader.offer?.editionKey == "raw")
        #expect(reader.offer?.isCompleted == true)

        // T120: turn in en -> sends en (slot 24), leaving raw 199F intact on the server.
        reader.markOfferDrawn()
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 120, totalPages: units, isBook: true))
        await fix.env.waitForPendingProgressSyncs()

        #expect(fix.server.puts.last?.body.edition == "en")
        #expect(fix.server.storedPosition(slug: "vol-pend12en", edition: "raw")?.isCompleted == true)
        #expect(fix.server.storedPosition(slug: "vol-pend12en", edition: "raw")?.slot == 199)

        // L O0 R: background/foreground cycle.
        reader.sceneLeftForeground()
        fix.server.hold(slug: "vol-pend12en", edition: "raw", slot: 0, updated: Date())
        reader.sceneReturnedToForeground()
        while let check = reader.serverCheck { await check.value }
        await fix.env.waitForPendingProgressSyncs()
        reader.close()
    }

    @Test("YSeq regression row10 O195F E P Y P D120 preserves offer across re-open so trailing scroll does not overwrite finish")
    func testYSeqRow10ReopenKeepsOfferUnderTrailingScroll() async throws {
        // Reproduces YSeqSuite comic sequence `row10 O195F E P Y P D120` with total=0 (200 units).
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-row10-reopen", pageCount: 0)

        let seedSave = try #require(
            fix.server.hold(slug: "vol-row10-reopen", edition: "raw", slot: 10, updated: localTime.addingTimeInterval(-600))
        )
        try fix.env.progressStore.saveProgress(
            fix.turn(volume, edition: "raw", to: 10, totalPages: 200),
            needsSync: false
        )
        try fix.env.progressStore.recordServerPositionKnown(
            volumeID: volume.id,
            sourceID: fix.source.id,
            editionKey: "raw",
            saveID: seedSave,
            seqFloor: 0
        )

        // O195F
        fix.server.hold(slug: "vol-row10-reopen", edition: "raw", slot: 195, updated: Date(), isCompleted: true)

        // E P (total == 0 on initial show, matching YSeqSuite)
        let session = fix.env.makeReaderSession(volume: volume, preferredMediaKind: .comic, landAtEnd: true)
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        let prep1 = try await fix.env.prepareTaiyakuReader(
            for: session.volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            explicitPage: session.explicitPage,
            preferredMediaKind: session.preferredMediaKind
        )
        reader.show(ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 0))
        reader.opened(with: prep1)
        #expect(reader.offer?.pageIndex == 195)
        #expect(reader.offer?.isCompleted == true)

        // Y P (re-open and re-prepare)
        reader.open()
        let prep2 = try await fix.env.prepareTaiyakuReader(
            for: session.volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            explicitPage: session.explicitPage,
            preferredMediaKind: session.preferredMediaKind
        )
        reader.show(ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 0))
        reader.opened(with: prep2)
        #expect(reader.offer?.pageIndex == 195)

        // D120 (scroll already under way: began = 0) must NOT overwrite raw 195F!
        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 120), began: 0)
        await fix.env.waitForPendingProgressSyncs()
        reader.close()
        await fix.env.syncPendingProgress()

        #expect(fix.server.puts.isEmpty)
        #expect(fix.server.storedPosition(slug: "vol-row10-reopen", edition: "raw")?.slot == 195)
        #expect(fix.server.storedPosition(slug: "vol-row10-reopen", edition: "raw")?.isCompleted == true)
    }

    @Test("Live turn made while .opening resends with empty knew when server was cleared instead of dropping")
    func testOpeningLiveTurnResendsOnServerClearWhilePreExistingWaitingTurnDrops() async throws {
        // Case A: live turn made during .opening while prepareTaiyakuReader is in flight -> resent after 409 []/clear.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-opening-live-clear")

            fix.server.hold(slug: "vol-opening-live-clear", edition: "raw", slot: 10, updated: localTime, save: "w1")
            let initial = try await fix.openReader(volume, edition: "raw", at: 10)
            initial.close()

            // Server cleared (web marked unread) while GET /progress is in flight.
            fix.server.clear(slug: "vol-opening-live-clear")
            let session = fix.env.makeReaderSession(volume: volume, editionKey: "raw")
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            reader.show(fix.turn(volume, edition: "raw", to: 10))

            // User turns to page 11 while prepareTaiyakuReader is still running / before opened(with:).
            reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 11))
            let prepared = try await fix.env.prepareTaiyakuReader(
                for: volume,
                currentEditions: session.editions,
                explicitEditionKey: session.explicitEditionKey,
                preferredMediaKind: session.preferredMediaKind
            )
            reader.opened(with: prepared)
            await fix.env.waitForPendingProgressSyncs()

            #expect(fix.server.storedPosition(slug: "vol-opening-live-clear", edition: "raw")?.slot == 11)
            #expect(fix.server.puts.last?.status == 204)
            #expect(fix.server.puts.last?.body.knew == [:])
            reader.close()
        }

        // Case B: pre-existing waiting turn (unmoved in new open) still drops cleanly on server clear.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-opening-waiting-drop")

            fix.server.hold(slug: "vol-opening-waiting-drop", edition: "raw", slot: 10, updated: localTime, save: "w1")
            let initial = try await fix.openReader(volume, edition: "raw", at: 10)
            initial.close()

            fix.server.setPreFlightErrors(["PUT /api/works/vol-opening-waiting-drop/progress": .notConnectedToInternet])
            fix.env.saveProgress(fix.turn(volume, edition: "raw", to: 14), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()
            fix.server.setPreFlightErrors([:])
            fix.server.clear(slug: "vol-opening-waiting-drop")

            let reader = try await fix.openReader(volume, edition: "raw", at: nil)
            #expect(fix.server.puts.isEmpty)
            #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw") == nil)
            reader.close()
        }
    }

    @Test("Turning from a previously adopted position before prepare completes records its saveID as known")
    func testTurnFromAdoptedPositionBeforePrepareRecordsSaveIDKnown() async throws {
        // Reproduces ProgressFuzz seed=28/46.
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-adopted-turn")

        // Previously, prepareTaiyakuReader adopted raw 102 while opening en (so raw 102 is in reading_progress, not known_saves).
        fix.server.hold(slug: "vol-adopted-turn", edition: "raw", slot: 102, updated: localTime.addingTimeInterval(-10), save: "r-102")
        fix.server.hold(slug: "vol-adopted-turn", edition: "en", slot: 20, updated: localTime, save: "e-20")
        let enReader = try await fix.openReader(volume, edition: "en", at: 20)
        enReader.close()

        // Now user opens raw from library (opens at adopted raw 102) and turns to 104 BEFORE prepareTaiyakuReader returns.
        let session = fix.env.makeReaderSession(volume: volume, editionKey: "raw")
        #expect(session.initialPage == 102)
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        reader.show(fix.turn(volume, edition: "raw", to: 102))
        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 103))
        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 104))

        let prepared = try await fix.env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            preferredMediaKind: session.preferredMediaKind
        )
        reader.opened(with: prepared)
        await fix.env.waitForPendingProgressSyncs()

        #expect(reader.offer == nil)
        #expect(fix.server.storedPosition(slug: "vol-adopted-turn", edition: "raw")?.slot == 104)
        reader.close()
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw")?.pageIndex == 104)
    }

    @Test("opened(with:) clears stale pending_position_offers when opening cleanly on server position")
    func testOpenedClearsStalePendingPositionOffers() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-stale-offer-clear")

        let staleOffer = PendingPositionOffer(
            volumeID: volume.id,
            sourceID: fix.source.id,
            refusedEditionKey: "raw",
            offeredPosition: fix.turn(volume, edition: "raw", to: 50),
            offeredSaveID: "srv-50",
            answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "srv-50")],
            seqFloor: 0
        )
        try fix.env.progressStore.savePendingOffer(staleOffer)

        fix.server.hold(slug: "vol-stale-offer-clear", edition: "raw", slot: 60, updated: localTime, save: "srv-60")
        let reader = try await fix.openReader(volume, edition: "raw", at: nil)
        #expect(reader.offer == nil)
        #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
        reader.close()

        // Subsequent offline open must not surface the cleared stale offer.
        let offlineSession = fix.env.makeReaderSession(volume: volume, editionKey: "raw")
        let offlineReader = ReaderProgressSession(environment: fix.env, session: offlineSession)
        offlineReader.open()
        offlineReader.show(fix.turn(volume, edition: "raw", to: 60))
        offlineReader.openedWithoutAnswer()
        #expect(offlineReader.offer == nil)
        offlineReader.close()
    }

    // MARK: - Foreground server checks & debounced turn knowledge

    @Test("readServerPosition excludes laterOwn and own earlier finishes across editions")
    func testReadServerPositionDoesNotReofferOwnEarlierOrLaterFinish() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-own-finish-check")

        // Leave an offline waiting turn in en at seq 1 (turnKnew = {}).
        fix.server.setPreFlightErrors(["PUT /api/works/vol-own-finish-check/progress": .notConnectedToInternet])
        fix.env.saveProgress(fix.turn(volume, edition: "en", to: 5), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
        await fix.env.waitForPendingProgressSyncs()
        fix.server.setPreFlightErrors([:])

        // Finish raw from this device (seq 2, own finish confirmed on server) without flushing en 5.
        fix.env.saveProgress(
            fix.turn(volume, edition: "raw", to: 199, isCompleted: true),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()
        #expect(fix.server.storedPosition(slug: "vol-own-finish-check", edition: "raw")?.isCompleted == true)
        #expect(try fix.env.progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: "en") != nil)

        // Open en -> checkServer/readServerPosition must NOT offer our own raw finish back to en.
        let enSession = fix.env.makeReaderSession(volume: volume, editionKey: "en")
        let enReader = ReaderProgressSession(environment: fix.env, session: enSession)
        enReader.open()
        enReader.show(fix.turn(volume, edition: "en", to: 5))
        enReader.openedWithoutAnswer()
        enReader.sceneLeftForeground()
        enReader.sceneReturnedToForeground()
        while let check = enReader.serverCheck { await check.value }
        await fix.env.waitForPendingProgressSyncs()

        #expect(enReader.offer == nil)
        enReader.close()
    }

    @Test("Debounced rapid finish + edition switch + turn does not re-offer own earlier finish (seed=65)")
    func testDebouncedRapidFinishAndEditionSwitchDoesNotReofferOwnFinish() async throws {
        // Reproduces ProgressFuzz book seed=65: open@raw0 -> finishraw -> change3en -> drift4en -> flush.
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-seed65", comicEditions: [], bookEditions: ["raw", "en"])

        let reader = try await fix.openReader(volume, edition: "raw", at: 0, isBook: true)

        // Rapid debounced finish on raw, immediately switch to en and turn to en 4 BEFORE raw's debounced PUT fires.
        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 199, isCompleted: true, isBook: true))
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 3, isBook: true))
        while let check = reader.serverCheck { await check.value }
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 4, isBook: true))
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(reader.offer == nil)
        #expect(fix.server.storedPosition(slug: "vol-seed65", edition: "raw")?.isCompleted == true)
        #expect(fix.server.storedPosition(slug: "vol-seed65", edition: "en")?.slot == 4)
        #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
        reader.close()
    }

    // MARK: - Cross-media mode switch & zero-PUT offer acceptance

    @Test("Cross-media switchToComicMode destination sets landAtEnd and last page for comic finish")
    func testCrossMediaSwitchToComicModeTargetResolution() throws {
        let novel = Edition(id: "v:novel", key: "novel", label: "Novel", pageCount: 200, isDefault: true, mediaKind: .epub, volumeID: "home:work:vol-m")
        let comic = Edition(id: "v:raw", key: "raw", label: "Raw", pageCount: 180, isDefault: false, mediaKind: .comic, volumeID: "home:work:vol-m")
        let finish = ReadingProgress(
            volumeID: "home:work:vol-m",
            editionKey: "raw",
            pageIndex: 179,
            totalPages: 180,
            isCompleted: true
        )
        let destination = ReconciledOfferDestination.resolve(
            accepted: finish,
            currentEditionKey: "novel",
            isBookSession: true,
            hydratedEditions: [novel],
            allVolumeEditions: [novel, comic]
        )
        guard case .switchToComicMode(let edition, let target) = destination else {
            Issue.record("Expected .switchToComicMode, got \(destination)")
            return
        }
        #expect(edition.key == "raw")
        #expect(target.editionKey == "raw")
        #expect(target.pageIndex == 179)
        #expect(target.landAtEnd == true)

        let mountPlan = MangaReaderMountPlan.resolve(
            initialEditionKey: "novel",
            initialPage: 0,
            landAtEnd: false,
            reconciledTarget: target
        )
        #expect(mountPlan.editionKey == "raw")
        #expect(mountPlan.pageIndex == 179)
        #expect(mountPlan.landAtEnd == true)
        #expect(mountPlan.consumedReconciledToken == target.token)
        #expect(!MangaReaderMountPlan.shouldApplyUpdate(reconciledTarget: target, lastAppliedToken: mountPlan.consumedReconciledToken))
        let laterTarget = ReconciledReaderTarget(editionKey: "raw", pageIndex: 100, landAtEnd: false)
        #expect(MangaReaderMountPlan.shouldApplyUpdate(reconciledTarget: laterTarget, lastAppliedToken: mountPlan.consumedReconciledToken))
    }

    // MARK: - Cross-media preparation & later-own edition isolation

    @Test("prepareTaiyakuReader Loop 2 adopts target-edition finish even when an out-of-target media edition has a waiting conflict")
    func testMixedVolumePrepareAdoptsTargetFinishDespiteOtherMediaWaitingTurn() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-mixed-target-finish", comicEditions: ["raw"], bookEditions: ["novel"])

        // Previously read EPUB "novel" to page 50 (synced cleanly).
        fix.server.hold(slug: "vol-mixed-target-finish", edition: "novel", slot: 50, updated: localTime, save: "n-50")
        let initialBook = try await fix.openReader(volume, edition: "novel", at: 50, isBook: true)
        initialBook.close()
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "novel")?.pageIndex == 50)

        // Leave an offline waiting turn in comic "raw" (needsSync == 1).
        fix.server.setPreFlightErrors(["PUT /api/works/vol-mixed-target-finish/progress": .notConnectedToInternet])
        fix.env.saveProgress(
            fix.turn(volume, edition: "raw", to: 12),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()
        fix.server.setPreFlightErrors([:])

        // Another device finishes EPUB "novel".
        fix.server.hold(
            slug: "vol-mixed-target-finish",
            edition: "novel",
            slot: 199,
            updated: Date().addingTimeInterval(5),
            isCompleted: true,
            save: "n-fin"
        )

        // Open the EPUB reader from library (preferredMediaKind: .epub, explicitEditionKey: nil).
        let session = fix.env.makeReaderSession(volume: volume, preferredMediaKind: .epub)
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        let prepared = try await fix.env.prepareTaiyakuReader(
            for: session.volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            explicitPage: session.explicitPage,
            preferredMediaKind: session.preferredMediaKind
        )

        // Loop 2 must adopt "novel"'s finish into reading_progress and resolvedPageIndex == 0,
        // rather than skipping "novel" because out-of-target comic "raw" held a cross-edition offer.
        #expect(prepared.resolvedEditionKey == "novel")
        #expect(prepared.resolvedPageIndex == 0)
        #expect(prepared.adoptedProgress["novel"]?.isCompleted == true)
        let storedNovel = try #require(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "novel"))
        #expect(storedNovel.isCompleted == true)

        reader.show(fix.turn(volume, edition: "novel", to: prepared.resolvedPageIndex, isBook: true))
        reader.opened(with: prepared)
        await fix.env.waitForPendingProgressSyncs()
        // Newly adopted finish is surfaced as an offer rather than silently opening at page 0.
        #expect(reader.offer?.editionKey == "novel")
        #expect(reader.offer?.isCompleted == true)
        reader.close()
    }

    @Test("readServerPosition still offers unknown foreign finish or current-edition place when laterOwn exists in another edition")
    func testReadServerPositionStillOffersForeignFinishAndCurrentEditionWhenLaterOwnExists() async throws {
        // Case A: waiting turn in "en" (seq 1), later own save in "raw" (seq 2), foreign finish in "zh" (newest).
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-laterown-zh-fin", comicEditions: ["raw", "en", "zh"])

            // Seed offline waiting turn in "en" (seq 1).
            fix.server.setPreFlightErrors(["PUT /api/works/vol-laterown-zh-fin/progress": .notConnectedToInternet])
            fix.env.saveProgress(fix.turn(volume, edition: "en", to: 5), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()
            fix.server.setPreFlightErrors([:])

            // This device saves a non-finish in "raw" (seq 2, confirmed).
            fix.env.saveProgress(fix.turn(volume, edition: "raw", to: 12), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()

            // Another device finishes "zh" (newest).
            fix.server.hold(slug: "vol-laterown-zh-fin", edition: "zh", slot: 199, updated: Date().addingTimeInterval(5), isCompleted: true, save: "zh-fin")

            let enSession = fix.env.makeReaderSession(volume: volume, editionKey: "en")
            let enReader = ReaderProgressSession(environment: fix.env, session: enSession)
            enReader.open()
            enReader.show(fix.turn(volume, edition: "en", to: 5))
            enReader.openedWithoutAnswer()
            enReader.sceneLeftForeground()
            enReader.sceneReturnedToForeground()
            while let check = enReader.serverCheck { await check.value }
            await fix.env.waitForPendingProgressSyncs()

            #expect(enReader.offer?.editionKey == "zh")
            #expect(enReader.offer?.isCompleted == true)
            enReader.close()
        }

        // Case B: waiting turn in "en" (seq 1), later own save in "raw" (seq 2), foreign advance in "en" (slot 150).
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-laterown-en-other", comicEditions: ["raw", "en"])

            // Seed offline waiting turn in "en" (seq 1).
            fix.server.setPreFlightErrors(["PUT /api/works/vol-laterown-en-other/progress": .notConnectedToInternet])
            fix.env.saveProgress(fix.turn(volume, edition: "en", to: 5), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()
            fix.server.setPreFlightErrors([:])

            // This device saves a non-finish in "raw" (seq 2, confirmed).
            fix.env.saveProgress(fix.turn(volume, edition: "raw", to: 12), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()

            // Another device writes en 150 while server also holds raw-own.
            fix.server.hold(slug: "vol-laterown-en-other", edition: "en", slot: 150, updated: Date().addingTimeInterval(5), save: "en-other")

            let enSession = fix.env.makeReaderSession(volume: volume, editionKey: "en")
            let enReader = ReaderProgressSession(environment: fix.env, session: enSession)
            enReader.open()
            enReader.show(fix.turn(volume, edition: "en", to: 5))
            enReader.openedWithoutAnswer()
            enReader.sceneLeftForeground()
            enReader.sceneReturnedToForeground()
            while let check = enReader.serverCheck { await check.value }
            await fix.env.waitForPendingProgressSyncs()

            #expect(enReader.offer?.editionKey == "en")
            #expect(enReader.offer?.pageIndex == 150)
            #expect(fix.server.storedPosition(slug: "vol-laterown-en-other", edition: "en")?.save == "en-other")
            enReader.close()
        }
    }

    // MARK: - Concurrency, stale-generation, and offer-reconciliation regressions

    @Test("Cross-edition finish offer is cleared when own save lands in the offered edition")
    func testCrossEditionOfferClearedWhenOfferedEditionLandsOwnSave() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-stale-cross-offer", comicEditions: ["raw", "en"])
        fix.server.hold(
            slug: "vol-stale-cross-offer",
            edition: "en",
            slot: 199,
            updated: Date().addingTimeInterval(-10),
            isCompleted: true,
            save: "en-other-fin"
        )

        // Open "raw" while GET fails, turn, then come online so checkServer persists a cross-edition "en" offer under "raw".
        fix.server.setFailing(["GET /api/works/vol-stale-cross-offer/progress"])
        let session = fix.env.makeReaderSession(volume: volume, editionKey: "raw", landAtEnd: true)
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        reader.open()
        reader.openedWithoutAnswer()
        fix.server.setFailing([])
        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 3))
        while let check = reader.serverCheck { await check.value }
        await fix.env.waitForPendingProgressSyncs()
        #expect(reader.offer?.editionKey == "en")
        #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).contains {
            $0.refusedEditionKey == "raw" && $0.offeredPosition.editionKey == "en"
        })

        // Switch to "en" without answering the "raw" offer and finish "en" on the server (204).
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 7))
        while let check = reader.serverCheck { await check.value }
        if reader.offer != nil {
            reader.dismissOffer()
        }
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 199, isCompleted: true))
        await fix.env.waitForPendingProgressSyncs()
        #expect(fix.server.storedPosition(slug: "vol-stale-cross-offer", edition: "en")?.save != "en-other-fin")
        reader.close()

        // Relaunch and open "raw" offline: the superseded "en" offer must be gone.
        try await fix.relaunch()
        let relaunchedSession = fix.env.makeReaderSession(volume: volume, editionKey: "raw")
        let offlineReader = ReaderProgressSession(environment: fix.env, session: relaunchedSession)
        offlineReader.open()
        offlineReader.show(fix.turn(volume, edition: "raw", to: 3))
        offlineReader.openedWithoutAnswer()
        #expect(offlineReader.offer == nil)
        #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
        offlineReader.close()
    }

    @Test("Closing an unread reader after finishing on the last page sends the finish over server unfinished last page")
    func testClosingWithUnreadFinishOverServerUnfinishedLastPageSendsFinish() async throws {
        for makeAmbiguousBeforeClose in [false, true] {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-unread-finish-\(makeAmbiguousBeforeClose)", comicEditions: ["raw", "en"])
            fix.server.hold(
                slug: "vol-unread-finish-\(makeAmbiguousBeforeClose)",
                edition: "raw",
                slot: 199,
                updated: Date().addingTimeInterval(-10),
                isCompleted: false,
                save: "srv-end-unfinished"
            )

            fix.server.setFailing(["GET /api/works/vol-unread-finish-\(makeAmbiguousBeforeClose)/progress"])
            let session = fix.env.makeReaderSession(volume: volume, editionKey: "raw")
            let reader = ReaderProgressSession(environment: fix.env, session: session)
            reader.open()
            reader.show(fix.turn(volume, edition: "raw", to: 0))
            reader.openedWithoutAnswer()

            // Turn/drift to page 199 finished while still .unread.
            reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 199, isCompleted: true), began: 0)
            while let check = reader.serverCheck { await check.value }
            if makeAmbiguousBeforeClose,
               let pending = try fix.env.progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: "raw"),
               let saveID = pending.metadata.saveID
            {
                try fix.env.progressStore.markMayHaveArrived(volumeID: volume.id, editionKey: "raw", saveID: saveID)
            }

            fix.server.setFailing([])
            reader.close()
            while let check = reader.serverCheck { await check.value }
            await fix.env.waitForPendingProgressSyncs()
            await fix.env.syncPendingProgress()

            #expect(fix.server.storedPosition(slug: "vol-unread-finish-\(makeAmbiguousBeforeClose)", edition: "raw")?.isCompleted == true)
            #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw")?.isCompleted == true)
            #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
        }
    }

    @Test("prepareTaiyakuReader does not revert an ignored local turn back to a confirmed-known server position")
    func testPrepareDoesNotRevertIgnoredLocalTurnToConfirmedKnownServerSave() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-ignore-no-revert", comicEditions: ["raw", "en"])
        fix.server.hold(
            slug: "vol-ignore-no-revert",
            edition: "en",
            slot: 199,
            updated: Date().addingTimeInterval(-30),
            isCompleted: false,
            save: "en-srv-end"
        )

        // Open "raw", switch to "en", see "en 199" offer, and answer it with a turn to "en 5" while blocking PUT.
        let reader = try await fix.openReader(volume, edition: "raw", at: 0)
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 2))
        while let check = reader.serverCheck { await check.value }
        #expect(reader.offer?.editionKey == "en")
        #expect(reader.offer?.pageIndex == 199)
        reader.markOfferDrawn()

        // Hold "en 5" unsent while switching to "raw" and handing off "raw 199F" (later own save).
        fix.server.setPreFlightErrors(["PUT /api/works/vol-ignore-no-revert/progress": .notConnectedToInternet])
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 5))
        await fix.env.waitForPendingProgressSyncs()
        fix.server.setPreFlightErrors([:])

        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 199, isCompleted: true))
        fix.env.completeVolumeForHandoff(
            volume: volume,
            editionKey: "raw",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )
        reader.close()
        while let check = reader.serverCheck { await check.value }
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        // "en 5" got 409 [raw 199F, en 199] -> .ignore, leaving "en 5" locally and "en 199" on server.
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")?.pageIndex == 5)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Opening the volume again must not overwrite "en 5" with already-known "en 199".
        let prep = try await fix.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prep.adoptedProgress["en"] == nil)
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")?.pageIndex == 5)
    }

    @Test("prepareTaiyakuReader does not revert an ignored local turn to an unconfirmed earlier own server save")
    func testPrepareDoesNotRevertIgnoredLocalTurnToUnconfirmedOwnServerSave() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-ignore-unconfirmed-own", comicEditions: ["raw", "en"])

        // Save "en 4" where PUT lands on server but the 204 response is lost (stays unconfirmed own).
        let reader = try await fix.openReader(volume, edition: "raw", at: 0)
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 2))
        while let check = reader.serverCheck { await check.value }
        fix.server.setUnanswered(["PUT /api/works/vol-ignore-unconfirmed-own/progress"], by: .failure(.networkConnectionLost))
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 4))
        await fix.env.waitForPendingProgressSyncs()
        fix.server.setUnanswered([])
        #expect(fix.server.storedPosition(slug: "vol-ignore-unconfirmed-own", edition: "en")?.slot == 4)

        // Advance to "en 5" (seq 2) while holding PUT, then hand off "raw 199F" (seq 3).
        fix.server.setPreFlightErrors(["PUT /api/works/vol-ignore-unconfirmed-own/progress": .notConnectedToInternet])
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 5))
        await fix.env.waitForPendingProgressSyncs()
        fix.server.setPreFlightErrors([:])

        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 199, isCompleted: true))
        fix.env.completeVolumeForHandoff(
            volume: volume,
            editionKey: "raw",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )
        reader.close()
        while let check = reader.serverCheck { await check.value }
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")?.pageIndex == 5)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Next prepare must keep "en 5" rather than reverting to unconfirmed-own "en 4".
        let prep = try await fix.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prep.adoptedProgress["en"] == nil)
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")?.pageIndex == 5)
    }

    @Test("Turning away from an adopted server position while offline clears a matching undrawn persisted offer")
    func testTurningFromAdoptedServerPositionWhileOfflineClearsMatchingPersistedOffer() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-adopted-clears-offer", comicEditions: ["raw", "en"])
        let offerSave = try #require(
            fix.server.hold(
                slug: "vol-adopted-clears-offer",
                edition: "en",
                slot: 102,
                updated: Date().addingTimeInterval(-30),
                save: "en-srv-102"
            )
        )

        // Persist an undrawn offer for en 102, and adopt en 102 on a separate open in "raw".
        try fix.env.progressStore.savePendingOffer(PendingPositionOffer(
            volumeID: volume.id,
            sourceID: fix.source.id,
            refusedEditionKey: "en",
            offeredPosition: fix.turn(volume, edition: "en", to: 102),
            offeredSaveID: offerSave,
            answerPositions: [PositionSaveAnswerEntry(edition: "en", saveID: offerSave)],
            seqFloor: 0
        ))
        let rawReader = try await fix.openReader(volume, edition: "raw", at: 0)
        rawReader.close()
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")?.pageIndex == 102)

        // Reopen directly in "en" (adopted 102) while GET fails, and turn past 102 to 199F before prepare fails.
        fix.server.setStatus(502, for: ["GET /api/works/vol-adopted-clears-offer", "GET /api/works/vol-adopted-clears-offer/progress"])
        let enSession = fix.env.makeReaderSession(volume: volume, editionKey: "en")
        let enReader = ReaderProgressSession(environment: fix.env, session: enSession)
        enReader.open()
        enReader.readerMoved(to: fix.turn(volume, edition: "en", to: 199, isCompleted: true))
        enReader.openedWithoutAnswer()

        #expect(enReader.offer == nil)
        #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
        enReader.close()
    }

    @Test("completeVolumeForHandoff over an undrawn active offer marks it known so later turns do not re-offer it")
    func testCompleteVolumeForHandoffOverUndrawnOfferMarksOfferedSaveKnown() async throws {
        // Reproduces ProgressFuzz comic seed=56.
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-handoff-undrawn", comicEditions: ["raw", "en"])

        let reader = try await fix.openReader(volume, edition: "en", at: 0)
        fix.server.hold(
            slug: "vol-handoff-undrawn",
            edition: "en",
            slot: 198,
            updated: localTime.addingTimeInterval(2),
            isCompleted: true,
            save: "srv-en-198"
        )
        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        while let check = reader.serverCheck { await check.value }
        #expect(reader.offer?.editionKey == "en")
        #expect(reader.offer?.pageIndex == 198)

        // User completes via handoff before markOfferDrawn fires while PUT fails with 503.
        fix.server.setFailing(["PUT /api/works/vol-handoff-undrawn/progress"])
        fix.env.completeVolumeForHandoff(
            volume: volume,
            editionKey: "en",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )
        reader.close()
        await fix.env.waitForPendingProgressSyncs()

        try await fix.relaunch()
        let rawSession = fix.env.makeReaderSession(volume: volume, editionKey: "raw", landAtEnd: true)
        let rawReader = ReaderProgressSession(environment: fix.env, session: rawSession)
        rawReader.open()
        rawReader.readerMoved(to: fix.turn(volume, edition: "raw", to: 2))
        let prep = try await fix.env.prepareTaiyakuReader(
            for: volume,
            currentEditions: rawSession.editions,
            explicitEditionKey: rawSession.explicitEditionKey,
            explicitPage: rawSession.explicitPage,
            preferredMediaKind: rawSession.preferredMediaKind
        )
        rawReader.opened(with: prep)
        while let check = rawReader.serverCheck { await check.value }

        let knew = try fix.env.progressStore.buildTurnKnew(volumeID: volume.id)
        #expect(knew["en"]?.contains("srv-en-198") == true)
        #expect(rawReader.offer == nil)
        rawReader.close()
    }

    @Test("Superseded in-flight PUT returning 409 drops stale conflict instead of persisting an offer")
    func testSupersededInFlightPutReturning409DoesNotPersistStaleOffer() async throws {
        // Reproduces ProgressFuzz book seed=100 stale-generation 409 race.
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-superseded-409", comicEditions: [], bookEditions: ["raw", "en"])

        // Confirm an initial position in "en" so "en" has a server save ID, then hold raw 198F unseen.
        fix.server.hold(slug: "vol-superseded-409", edition: "en", slot: 1, updated: localTime, save: "srv-en-1")
        let initial = try await fix.openReader(volume, edition: "en", at: 1, isBook: true)
        initial.close()

        fix.server.hold(
            slug: "vol-superseded-409",
            edition: "raw",
            slot: 198,
            updated: localTime.addingTimeInterval(5),
            isCompleted: true,
            save: "srv-raw-198"
        )
        fix.server.setPreFlightErrors(["PUT /api/works/vol-superseded-409/progress": .notConnectedToInternet])
        fix.env.saveProgress(
            fix.turn(volume, edition: "en", to: 3, isBook: true),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()
        fix.server.setPreFlightErrors([:])

        let (put1Started, put1Cont) = AsyncStream<Void>.makeStream()
        let (put2Started, put2Cont) = AsyncStream<Void>.makeStream()
        let allowPut1 = DispatchSemaphore(value: 0)
        let allowPut2 = DispatchSemaphore(value: 0)
        defer {
            allowPut1.signal()
            allowPut2.signal()
        }
        final class PutCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.withLock {
                    value += 1
                    return value
                }
            }
        }
        let putCounter = PutCounter()
        fix.server.setOnRequest { route in
            guard route == "PUT /api/works/vol-superseded-409/progress" else { return }
            let n = putCounter.next()
            if n == 1 {
                put1Cont.yield()
                _ = allowPut1.wait(timeout: .now() + 5)
            } else if n == 2 {
                put2Cont.yield()
                _ = allowPut2.wait(timeout: .now() + 5)
            }
        }

        let flushTask = Task { await fix.env.syncPendingProgress() }
        var iter1 = put1Started.makeAsyncIterator()
        _ = await iter1.next()

        // While en@3 PUT is in flight with stale generation, bump generation via a newer saveProgress
        // after recording srv-raw-198 known; en@4 awaits pendingRowSends before calling PUT #2.
        try fix.env.progressStore.recordServerPositionKnown(
            volumeID: volume.id,
            sourceID: fix.source.id,
            editionKey: "raw",
            saveID: "srv-raw-198",
            seqFloor: 0
        )
        fix.env.saveProgress(
            fix.turn(volume, edition: "en", to: 4, isBook: true),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )

        // Release en@3's stale 409 reply now that generation has moved past it.
        allowPut1.signal()
        await flushTask.value

        #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)

        var iter2 = put2Started.makeAsyncIterator()
        _ = await iter2.next()
        allowPut2.signal()
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()
        #expect(fix.server.storedPosition(slug: "vol-superseded-409", edition: "en")?.slot == 4)
    }

    @Test("Finishing a drifted edition across an edition switch is not ignored when another edition later hands off")
    func testDriftedLastPageSwitchAndOtherEditionHandoffStillFinishesFirstEdition() async throws {
        // Ensures an earlier finish turn in one edition still resends and lands when a later own finish lands in another edition.
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-seed220-cross-fin", comicEditions: ["raw", "en"])

        fix.server.hold(slug: "vol-seed220-cross-fin", edition: "en", slot: 102, updated: localTime.addingTimeInterval(-10), save: "srv-en-102")
        let reader = try await fix.openReader(volume, edition: "raw", at: 0)

        reader.sceneLeftForeground()
        fix.server.hold(slug: "vol-seed220-cross-fin", edition: "raw", slot: 104, updated: localTime.addingTimeInterval(5), save: "srv-raw-104")
        reader.sceneReturnedToForeground()
        while let check = reader.serverCheck { await check.value }
        #expect(reader.offer?.editionKey == "raw")
        #expect(reader.offer?.pageIndex == 104)
        reader.markOfferDrawn()

        // Drift onto raw last page under the offer, switch to en, then immediately hand off en.
        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 199, isCompleted: true), began: 0)
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 199, isCompleted: true))
        fix.env.completeVolumeForHandoff(
            volume: volume,
            editionKey: "en",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )
        reader.close()
        while let check = reader.serverCheck { await check.value }
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(fix.server.storedPosition(slug: "vol-seed220-cross-fin", edition: "en")?.isCompleted == true)
        #expect(fix.server.storedPosition(slug: "vol-seed220-cross-fin", edition: "raw")?.isCompleted == true)
        #expect(fix.server.storedPosition(slug: "vol-seed220-cross-fin", edition: "raw")?.slot == 199)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Same-edition later own save must still ignore an older seq in that same edition.
        let sameEditionSave = try #require(
            fix.server.hold(slug: "vol-seed220-cross-fin", edition: "raw", slot: 50, updated: Date().addingTimeInterval(2), save: "raw-own-50")
        )
        let seqLater = try fix.env.progressStore.nextSaveSequence(volumeID: volume.id)
        try fix.env.progressStore.recordOwnSaveConfirmed(
            volumeID: volume.id,
            sourceID: fix.source.id,
            editionKey: "raw",
            saveID: sameEditionSave,
            seq: seqLater
        )
        let staleSeq = seqLater - 1
        let sameEditionCtx = try fix.env.progressStore.fetchRefusalContext(
            volumeID: volume.id,
            saveSeq: staleSeq,
            excludingSaveID: "older-raw-finish",
            editionKey: "raw"
        )
        #expect(sameEditionCtx.laterOwn.contains(sameEditionSave))
        #expect(!sameEditionCtx.isNewest)
    }

    @Test("Superseded open-reader PUT returning 409 delivers the active offer when the latest turn still lacks it")
    func testSupersededLiveReaderPutReturning409DeliversGenuineOfferToOpenReader() async throws {
        // Prevents a newer turn cancelling an in-flight PUT from dropping a genuine open-reader conflict offer before close.
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-superseded-live-409", comicEditions: [], bookEditions: ["raw", "en"])

        fix.server.hold(slug: "vol-superseded-live-409", edition: "en", slot: 1, updated: localTime, save: "srv-en-1")
        let initial = try await fix.openReader(volume, edition: "en", at: 1, isBook: true)
        initial.close()

        let reader = try await fix.openReader(volume, edition: "en", at: 1, isBook: true)
        fix.server.hold(
            slug: "vol-superseded-live-409",
            edition: "raw",
            slot: 198,
            updated: localTime.addingTimeInterval(5),
            isCompleted: true,
            save: "srv-raw-198"
        )

        // Hold en@2 unsent first so syncPendingProgress runs PUT #1 via pendingRowSends while the reader is open.
        fix.server.setPreFlightErrors(["PUT /api/works/vol-superseded-live-409/progress": .notConnectedToInternet])
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 2, isBook: true))
        await fix.env.waitForPendingProgressSyncs()
        fix.server.setPreFlightErrors([:])

        let (put1Started, put1Cont) = AsyncStream<Void>.makeStream()
        let allowPut1 = DispatchSemaphore(value: 0)
        defer {
            allowPut1.signal()
        }
        final class PutCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.withLock {
                    value += 1
                    return value
                }
            }
        }
        let putCounter = PutCounter()
        fix.server.setOnRequest { route in
            guard route == "PUT /api/works/vol-superseded-live-409/progress" else { return }
            if putCounter.next() == 1 {
                put1Cont.yield()
                _ = allowPut1.wait(timeout: .now() + 5)
            }
        }

        let flushTask = Task { await fix.env.syncPendingProgress() }
        var iter1 = put1Started.makeAsyncIterator()
        _ = await iter1.next()

        // Turn to en@3 (bumping progressSyncGeneration while still missing srv-raw-198), then let PUT #1 reply 409.
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 3, isBook: true))
        allowPut1.signal()
        await flushTask.value
        fix.server.setOnRequest { _ in }
        await fix.env.waitForPendingProgressSyncs()
        await fix.env.syncPendingProgress()

        #expect(reader.offer?.editionKey == "raw")
        #expect(reader.offer?.isCompleted == true)
        #expect(reader.offer?.pageIndex == 198)
        #expect(fix.server.puts.count == 1)

        reader.markOfferDrawn()
        // Re-delivering the identical active offer must preserve hasDrawnCurrentOffer so close() accepts cleanly.
        let persistedOffer = try #require(
            try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).first
        )
        reader.handleLiveRefusal(offer: persistedOffer)

        reader.close()
        await fix.env.waitForPendingProgressSyncs()

        #expect(fix.server.puts.count == 1)
        #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
        let settledRaw = try #require(
            try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw")
        )
        #expect(settledRaw.isCompleted == true)
        #expect(settledRaw.pageIndex == 198)
    }

    @Test("deliverCheckedOffer re-checks server when opening moves to last page and returns from background before an unfinished on-screen offer arrives")
    func testDeliverCheckedOfferReChecksServerOnMovedLastPageReturnFromBackground() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-deliver-none-recheck", comicEditions: ["raw"])

        // Server holds an unfinished position on the last page (page 199, isCompleted: false).
        fix.server.hold(
            slug: "vol-deliver-none-recheck",
            edition: "raw",
            slot: 199,
            updated: localTime,
            isCompleted: false,
            save: "srv-raw-199"
        )

        let (getStarted, getCont) = AsyncStream<Void>.makeStream()
        let allowGet = DispatchSemaphore(value: 0)
        defer { allowGet.signal() }
        fix.server.setOnRequest { route in
            guard route == "GET /api/works/vol-deliver-none-recheck/progress" else { return }
            getCont.yield()
            _ = allowGet.wait(timeout: .now() + 5)
        }

        let session = fix.env.makeReaderSession(volume: volume, editionKey: "raw")
        let reader = ReaderProgressSession(
            environment: fix.env,
            session: session,
            isShowing: { $0.editionKey == "raw" && $0.pageIndex == 199 }
        )
        reader.open()

        let prepTask = Task {
            try await fix.env.prepareTaiyakuReader(
                for: volume,
                currentEditions: session.editions,
                explicitEditionKey: session.explicitEditionKey,
                explicitPage: session.explicitPage,
                preferredMediaKind: session.preferredMediaKind
            )
        }
        var getIter = getStarted.makeAsyncIterator()
        _ = await getIter.next()

        // While .opening, move onto the last page (199F), background, and return to foreground before opened(with:).
        reader.readerMoved(to: fix.turn(volume, edition: "raw", to: 199, isCompleted: true))
        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()

        fix.server.setOnRequest { _ in }
        allowGet.signal()
        let prepared = try await prepTask.value
        reader.opened(with: prepared)

        while let check = reader.serverCheck {
            await check.value
        }
        await fix.env.waitForPendingProgressSyncs()

        #expect(!reader.isUnreadHold)
        #expect(reader.offer == nil)
        #expect(fix.server.storedPosition(slug: "vol-deliver-none-recheck", edition: "raw")?.isCompleted == true)
        #expect(fix.server.puts.last?.status == 204)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)

        reader.close()
    }

    @Test("Unhydrated opening session with nil currentEditionKey ignores background 409 for a specific edition")
    func testUnhydratedOpeningSessionIgnoresBackground409ForSpecificEdition() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let hydratedVolume = try fix.addVolume("vol-unhydrated-409", comicEditions: ["raw", "en"])

        fix.server.setPreFlightErrors(["PUT /api/works/vol-unhydrated-409/progress": .notConnectedToInternet])
        fix.env.saveProgress(
            fix.turn(hydratedVolume, edition: "en", to: 4),
            sourceID: fix.source.id,
            seriesID: hydratedVolume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()
        fix.server.setPreFlightErrors([:])
        fix.server.hold(
            slug: "vol-unhydrated-409",
            edition: "en",
            slot: 60,
            updated: localTime.addingTimeInterval(5),
            save: "srv-en-60"
        )

        let (putStarted, putCont) = AsyncStream<Void>.makeStream()
        let allowPut = DispatchSemaphore(value: 0)
        defer { allowPut.signal() }
        fix.server.setOnRequest { route in
            guard route == "PUT /api/works/vol-unhydrated-409/progress" else { return }
            putCont.yield()
            _ = allowPut.wait(timeout: .now() + 5)
        }

        let flushTask = Task { await fix.env.syncPendingProgress() }
        var putIter = putStarted.makeAsyncIterator()
        _ = await putIter.next()

        // Open a session on an unhydrated volume (no editions known yet -> currentEditionKey == nil) while PUT is in flight.
        let unhydratedVolume = Volume(
            id: hydratedVolume.id,
            sourceID: hydratedVolume.sourceID,
            seriesID: hydratedVolume.seriesID,
            title: hydratedVolume.title,
            mediaKind: .comic,
            editions: []
        )
        let session = fix.env.makeReaderSession(volume: unhydratedVolume)
        let reader = ReaderProgressSession(environment: fix.env, session: session)
        #expect(reader.currentEditionKey == nil)
        reader.open()

        fix.server.setOnRequest { _ in }
        allowPut.signal()
        await flushTask.value

        #expect(reader.offer == nil)
        let persisted = try #require(try fix.env.progressStore.fetchPendingOffers(volumeID: hydratedVolume.id).first)
        #expect(persisted.refusedEditionKey == "en")
        #expect(persisted.offeredSaveID == "srv-en-60")

        reader.close()
    }
}
