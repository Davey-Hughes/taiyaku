import Foundation
import Testing
@testable import AppUI
import CoreModels
import Storage
import TaiyakuAPI

@Suite("Checked position save anchor, epoch, and hold regression tests", .serialized)
@MainActor
struct ProgressSyncTestsTask1Fixes {
    private let localTime = Date(timeIntervalSince1970: 1_797_000_000.6)

    @MainActor
    private final class Fixture {
        let server: ProgressServerStub
        let database: DatabaseManager
        let defaults: EphemeralUserDefaults
        let env: AppEnvironment
        let source: Source

        init(checkedSaves: Bool = true) async throws {
            self.server = ProgressServerStub(checkedSaves: checkedSaves)
            self.database = try DatabaseManager.inMemory()
            self.defaults = EphemeralUserDefaults(prefix: "taiyaku.t1fix")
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

        func relaunch() async throws -> AppEnvironment {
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
            return next
        }

        func addVolume(
            _ slug: String,
            edition key: String = "raw",
            otherComics: [String] = ["en"],
            pageCount: Int = 200
        ) throws -> Volume {
            let id = TaiyakuClient.volumeID(sourceID: source.id, slug: slug)
            func makeEdition(_ key: String, isDefault: Bool) -> Edition {
                Edition(
                    id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: key),
                    key: key,
                    label: key,
                    pageCount: pageCount,
                    isDefault: isDefault,
                    mediaKind: .comic,
                    volumeID: id
                )
            }
            let editions = [makeEdition(key, isDefault: true)]
                + otherComics.map { makeEdition($0, isDefault: false) }
            let series = Series(id: "home:series:\(slug)", sourceID: source.id, title: slug, volumeCount: 1, unreadCount: 1)
            let volume = Volume(
                id: id,
                sourceID: source.id,
                seriesID: series.id,
                title: slug,
                mediaKind: .comic,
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
            isCompleted: Bool = false
        ) -> ReadingProgress {
            ReadingProgress(
                volumeID: volume.id,
                editionKey: edition,
                pageIndex: page,
                totalPages: totalPages,
                isCompleted: isCompleted,
                updatedAt: Date()
            )
        }

        func openReader(
            _ volume: Volume,
            edition: String = "raw",
            at page: Int? = nil,
            isShowing: @escaping @MainActor (ReadingProgress) -> Bool = { _ in false }
        ) async throws -> ReaderProgressSession {
            let session = env.makeReaderSession(volume: volume, editionKey: edition)
            let reader = ReaderProgressSession(environment: env, session: session, isShowing: isShowing)
            reader.open()
            let prepared = try await env.prepareTaiyakuReader(
                for: volume,
                currentEditions: session.editions,
                explicitEditionKey: session.explicitEditionKey,
                preferredMediaKind: session.preferredMediaKind
            )
            let shownPage = page ?? prepared.resolvedPageIndex
            let shownEdition = prepared.resolvedEditionKey ?? edition
            reader.show(turn(volume, edition: shownEdition, to: shownPage))
            reader.opened(with: prepared)
            await env.waitForPendingProgressSyncs()
            return reader
        }

        func cleanup() {
            defaults.cleanup()
        }
    }

    // MARK: - Fallback slot anchor recomputation

    @Test("Offline anchored comic syncs cleanly via fallback slot without 404 data loss when server repacks chapter")
    func testOfflineAnchoredComicFallbackSlotAvoids404DataLossOnRepack() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-repack", otherComics: [], pageCount: 20)
        fix.server.setRejectStalePutAnchor(true)

        let initialSidecar = """
        {
          "taiyaku": 1,
          "work": { "title": "Work", "reading": "rtl" },
          "editions": {
            "raw": {
              "label": "Raw",
              "members": [{ "path": "ch2.cbz", "sha256": "ch2-old", "pages": 20 }],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": []
        }
        """
        fix.server.setCustomSidecar(initialSidecar, forSlug: "vol-repack")
        // Warm workDetailCache and persisted taiyaku_edition_layouts before going offline.
        _ = try await fix.env.fetchTaiyakuWorkDetailThrowing(for: volume)

        fix.server.setPreFlightErrors(["PUT /api/works/vol-repack/progress": .notConnectedToInternet])
        fix.env.saveProgress(
            fix.turn(volume, to: 5, totalPages: 20),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()

        let queued = try #require(
            try fix.env.progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: "raw")
        )
        #expect(queued.metadata.anchor == MemberPageAnchor(sha256: "ch2-old", nth: 0, page: 5, half: nil))

        // Server repacks chapter 2 with a new digest, then device reconnects with warm workDetailCache.
        let repackedSidecar = """
        {
          "taiyaku": 1,
          "work": { "title": "Work", "reading": "rtl" },
          "editions": {
            "raw": {
              "label": "Raw",
              "members": [{ "path": "ch2.cbz", "sha256": "ch2-new", "pages": 20 }],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": []
        }
        """
        fix.server.setCustomSidecar(repackedSidecar, forSlug: "vol-repack")
        fix.server.setPreFlightErrors([:])

        await fix.env.syncPendingProgress()

        #expect(fix.server.puts.contains { $0.status == 204 && $0.body.at?.sha256 == "ch2-new" })
        #expect(fix.server.storedPosition(slug: "vol-repack", edition: "raw")?.slot == 5)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Cold relaunch path: capture anchor from persisted taiyaku_edition_layouts, then sync on relaunch.
        let coldFix = try await Fixture()
        defer { coldFix.cleanup() }
        let coldVolume = try coldFix.addVolume("vol-repack-cold", otherComics: [], pageCount: 20)
        coldFix.server.setRejectStalePutAnchor(true)
        coldFix.server.setCustomSidecar(initialSidecar, forSlug: "vol-repack-cold")
        _ = try await coldFix.env.fetchTaiyakuWorkDetailThrowing(for: coldVolume)

        let offlineEnv = try await coldFix.relaunch()
        coldFix.server.setPreFlightErrors(["PUT /api/works/vol-repack-cold/progress": .notConnectedToInternet])
        offlineEnv.saveProgress(
            coldFix.turn(coldVolume, to: 5, totalPages: 20),
            sourceID: coldFix.source.id,
            seriesID: coldVolume.seriesID,
            debounceSync: false
        )
        await offlineEnv.waitForPendingProgressSyncs()

        let coldQueued = try #require(
            try offlineEnv.progressStore.fetchUnsyncedStoredProgress(volumeID: coldVolume.id, editionKey: "raw")
        )
        #expect(coldQueued.metadata.anchor == MemberPageAnchor(sha256: "ch2-old", nth: 0, page: 5, half: nil))

        coldFix.server.setCustomSidecar(repackedSidecar, forSlug: "vol-repack-cold")
        coldFix.server.setPreFlightErrors([:])
        let relaunchedEnv = try await coldFix.relaunch()
        await relaunchedEnv.syncPendingProgress()

        #expect(coldFix.server.puts.contains { $0.status == 204 && $0.body.at?.sha256 == "ch2-new" })
        #expect(coldFix.server.storedPosition(slug: "vol-repack-cold", edition: "raw")?.slot == 5)
        #expect(try relaunchedEnv.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    // MARK: - Known-save isOwn preservation & observation seqFloor

    @Test("Opening another edition preserves own confirmed save isOwn=1 and laterOwn refusal protection")
    func testRecordOpenedServerPositionsPreservesOwnIsOwnFlag() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-own-open")

        // Device previously confirmed raw at slot 10 (seq 1).
        let firstReader = try await fix.openReader(volume, edition: "raw", at: 0)
        firstReader.readerMoved(to: fix.turn(volume, edition: "raw", to: 10))
        await fix.env.waitForPendingProgressSyncs()
        firstReader.close()
        let rawOwnSave = try #require(fix.server.storedPosition(slug: "vol-own-open", edition: "raw")?.save)

        // Another device writes en at slot 40; phone opens en (`remotePositions` includes both en and raw's own save).
        fix.server.hold(slug: "vol-own-open", edition: "en", slot: 40, updated: localTime, save: "en-other")
        let secondReader = try await fix.openReader(volume, edition: "en", at: 40)
        secondReader.close()

        // Existing raw confirmed save must keep isOwn = 1 and its original seq (found as laterOwn for seq 0).
        let ctx = try fix.env.progressStore.fetchRefusalContext(
            volumeID: volume.id,
            saveSeq: 0,
            excludingSaveID: "older-turn"
        )
        #expect(ctx.laterOwn.contains(rawOwnSave))
    }

    @Test("Drawing a stale 409 offer after a newer unconfirmed_own save preserves the newer unconfirmed_own save")
    func testDrawingStaleOfferDoesNotDeleteNewerUnconfirmedOwn() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-draw-seq")

        // Initial settled state in en.
        fix.server.hold(slug: "vol-draw-seq", edition: "en", slot: 5, updated: localTime, save: "en-base")
        let reader = try await fix.openReader(volume, edition: "en", at: 5)

        // Another device advances en to slot 20 while our turn en 6 is paused at the server.
        fix.server.hold(slug: "vol-draw-seq", edition: "en", slot: 20, updated: localTime.addingTimeInterval(10), save: "en-other")
        let (putStarted, putStartedCont) = AsyncStream<Void>.makeStream()
        let allow409Reply = DispatchSemaphore(value: 0)
        defer { allow409Reply.signal() }
        fix.server.setOnRequest { route in
            guard route == "PUT /api/works/vol-draw-seq/progress" else { return }
            putStartedCont.yield()
            _ = allow409Reply.wait(timeout: .now() + 5)
        }
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 6))
        var iter = putStarted.makeAsyncIterator()
        _ = await iter.next()
        allow409Reply.signal()
        fix.server.setOnRequest { _ in }
        await fix.env.waitForPendingProgressSyncs()

        // Record a newer unconfirmed own save (seq > offer's observation seqFloor) before drawing the active offer.
        let newerSeq = try fix.env.progressStore.nextSaveSequence(volumeID: volume.id)
        try fix.env.progressStore.recordOwnSaveSent(
            volumeID: volume.id,
            sourceID: fix.source.id,
            editionKey: "en",
            saveID: "en-newer-unconfirmed",
            seq: newerSeq
        )

        // Now render the offer -> recordOfferDrawn runs with the offer's observation seqFloor (< newerSeq).
        reader.markOfferDrawn()
        let knew = try fix.env.progressStore.buildTurnKnew(volumeID: volume.id)
        #expect(knew["en"]?.contains("en-other") == true)
        #expect(knew["en"]?.contains("en-newer-unconfirmed") == true)
        reader.close()
    }

    @Test("acceptOnScreen preserves a newer unconfirmed_own save sent while the older PUT was in flight")
    func testAcceptOnScreenPreservesNewerInFlightUnconfirmedOwn() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-onscreen-seq")

        let reader = try await fix.openReader(volume, edition: "en", at: 0)
        // Server gets another device's save at page 11 before our turn 11 hits the server.
        fix.server.hold(slug: "vol-onscreen-seq", edition: "en", slot: 11, updated: localTime, save: "en-srv-11")

        let (putStarted, putStartedCont) = AsyncStream<Void>.makeStream()
        let allowPutReply = DispatchSemaphore(value: 0)
        defer { allowPutReply.signal() }
        fix.server.setOnRequest { route in
            guard route == "PUT /api/works/vol-onscreen-seq/progress" else { return }
            putStartedCont.yield()
            _ = allowPutReply.wait(timeout: .now() + 5)
        }

        // Turn 11 starts PUT (gets 409 because en-srv-11 is unknown, and page 11 is on screen -> acceptOnScreen).
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 11))
        var iter = putStarted.makeAsyncIterator()
        _ = await iter.next()

        // While turn 11's PUT is in flight, a newer unconfirmed_own save at a higher seq is recorded.
        let newerSeq = try fix.env.progressStore.nextSaveSequence(volumeID: volume.id)
        try fix.env.progressStore.recordOwnSaveSent(
            volumeID: volume.id,
            sourceID: fix.source.id,
            editionKey: "en",
            saveID: "en-in-flight-newer",
            seq: newerSeq
        )

        fix.server.setOnRequest { _ in }
        allowPutReply.signal()
        await fix.env.waitForPendingProgressSyncs()

        let knew = try fix.env.progressStore.buildTurnKnew(volumeID: volume.id)
        #expect(knew["en"]?.contains("en-srv-11") == true)
        #expect(knew["en"]?.contains("en-in-flight-newer") == true)
        reader.close()
    }

    // MARK: - Source session epoch guard across credential/URL change and deleteSource

    @Test("In-flight PUT 204 and 409 from previous account on same URL are dropped on credential swap")
    func testInFlightPut204And409DroppedOnCredentialSwap() async throws {
        // Case A: in-flight 204 must not clear Account B's needsSync or write Account A's saveID.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-cred-204")

            fix.env.saveProgress(fix.turn(volume, to: 10), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()

            fix.server.setPreFlightErrors(["PUT /api/works/vol-cred-204/progress": .notConnectedToInternet])
            fix.env.saveProgress(fix.turn(volume, to: 12), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()
            fix.server.setPreFlightErrors([:])

            let (putStarted, putStartedCont) = AsyncStream<Void>.makeStream()
            let allowPutReply = DispatchSemaphore(value: 0)
            defer { allowPutReply.signal() }
            fix.server.setOnRequest { route in
                guard route == "PUT /api/works/vol-cred-204/progress" else { return }
                putStartedCont.yield()
                _ = allowPutReply.wait(timeout: .now() + 5)
            }

            let syncTask = Task { await fix.env.syncPendingProgress(for: fix.source.id) }
            var iter = putStarted.makeAsyncIterator()
            _ = await iter.next()

            // Switch from Account A to Account B on the exact same baseURL before Account A's 204 arrives.
            _ = try await fix.env.saveSource(
                existingID: fix.source.id,
                kind: .taiyaku,
                name: fix.source.name,
                baseURL: fix.source.baseURL,
                sourceCredentials: .basic(username: "bob", password: "pwB"),
                replaceCredentials: true
            )
            let accountBSaveID = try #require(
                try fix.env.progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: "raw")?.metadata.saveID
            )

            fix.server.setOnRequest { _ in }
            allowPutReply.signal()
            await syncTask.value
            await fix.env.waitForPendingProgressSyncs()

            let after = try #require(
                try fix.env.progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: "raw")
            )
            #expect(after.needsSync == true)
            #expect(after.metadata.saveID == accountBSaveID)
            #expect(try fix.env.progressStore.buildTurnKnew(volumeID: volume.id).isEmpty)
        }

        // Case B: in-flight 409 must not persist Account A's offer or drop Account B's row.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-cred-409")

            fix.server.hold(slug: "vol-cred-409", edition: "raw", slot: 80, updated: localTime, save: "account-a-80")
            fix.server.setPreFlightErrors(["PUT /api/works/vol-cred-409/progress": .notConnectedToInternet])
            fix.env.saveProgress(fix.turn(volume, to: 15), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()
            fix.server.setPreFlightErrors([:])

            let (putStarted, putStartedCont) = AsyncStream<Void>.makeStream()
            let allowPutReply = DispatchSemaphore(value: 0)
            defer { allowPutReply.signal() }
            fix.server.setOnRequest { route in
                guard route == "PUT /api/works/vol-cred-409/progress" else { return }
                putStartedCont.yield()
                _ = allowPutReply.wait(timeout: .now() + 5)
            }

            let syncTask = Task { await fix.env.syncPendingProgress(for: fix.source.id) }
            var iter = putStarted.makeAsyncIterator()
            _ = await iter.next()

            _ = try await fix.env.saveSource(
                existingID: fix.source.id,
                kind: .taiyaku,
                name: fix.source.name,
                baseURL: fix.source.baseURL,
                sourceCredentials: .basic(username: "bob", password: "pwB"),
                replaceCredentials: true
            )

            fix.server.setOnRequest { _ in }
            allowPutReply.signal()
            await syncTask.value
            await fix.env.waitForPendingProgressSyncs()

            #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
            #expect(try fix.env.progressStore.buildTurnKnew(volumeID: volume.id).isEmpty)
            #expect(try fix.env.progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: "raw")?.needsSync == true)
        }
    }

    @Test("In-flight prepareTaiyakuReader and readServerPosition drop Account A data on credential swap")
    func testInFlightReaderPrepareAndCheckDroppedOnCredentialSwap() async throws {
        // 1. prepareTaiyakuReader
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-prep-epoch")
            fix.server.hold(slug: "vol-prep-epoch", edition: "raw", slot: 77, updated: localTime, save: "a-77")

            let (getStarted, getStartedCont) = AsyncStream<Void>.makeStream()
            let allowGetReply = DispatchSemaphore(value: 0)
            defer { allowGetReply.signal() }
            fix.server.setOnRequest { route in
                guard route == "GET /api/works/vol-prep-epoch/progress" else { return }
                getStartedCont.yield()
                _ = allowGetReply.wait(timeout: .now() + 5)
            }

            let prepTask = Task {
                try await fix.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
            }
            var iter = getStarted.makeAsyncIterator()
            _ = await iter.next()

            _ = try await fix.env.saveSource(
                existingID: fix.source.id,
                kind: .taiyaku,
                name: fix.source.name,
                baseURL: fix.source.baseURL,
                sourceCredentials: .basic(username: "bob", password: "pwB"),
                replaceCredentials: true
            )

            fix.server.setOnRequest { _ in }
            allowGetReply.signal()

            await #expect(throws: CancellationError.self) {
                _ = try await prepTask.value
            }
            #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id).isEmpty)
            #expect(try fix.env.progressStore.fetchEditionLayout(volumeID: volume.id, editionKey: "raw") == nil)
        }

        // 2. readServerPosition (foreground checkServer)
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-check-epoch")
            let reader = try await fix.openReader(volume, edition: "raw", at: 0)

            fix.server.hold(slug: "vol-check-epoch", edition: "raw", slot: 140, updated: localTime, save: "a-140")
            let (checkStarted, checkStartedCont) = AsyncStream<Void>.makeStream()
            let allowCheckReply = DispatchSemaphore(value: 0)
            defer { allowCheckReply.signal() }
            fix.server.setOnRequest { route in
                guard route == "GET /api/works/vol-check-epoch/progress" else { return }
                checkStartedCont.yield()
                _ = allowCheckReply.wait(timeout: .now() + 5)
            }

            reader.sceneLeftForeground()
            reader.sceneReturnedToForeground()
            var iter = checkStarted.makeAsyncIterator()
            _ = await iter.next()

            _ = try await fix.env.saveSource(
                existingID: fix.source.id,
                kind: .taiyaku,
                name: fix.source.name,
                baseURL: fix.source.baseURL,
                sourceCredentials: .basic(username: "bob", password: "pwB"),
                replaceCredentials: true
            )

            fix.server.setOnRequest { _ in }
            allowCheckReply.signal()
            if let checkTask = reader.serverCheck {
                await checkTask.value
            }

            #expect(reader.offer == nil)
            #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
            reader.close()
        }
    }

    @Test("In-flight PUT and prepareTaiyakuReader after deleteSource do not write orphan rows")
    func testInFlightPutAfterDeleteSourceDoesNotWriteOrphans() async throws {
        // 1. In-flight PUT
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-del-inflight")

            fix.server.hold(slug: "vol-del-inflight", edition: "raw", slot: 90, updated: localTime, save: "srv-90")
            fix.server.setPreFlightErrors(["PUT /api/works/vol-del-inflight/progress": .notConnectedToInternet])
            fix.env.saveProgress(fix.turn(volume, to: 15), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()
            fix.server.setPreFlightErrors([:])

            let (putStarted, putStartedCont) = AsyncStream<Void>.makeStream()
            let allowPutReply = DispatchSemaphore(value: 0)
            defer { allowPutReply.signal() }
            fix.server.setOnRequest { route in
                guard route == "PUT /api/works/vol-del-inflight/progress" else { return }
                putStartedCont.yield()
                _ = allowPutReply.wait(timeout: .now() + 5)
            }

            let syncTask = Task { await fix.env.syncPendingProgress(for: fix.source.id) }
            var iter = putStarted.makeAsyncIterator()
            _ = await iter.next()

            try fix.env.deleteSource(fix.source)

            fix.server.setOnRequest { _ in }
            allowPutReply.signal()
            await syncTask.value
            await fix.env.waitForPendingProgressSyncs()

            #expect(try fix.env.progressStore.buildTurnKnew(volumeID: volume.id).isEmpty)
            #expect(try fix.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
            #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id).isEmpty)
        }

        // 2. In-flight prepareTaiyakuReader must not write orphan edition layouts after deleteSource.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-del-prep")
            fix.server.hold(slug: "vol-del-prep", edition: "raw", slot: 45, updated: localTime, save: "srv-45")

            let (getStarted, getStartedCont) = AsyncStream<Void>.makeStream()
            let allowGetReply = DispatchSemaphore(value: 0)
            defer { allowGetReply.signal() }
            fix.server.setOnRequest { route in
                guard route == "GET /api/works/vol-del-prep/progress" else { return }
                getStartedCont.yield()
                _ = allowGetReply.wait(timeout: .now() + 5)
            }

            let prepTask = Task {
                try await fix.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
            }
            var iter = getStarted.makeAsyncIterator()
            _ = await iter.next()

            try fix.env.deleteSource(fix.source)

            fix.server.setOnRequest { _ in }
            allowGetReply.signal()
            await #expect(throws: CancellationError.self) {
                _ = try await prepTask.value
            }
            #expect(try fix.env.progressStore.fetchEditionLayout(volumeID: volume.id, editionKey: "raw") == nil)
            #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id).isEmpty)
        }
    }

    @Test("Credential swap and deleteSource clear unshownPositions for matching source volumes and keep other sources intact")
    func testCredentialSwapAndDeleteSourceClearUnshownPositions() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-unshown-cleanup")
        let otherSource = Source(
            id: "other",
            kind: .taiyaku,
            name: "Other",
            baseURL: URL(string: "https://other.invalid")!
        )
        try fix.env.catalogStore.upsertSources([otherSource])
        fix.env.reloadFromStore()

        // Seed an unshown server position for `volume` plus an unrelated source key in UserDefaults.
        fix.server.hold(slug: "vol-unshown-cleanup", edition: "raw", slot: 65, updated: localTime, save: "srv-65")
        _ = try await fix.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        let foreignKey = "other:work:keep\0raw"
        let customVolumeID = "custom-vol-cleanup"
        let customSeries = Series(id: "home:series:custom", sourceID: fix.source.id, title: "custom", volumeCount: 1, unreadCount: 1)
        let customEdition = Edition(
            id: "custom-ed",
            key: "raw",
            label: "raw",
            pageCount: 20,
            isDefault: true,
            mediaKind: .comic,
            volumeID: customVolumeID
        )
        let customVolume = Volume(
            id: customVolumeID,
            sourceID: fix.source.id,
            seriesID: customSeries.id,
            title: "custom",
            mediaKind: .comic,
            editions: [customEdition]
        )
        try fix.env.catalogStore.upsertCatalog(
            sourceID: fix.source.id,
            series: [customSeries],
            volumes: [customVolume],
            editions: [customEdition],
            pruneMissing: false
        )
        fix.defaults.defaults.set(
            ["\(volume.id)\0raw", "home:vol:opds-1\0default", "\(customVolumeID)\0raw", foreignKey],
            forKey: AppEnvironment.unshownPositionsDefaultsKey
        )
        let envWithSeededDefaults = try await fix.relaunch()
        let beforeKeys = Set(fix.defaults.defaults.stringArray(forKey: AppEnvironment.unshownPositionsDefaultsKey) ?? [])
        #expect(beforeKeys.contains("\(volume.id)\0raw"))
        #expect(beforeKeys.contains("home:vol:opds-1\0default"))
        #expect(beforeKeys.contains("\(customVolumeID)\0raw"))
        #expect(beforeKeys.contains(foreignKey))

        _ = try await envWithSeededDefaults.saveSource(
            existingID: fix.source.id,
            kind: .taiyaku,
            name: fix.source.name,
            baseURL: fix.source.baseURL,
            sourceCredentials: .basic(username: "bob", password: "pwB"),
            replaceCredentials: true
        )
        let afterSwap = Set(fix.defaults.defaults.stringArray(forKey: AppEnvironment.unshownPositionsDefaultsKey) ?? [])
        #expect(afterSwap == [foreignKey])

        // Re-seed before deleteSource to confirm catalog-backed non-prefixed volume IDs clear before catalog deletion.
        fix.defaults.defaults.set(
            ["\(volume.id)\0raw", "home:vol:opds-1\0default", "\(customVolumeID)\0raw", foreignKey],
            forKey: AppEnvironment.unshownPositionsDefaultsKey
        )
        let envBeforeDelete = try await fix.relaunch()
        try envBeforeDelete.deleteSource(fix.source)
        let afterDelete = Set(fix.defaults.defaults.stringArray(forKey: AppEnvironment.unshownPositionsDefaultsKey) ?? [])
        #expect(afterDelete == [foreignKey])
    }

    @Test("runPendingProgressSync reloads store when a later row adopts after a same-URL credential swap")
    func testRunPendingProgressSyncReloadsAfterMidPassCredentialSwap() async throws {
        let fix = try await Fixture(checkedSaves: false)
        defer { fix.cleanup() }
        let volA = try fix.addVolume("vol-midpass-a")
        let volB = try fix.addVolume("vol-midpass-b")

        // Seed two offline unsynced rows in deterministic order (volA first, volB second).
        try fix.env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: volA.id,
                editionKey: "raw",
                pageIndex: 5,
                totalPages: 200,
                isCompleted: false,
                updatedAt: localTime.addingTimeInterval(-30)
            ),
            needsSync: true
        )
        try fix.env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: volB.id,
                editionKey: "raw",
                pageIndex: 5,
                totalPages: 200,
                isCompleted: false,
                updatedAt: localTime.addingTimeInterval(-10)
            ),
            needsSync: true
        )
        fix.server.hold(slug: "vol-midpass-b", edition: "raw", slot: 50, updated: localTime.addingTimeInterval(60), save: nil)

        let (getAStarted, getACont) = AsyncStream<Void>.makeStream()
        let allowGetA = DispatchSemaphore(value: 0)
        defer { allowGetA.signal() }
        fix.server.setOnRequest { route in
            guard route == "GET /api/works/vol-midpass-a/progress" else { return }
            getACont.yield()
            _ = allowGetA.wait(timeout: .now() + 5)
        }

        let syncTask = Task { await fix.env.syncPendingProgress(for: fix.source.id) }
        var iter = getAStarted.makeAsyncIterator()
        _ = await iter.next()

        // Same-URL credential edit bumps sessionEpoch between volA and volB.
        _ = try await fix.env.saveSource(
            existingID: fix.source.id,
            kind: .taiyaku,
            name: fix.source.name,
            baseURL: fix.source.baseURL,
            sourceCredentials: .basic(username: "bob", password: "pwB"),
            replaceCredentials: true
        )
        #expect(fix.env.continueReading.first(where: { $0.id == volB.id })?.progress?.pageIndex == 5)

        fix.server.setOnRequest { _ in }
        allowGetA.signal()
        await syncTask.value

        #expect(fix.env.continueReading.first(where: { $0.id == volB.id })?.progress?.pageIndex == 50)
    }

    // MARK: - Active progressHolds & 503 retry after mayHaveArrived

    @Test("syncPendingProgress respects active progressHolds across opening, offering, closing, and unread phases")
    func testSyncPendingProgressRespectsActiveProgressHolds() async throws {
        // 1. .opening with pre-existing offline finish (knew: nil) must not overwrite server's unknown place.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-hold-open")
            fix.server.hold(slug: "vol-hold-open", edition: "raw", slot: 120, updated: localTime, save: "w-srv")
            fix.server.setPreFlightErrors(["PUT /api/works/vol-hold-open/progress": .notConnectedToInternet])
            fix.env.saveProgress(fix.turn(volume, to: 199, isCompleted: true), sourceID: fix.source.id, seriesID: volume.seriesID, debounceSync: false)
            await fix.env.waitForPendingProgressSyncs()
            fix.server.setPreFlightErrors([:])

            let reader = ReaderProgressSession(environment: fix.env, session: fix.env.makeReaderSession(volume: volume))
            reader.open()
            await fix.env.syncPendingProgress()

            #expect(fix.server.puts.isEmpty)
            #expect(fix.server.storedPosition(slug: "vol-hold-open", edition: "raw")?.slot == 120)
            reader.close()
        }

        // 2. .unread (foreground check in flight) with unattempted finish must not flush before checkServer answers.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-hold-unread")
            let reader = try await fix.openReader(volume, edition: "raw", at: 0)

            fix.server.hold(slug: "vol-hold-unread", edition: "raw", slot: 130, updated: localTime, save: "w-130")
            fix.server.setFailing(["GET /api/works/vol-hold-unread/progress"])
            reader.sceneLeftForeground()
            reader.sceneReturnedToForeground()
            if let check = reader.serverCheck {
                await check.value
            }
            // Reader is in .unread with hold active. Turn to last page (unattempted finish, knew: nil).
            reader.readerMoved(to: fix.turn(volume, to: 199, isCompleted: true))

            fix.server.setFailing([])
            await fix.env.syncPendingProgress()

            #expect(fix.server.puts.isEmpty)
            #expect(fix.server.storedPosition(slug: "vol-hold-unread", edition: "raw")?.slot == 130)
            reader.close()
        }

        // 3. .closing (activeReaderSession returns nil while hold is still held) must not flush held turn.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-hold-closing")
            let reader = try await fix.openReader(volume, edition: "raw", at: 0)
            reader.sceneLeftForeground()
            fix.server.hold(slug: "vol-hold-closing", edition: "raw", slot: 140, updated: localTime, save: "w-140")

            let (checkStarted, checkStartedCont) = AsyncStream<Void>.makeStream()
            let allowCheckReply = DispatchSemaphore(value: 0)
            defer { allowCheckReply.signal() }
            fix.server.setOnRequest { route in
                guard route == "GET /api/works/vol-hold-closing/progress" else { return }
                checkStartedCont.yield()
                _ = allowCheckReply.wait(timeout: .now() + 5)
            }

            reader.sceneReturnedToForeground()
            var iter = checkStarted.makeAsyncIterator()
            _ = await iter.next()
            reader.readerMoved(to: fix.turn(volume, to: 199, isCompleted: true))
            reader.close()

            // Gate is now .closing: activeReaderSession is nil, yet progressHolds is active.
            await fix.env.syncPendingProgress()
            #expect(fix.server.puts.isEmpty)
            #expect(fix.server.storedPosition(slug: "vol-hold-closing", edition: "raw")?.slot == 140)

            fix.server.setOnRequest { _ in }
            allowCheckReply.signal()
            if let check = reader.serverCheck {
                await check.value
            }
            await fix.env.waitForPendingProgressSyncs()
        }

        // 4. Debounced unattempted finish scheduled right before sceneLeftForeground (.unread) does not send knew: nil over hold.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-debounced-unread-finish")
            let reader = try await fix.openReader(volume, edition: "raw", at: 198)

            fix.server.hold(slug: "vol-debounced-unread-finish", edition: "raw", slot: 150, updated: localTime, save: "w-150")
            reader.readerMoved(to: fix.turn(volume, to: 199, isCompleted: true))
            reader.sceneLeftForeground()
            await fix.env.waitForPendingProgressSyncs()

            #expect(fix.server.puts.isEmpty)
            #expect(fix.server.storedPosition(slug: "vol-debounced-unread-finish", edition: "raw")?.slot == 150)
            reader.close()
        }

        // 5. .unread with an active checkServer in flight must not flush non-finish held turn concurrently.
        do {
            let fix = try await Fixture()
            defer { fix.cleanup() }
            let volume = try fix.addVolume("vol-hold-unread-check")
            let reader = try await fix.openReader(volume, edition: "raw", at: 0)
            reader.sceneLeftForeground()
            fix.server.hold(slug: "vol-hold-unread-check", edition: "raw", slot: 160, updated: localTime, save: "w-160")

            let (checkStarted, checkStartedCont) = AsyncStream<Void>.makeStream()
            let allowCheckReply = DispatchSemaphore(value: 0)
            defer { allowCheckReply.signal() }
            fix.server.setOnRequest { route in
                guard route == "GET /api/works/vol-hold-unread-check/progress" else { return }
                checkStartedCont.yield()
                _ = allowCheckReply.wait(timeout: .now() + 5)
            }

            reader.sceneReturnedToForeground()
            var iter = checkStarted.makeAsyncIterator()
            _ = await iter.next()
            reader.readerMoved(to: fix.turn(volume, to: 12))

            await fix.env.syncPendingProgress()
            #expect(fix.server.puts.isEmpty)
            #expect(fix.server.storedPosition(slug: "vol-hold-unread-check", edition: "raw")?.slot == 160)

            fix.server.setOnRequest { _ in }
            allowCheckReply.signal()
            if let check = reader.serverCheck {
                await check.value
            }
            reader.close()
        }
    }

    @Test("503 or notConnectedToInternet retry after networkConnectionLost preserves saveID in unconfirmed_own")
    func testRetryAfterMayHaveArrivedDoesNotWithdrawSaveIDOn503OrOffline() async throws {
        let fix = try await Fixture()
        defer { fix.cleanup() }
        let volume = try fix.addVolume("vol-503-unconfirmed")
        let reader = try await fix.openReader(volume, edition: "en", at: 0)

        // Attempt 1: non-finish turn lands on server, then loses connection.
        fix.server.setUnanswered(["PUT /api/works/vol-503-unconfirmed/progress"], by: .failure(.networkConnectionLost))
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 7))
        await fix.env.waitForPendingProgressSyncs()

        let landedSaveID = try #require(fix.server.storedPosition(slug: "vol-503-unconfirmed", edition: "en")?.save)
        #expect(try fix.env.progressStore.buildTurnKnew(volumeID: volume.id)["en"]?.contains(landedSaveID) == true)

        // Attempt 2: retry hits HTTP 503 (definite-unsent). saveID must remain in unconfirmed_own.
        fix.server.setUnanswered([])
        fix.server.setFailing(["PUT /api/works/vol-503-unconfirmed/progress"])
        await fix.env.syncPendingProgress()
        #expect(try fix.env.progressStore.buildTurnKnew(volumeID: volume.id)["en"]?.contains(landedSaveID) == true)

        // Attempt 3: retry hits .notConnectedToInternet (pre-flight). saveID must still remain in unconfirmed_own.
        fix.server.setFailing([])
        fix.server.setPreFlightErrors(["PUT /api/works/vol-503-unconfirmed/progress": .notConnectedToInternet])
        await fix.env.syncPendingProgress()
        #expect(try fix.env.progressStore.buildTurnKnew(volumeID: volume.id)["en"]?.contains(landedSaveID) == true)

        // Next turn after reconnect carries landedSaveID in knew and succeeds with 204 (no bogus 409 self-offer).
        fix.server.setPreFlightErrors([:])
        reader.readerMoved(to: fix.turn(volume, edition: "en", to: 9))
        await fix.env.waitForPendingProgressSyncs()

        let lastPut = try #require(fix.server.puts.last)
        #expect(lastPut.status == 204)
        #expect(lastPut.body.knew?["en"]?.contains(landedSaveID) == true)
        #expect(reader.offer == nil)
        reader.close()
    }
}
