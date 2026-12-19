import Foundation
import Testing
@testable import AppUI
import CoreModels
@testable import ReaderEngine
import Storage
import TaiyakuAPI

private struct SeededPRNG {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }

    mutating func pick<T>(_ values: [T]) -> T {
        values[below(values.count)]
    }
}

@MainActor
private final class ProbeHarness {
    let server: ProgressServerStub
    let database: DatabaseManager
    let suiteName: String
    let userDefaults: UserDefaults
    private(set) var env: AppEnvironment
    let source: Source

    init(clockOffset: TimeInterval = 0) async throws {
        self.server = ProgressServerStub(checkedSaves: true)
        if clockOffset != 0 {
            self.server.setClock { Date().addingTimeInterval(clockOffset) }
        }
        self.database = try DatabaseManager.inMemory()
        self.suiteName = "taiyaku.probe.\(UUID().uuidString)"
        self.userDefaults = try #require(UserDefaults(suiteName: suiteName))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        self.env = AppEnvironment(
            database: database,
            userDefaults: userDefaults,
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
    }

    func relaunch() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let next = AppEnvironment(
            database: database,
            userDefaults: userDefaults,
            urlSession: URLSession(configuration: config),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await next.storedPathRewrite?.value
        try next.catalogStore.upsertSources([source])
        next.reloadFromStore()
        self.env = next
    }

    func cleanup() {
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    func addMultiEditionVolume(
        slug: String = "vol-1",
        isBook: Bool,
        pageCount: Int = 200
    ) throws -> Volume {
        if isBook {
            let bookSidecar = """
            {
              "taiyaku": 1,
              "work": { "title": "Work", "reading": "ltr" },
              "editions": {
                "raw": {
                  "label": "Raw",
                  "members": [{ "path": "raw.epub", "sha256": "book-raw", "pages": 200 }],
                  "spreads": [],
                  "book": true
                },
                "en": {
                  "label": "English",
                  "members": [{ "path": "en.epub", "sha256": "book-en", "pages": 200 }],
                  "spreads": [],
                  "book": true
                }
              },
              "hub": "raw",
              "alignments": []
            }
            """
            server.setCustomSidecar(bookSidecar, forSlug: slug)
        }
        let mediaKind: MediaKind = isBook ? .epub : .comic
        let id = TaiyakuClient.volumeID(sourceID: source.id, slug: slug)
        let raw = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: "raw"),
            key: "raw",
            label: "Raw",
            pageCount: pageCount,
            isDefault: true,
            mediaKind: mediaKind,
            volumeID: id
        )
        let en = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: "en"),
            key: "en",
            label: "English",
            pageCount: pageCount,
            isDefault: false,
            mediaKind: mediaKind,
            volumeID: id
        )
        let series = Series(id: "home:series:\(slug)", sourceID: source.id, title: slug, volumeCount: 1, unreadCount: 1)
        let volume = Volume(
            id: id,
            sourceID: source.id,
            seriesID: series.id,
            title: slug,
            mediaKind: mediaKind,
            editions: [raw, en]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: [raw, en],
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
        edition: String = "raw",
        at page: Int? = nil,
        isBook: Bool = false,
        isShowing: @escaping @MainActor (ReadingProgress) -> Bool = { _ in false }
    ) async throws -> ReaderProgressSession {
        let session = env.makeReaderSession(volume: volume, editionKey: edition, preferredMediaKind: isBook ? .epub : .comic)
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
        reader.show(turn(volume, edition: shownEdition, to: shownPage, isBook: isBook))
        reader.opened(with: prepared)
        await env.waitForPendingProgressSyncs()
        return reader
    }
}

@Suite("Checked position save gap checklist", .serialized)
@MainActor
struct CheckedPositionSaveGapChecklistTests {
    @Test("Waiting turn after relaunch is refused even with a newer local timestamp than server")
    func testWaitingTurnAfterRelaunchRefusedDespiteNewerLocalClock() async throws {
        let harness = try await ProbeHarness(clockOffset: -120)
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: false)
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: Date().addingTimeInterval(-300), save: "w1")
        let initial = try await harness.openReader(volume, at: 10)
        initial.close()

        // Turn offline; local timestamp is now, server clock is 120s behind.
        harness.server.setPreFlightErrors(["PUT /api/works/vol-1/progress": .notConnectedToInternet])
        harness.env.saveProgress(harness.turn(volume, to: 15), sourceID: harness.source.id, seriesID: volume.seriesID, debounceSync: false)
        await harness.env.waitForPendingProgressSyncs()

        // Another device saves page 120 with a timestamp earlier than the phone's local clock.
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 120, updated: Date().addingTimeInterval(-120), save: "w2")
        harness.server.setPreFlightErrors([:])

        try await harness.relaunch()
        await harness.env.syncPendingProgress()

        #expect(harness.server.puts.last?.status == 409)
        #expect(harness.server.storedPosition(slug: "vol-1", edition: "raw")?.slot == 120)
        #expect(try harness.env.progressStore.fetchPendingOffers(volumeID: volume.id).first?.offeredPosition.pageIndex == 120)
    }

    @Test("Waiting turn at app exit succeeds over an unanswered earlier own save stamped later by the server")
    func testWaitingTurnOverUnansweredEarlierOwnSaveAfterRelaunch() async throws {
        let harness = try await ProbeHarness(clockOffset: 120)
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: false)
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: Date().addingTimeInterval(-300), save: "w1")
        let reader = try await harness.openReader(volume, at: 10)

        // First turn arrives at server (stamped +120s ahead) but its answer is lost.
        harness.server.setUnanswered(["PUT /api/works/vol-1/progress"], by: .failure(.networkConnectionLost))
        reader.readerMoved(to: harness.turn(volume, to: 11))
        await harness.env.waitForPendingProgressSyncs()
        let firstSaveID = try #require(harness.server.storedPosition(slug: "vol-1", edition: "raw")?.save)
        #expect(harness.server.storedPosition(slug: "vol-1", edition: "raw")?.slot == 11)

        // Second turn happens offline before app exit; its turnKnew includes unconfirmed firstSaveID.
        harness.server.setUnanswered([])
        harness.server.setPreFlightErrors(["PUT /api/works/vol-1/progress": .notConnectedToInternet])
        reader.readerMoved(to: harness.turn(volume, to: 18))
        reader.close()
        await harness.env.waitForPendingProgressSyncs()

        // Cold relaunch and reconnect: waiting turn lands with 204 despite server's +120s timestamp on page 11.
        harness.server.setPreFlightErrors([:])
        try await harness.relaunch()
        await harness.env.syncPendingProgress()

        #expect(harness.server.puts.last?.status == 204)
        #expect(harness.server.puts.last?.body.knew?["raw"]?.contains(firstSaveID) == true)
        #expect(harness.server.storedPosition(slug: "vol-1", edition: "raw")?.slot == 18)
    }

    @Test("Another device stopping on a previously sent or settled page mints a new save id and triggers 409")
    func testOtherDeviceOnSamePageNumberTriggers409() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: false)

        // Phone sends page 40 without receiving the answer, then settles on page 40.
        harness.server.setUnanswered(["PUT /api/works/vol-1/progress"], by: .failure(.networkConnectionLost))
        let reader = try await harness.openReader(volume, at: 10)
        reader.readerMoved(to: harness.turn(volume, to: 40))
        await harness.env.waitForPendingProgressSyncs()
        harness.server.setUnanswered([])

        // Another device independently reads elsewhere and lands back on page 40 with a fresh save id.
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 40, updated: Date(), save: "other-device-40")

        reader.readerMoved(to: harness.turn(volume, to: 41))
        await harness.env.waitForPendingProgressSyncs()

        #expect(harness.server.puts.last?.status == 409)
        #expect(harness.server.storedPosition(slug: "vol-1", edition: "raw")?.save == "other-device-40")
        #expect(reader.offer?.pageIndex == 40)
        reader.close()
    }

    @Test("Another device saving during the round trip between GET and PUT is refused atomically by PUT")
    func testConcurrentWriteBetweenGetAndPutIsRefused() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: false)
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: Date().addingTimeInterval(-60), save: "w1")

        // Another device writes w2 immediately after GET /progress reads w1, before the phone sends PUT.
        let server = harness.server
        final class OnceGate: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func tryFire() -> Bool {
                lock.withLock {
                    guard !fired else { return false }
                    fired = true
                    return true
                }
            }
        }
        let once = OnceGate()
        server.setOnPositionsRead {
            guard once.tryFire() else { return }
            server.hold(slug: "vol-1", edition: "raw", slot: 135, updated: Date(), save: "w2-raced")
        }

        let reader = try await harness.openReader(volume, at: 10)
        reader.readerMoved(to: harness.turn(volume, to: 11))
        await harness.env.waitForPendingProgressSyncs()

        #expect(harness.server.puts.last?.status == 409)
        #expect(harness.server.storedPosition(slug: "vol-1", edition: "raw")?.save == "w2-raced")
        #expect(reader.offer?.pageIndex == 135)
        reader.close()
    }

    @Test("Waiting turn in one edition does not overwrite a finish made in another edition")
    func testWaitingTurnInRawDoesNotEclipseFinishInEn() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: false)
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: Date().addingTimeInterval(-60), save: "w1")
        let reader = try await harness.openReader(volume, at: 10)
        reader.close()

        harness.server.setPreFlightErrors(["PUT /api/works/vol-1/progress": .notConnectedToInternet])
        harness.env.saveProgress(harness.turn(volume, edition: "raw", to: 20), sourceID: harness.source.id, seriesID: volume.seriesID, debounceSync: false)
        await harness.env.waitForPendingProgressSyncs()

        // Another device finishes the "en" edition while the phone is offline.
        harness.server.hold(slug: "vol-1", edition: "en", slot: 199, updated: Date(), isCompleted: true, save: "en-fin")
        harness.server.setPreFlightErrors([:])
        await harness.env.syncPendingProgress()

        #expect(harness.server.puts.last?.status == 409)
        #expect(harness.server.storedPosition(slug: "vol-1", edition: "en")?.isCompleted == true)
        let persistedOffer = try #require(try harness.env.progressStore.fetchPendingOffers(volumeID: volume.id).first)
        #expect(persistedOffer.offeredPosition.editionKey == "en")
        #expect(persistedOffer.offeredPosition.isCompleted == true)
        #expect(ServerPositionOffer.title(for: persistedOffer.offeredPosition) == "Finished on another device. Go to the last page")
    }

    @Test("Another device reading elsewhere and returning to the settled page triggers 409 for a waiting turn")
    func testOtherDeviceReturningToSettledPageRefusesWaitingTurn() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: false)
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: Date().addingTimeInterval(-120), save: "w1")
        let reader = try await harness.openReader(volume, at: 10)
        reader.close()

        // Phone turns offline from 10 to 12.
        harness.server.setPreFlightErrors(["PUT /api/works/vol-1/progress": .notConnectedToInternet])
        harness.env.saveProgress(harness.turn(volume, to: 12), sourceID: harness.source.id, seriesID: volume.seriesID, debounceSync: false)
        await harness.env.waitForPendingProgressSyncs()

        // Another device moves to 50 and returns to 10, minting a new save id.
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 50, updated: Date().addingTimeInterval(-30), save: "w2")
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: Date(), save: "w3-returned")
        harness.server.setPreFlightErrors([:])
        await harness.env.syncPendingProgress()

        #expect(harness.server.puts.last?.status == 409)
        #expect(harness.server.storedPosition(slug: "vol-1", edition: "raw")?.save == "w3-returned")
        #expect(try harness.env.progressStore.fetchPendingOffers(volumeID: volume.id).first?.offeredPosition.pageIndex == 10)
    }

    @Test("Trailing scroll on a closed settled reader neither overwrites a finish nor leaks a hold")
    func testTrailingScrollAfterCloseOnSettledReaderIsIgnored() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: false)
        harness.server.hold(slug: "vol-1", edition: "raw", slot: 199, updated: Date(), isCompleted: true, save: "fin-1")

        let reader = try await harness.openReader(volume, edition: "raw", at: 0)
        reader.close()
        // A trailing scroll callback firing after close must neither overwrite the finish nor start a new hold.
        reader.readerMoved(to: harness.turn(volume, edition: "raw", to: 194), began: 0)
        reader.readerMoved(to: harness.turn(volume, edition: "en", to: 12), began: 0)
        await harness.env.waitForPendingProgressSyncs()

        #expect(harness.server.puts.isEmpty)
        #expect(harness.server.storedPosition(slug: "vol-1", edition: "raw")?.isCompleted == true)

        // Verify no hold was leaked by the closed reader's edition-mismatched callback.
        harness.env.saveProgress(
            harness.turn(volume, edition: "en", to: 77),
            sourceID: harness.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await harness.env.waitForPendingProgressSyncs()
        #expect(harness.server.puts.count == 1)
    }
}

@Suite("Checked position save randomized probe", .serialized)
@MainActor
struct CheckedPositionSaveProbeTests {
    private final class ProbeView {
        var page = 0
        var edition = "raw"
        var alive = true
        var isReady = false
    }

    static var sequencesPerCase: Int {
        if let raw = ProcessInfo.processInfo.environment["TAIYAKU_PROBE_COUNT"],
           let parsed = Int(raw), parsed > 0 {
            return parsed
        }
        return 100
    }

    private static func makeSequence(_ rng: inout SeededPRNG) -> [String] {
        let slots = ["150", "195F", "199F", "199", "198", "196", "0", "195F", "199F"]
        let initialChoices: [[String]] = [
            [], ["row10"], ["row10"], ["pend12"], ["pend194"], ["rowF"], ["pendF"], ["pend12en"],
        ]
        var tokens = rng.pick(initialChoices)
        if rng.below(2) == 0 {
            tokens.append("O" + rng.pick(slots))
        }
        var isOpen = false
        var needsAnswer = false
        let targetCount = 4 + rng.below(6)
        while tokens.count < targetCount + 2 {
            if !isOpen {
                tokens.append(rng.pick(["E", "E", "N", "N"]))
                isOpen = true
                needsAnswer = true
                if rng.below(5) > 0 {
                    tokens.append("P")
                    needsAnswer = false
                }
                continue
            }
            if needsAnswer, rng.below(2) == 0 {
                tokens.append("P")
                needsAnswer = false
                continue
            }
            let pages = ["-2", "-1", "-2", "-1", "-6", "120", "12"]
            switch rng.below(34) {
            case 0...3: tokens.append("T" + rng.pick(pages))
            case 4...5: tokens.append("D" + rng.pick(pages))
            case 6...9: tokens += ["L", "O" + rng.pick(slots), "R"]
            case 10: tokens += ["L", "R"]
            case 11: tokens.append(rng.pick(["L", "R"]))
            case 12...14: tokens.append("O" + rng.pick(slots))
            case 15...16: tokens.append("Oe" + rng.pick(slots))
            case 17...19: tokens.append("W")
            case 20: tokens.append("F")
            case 21: tokens.append("U")
            case 22: tokens.append("X")
            case 23: tokens.append("A")
            case 24...25:
                tokens.append("C")
                isOpen = false
                if rng.below(4) == 0 {
                    tokens += [rng.pick(["Z-2", "W", "H"]), "Z" + rng.pick(["-2", "-6", "-1"])]
                }
            case 26...27: tokens.append("V" + rng.pick(["-1", "120", "150"]))
            case 28:
                tokens.append("Y")
                needsAnswer = true
            case 29:
                tokens.append("K")
                isOpen = false
            case 30: tokens.append("S")
            case 31:
                tokens.append("H")
                isOpen = false
                needsAnswer = false
            case 32: tokens.append("M")
            default:
                tokens.append("W")
            }
        }
        if needsAnswer, rng.below(3) > 0 {
            tokens.append("P")
        }
        return tokens
    }

    private func runSequence(
        sequenceSeed: Int,
        isBook: Bool,
        clockOffset: TimeInterval,
        total: Int,
        tokens: [String]
    ) async throws -> (lostFinishes: [String], undoneClears: [String], staleHold: Bool, puts: Int, conflicts: Int) {
        let harness = try await ProbeHarness(clockOffset: clockOffset)
        defer { harness.cleanup() }
        let units = total == 0 ? (isBook ? 1000 : 200) : total
        let volume = try harness.addMultiEditionVolume(isBook: isBook, pageCount: total)
        let getRoute = "GET /api/works/vol-1/progress"
        let putRoute = "PUT /api/works/vol-1/progress"
        var offline = false
        var unanswered = false
        var view = ProbeView()
        var reader: ReaderProgressSession?
        var session: ReaderSession?
        var oldReaders: [ReaderProgressSession] = []
        var checkedOverwrites = 0
        var checkedWritePuts = 0
        var activeClearID: String?
        var lostFinishes: [String] = []
        var undoneClears: [String] = []
        // Tracks explicit user interactions since the other device last wrote each edition.
        var did: [String: Set<String>] = ["raw": [], "en": []]

        func pageIndex(_ raw: String) -> Int {
            raw.hasPrefix("-") ? max(0, units + Int(raw)!) : min(units - 1, Int(raw)!)
        }

        func share(_ page: Int) -> Double {
            units > 1 ? Double(page) / Double(units - 1) : 1.0
        }

        func block(_ page: Int) -> Int {
            isBook ? Int((share(page) * 199).rounded()) : page
        }

        func place(_ page: Int, _ edition: String, reported: Bool) -> ReadingProgress {
            let isLast = page >= units - 1
            return ReadingProgress(
                volumeID: volume.id,
                editionKey: edition,
                pageIndex: page,
                totalPages: reported ? units : total,
                isCompleted: reported && isLast,
                updatedAt: Date(),
                bookLocator: isBook ? BookLocator(chapterIndex: 7, chapterProgress: 0.5, bookProgress: share(page)) : nil
            )
        }

        func inspectOverwrites() {
            if let offer = reader?.offer {
                _ = offer
            }
            let all = harness.server.overwrites
            for overwrite in all[checkedOverwrites...] where !overwrite.newFinish {
                if overwrite.oldFinish, (did[overwrite.edition] ?? []).isEmpty {
                    lostFinishes.append(
                        "seed=\(sequenceSeed) same-edition \(overwrite.edition) \(overwrite.oldSlot)F->\(overwrite.newSlot) tokens=[\(tokens.joined(separator: " "))]"
                    )
                }
                if let eclipsed = overwrite.eclipsedOtherEditionFinish,
                   (did[eclipsed] ?? []).isEmpty,
                   (did[overwrite.edition] ?? []).isEmpty {
                    lostFinishes.append(
                        "seed=\(sequenceSeed) cross-edition \(eclipsed)F eclipsed by \(overwrite.edition) \(overwrite.newSlot) tokens=[\(tokens.joined(separator: " "))]"
                    )
                }
            }
            checkedOverwrites = all.count
            let writePuts = harness.server.writePuts
            for put in writePuts[checkedWritePuts...] {
                if let activeClearID, put.body.knewClear != .id(activeClearID) {
                    undoneClears.append(
                        "seed=\(sequenceSeed) wrote \(put.body.edition) slot=\(put.body.slot) with knewClear=\(put.body.knewClear) != \(activeClearID) tokens=[\(tokens.joined(separator: " "))]"
                    )
                } else if put.body.knewClear == .absent {
                    undoneClears.append(
                        "seed=\(sequenceSeed) wrote \(put.body.edition) slot=\(put.body.slot) with absent knewClear tokens=[\(tokens.joined(separator: " "))]"
                    )
                }
            }
            checkedWritePuts = writePuts.count
        }

        func quiet() async {
            for _ in 0..<2 {
                while let check = reader?.serverCheck { await check.value }
                for old in oldReaders {
                    while let check = old.serverCheck { await check.value }
                }
                await harness.env.waitForPendingProgressSyncs()
            }
            inspectOverwrites()
        }

        func openNewReader(landAtEnd: Bool) throws {
            if let active = reader {
                active.close()
                view.alive = false
                oldReaders.append(active)
            }
            let fresh = try harness.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true) ?? volume
            let nextSession = harness.env.makeReaderSession(
                volume: fresh,
                preferredMediaKind: isBook ? .epub : .comic,
                landAtEnd: landAtEnd
            )
            let nextView = ProbeView()
            nextView.page = landAtEnd ? units - 1 : min(nextSession.initialPage, units - 1)
            nextView.edition = nextSession.initialEditionKey ?? "raw"
            view = nextView
            session = nextSession
            reader = ReaderProgressSession(
                environment: harness.env,
                session: nextSession,
                isShowing: { [weak nextView] progress in
                    guard let nextView, nextView.alive, nextView.isReady, progress.editionKey == nextView.edition else {
                        return false
                    }
                    if isBook {
                        return min(39, block(nextView.page) / 5)
                            == min(39, Int(((progress.bookLocator?.bookProgress ?? 0) * 199).rounded()) / 5)
                    }
                    return nextView.page == progress.pageIndex
                }
            )
            reader?.open()
        }

        func seed(_ page: Int, finished: Bool, edition: String = "raw") throws {
            var progress = place(page, edition, reported: true)
            progress.isCompleted = finished
            progress.updatedAt = Date().addingTimeInterval(-600)
            let saveID = harness.server.hold(
                slug: "vol-1",
                edition: edition,
                slot: isBook ? block(page) : min(199, page),
                updated: Date().addingTimeInterval(-600 + clockOffset),
                isCompleted: finished
            )
            try harness.env.progressStore.saveProgress(progress, needsSync: false)
            if let saveID {
                try harness.env.progressStore.recordServerPositionKnown(
                    volumeID: volume.id,
                    sourceID: harness.source.id,
                    editionKey: edition,
                    saveID: saveID,
                    seqFloor: 0
                )
            }
        }

        func leaveWaiting(_ rawPage: String, edition: String = "raw") async throws {
            try seed(10, finished: false, edition: edition)
            harness.server.setFailing([getRoute, putRoute])
            let pendingReader = ReaderProgressSession(
                environment: harness.env,
                session: harness.env.makeReaderSession(volume: volume, editionKey: edition, preferredMediaKind: isBook ? .epub : .comic)
            )
            pendingReader.open()
            pendingReader.readerMoved(to: place(11, edition, reported: true))
            pendingReader.openedWithoutAnswer()
            pendingReader.readerMoved(to: place(pageIndex(rawPage), edition, reported: true))
            pendingReader.close()
            while let check = pendingReader.serverCheck { await check.value }
            await harness.env.waitForPendingProgressSyncs()
            harness.server.setFailing([])
        }

        for token in tokens {
            let rest = String(token.dropFirst())
            switch token {
            case "row10":
                try seed(10, finished: false)
            case "rowF":
                try seed(units - 1, finished: true)
            case "pend12":
                try await leaveWaiting("12")
            case "pend194":
                try await leaveWaiting("-6")
            case "pendF":
                try await leaveWaiting("-1")
            case "pend12en":
                try await leaveWaiting("12", edition: "en")
            case "E", "N":
                inspectOverwrites()
                try openNewReader(landAtEnd: token == "E")
            case "Y":
                reader?.open()
            case "P":
                guard let active = reader, let activeSession = session else { break }
                do {
                    let prepared = try await harness.env.prepareTaiyakuReader(
                        for: activeSession.volume,
                        currentEditions: activeSession.editions,
                        explicitEditionKey: activeSession.explicitEditionKey,
                        explicitPage: activeSession.explicitPage,
                        preferredMediaKind: activeSession.preferredMediaKind
                    )
                    if !active.hasMoved {
                        view.edition = prepared.resolvedEditionKey ?? "raw"
                        view.page = activeSession.landAtEnd ? units - 1 : min(prepared.resolvedPageIndex, units - 1)
                        var shown = place(view.page, view.edition, reported: false)
                        shown.totalPages = isBook ? (total == 0 ? 0 : total) : total
                        if total == 0 && isBook { shown.pageIndex = 0 }
                        active.show(shown)
                    }
                    active.opened(with: prepared)
                } catch {
                    active.openedWithoutAnswer()
                }
                view.isReady = true
                inspectOverwrites()
            case "L":
                reader?.sceneLeftForeground()
            case "R":
                reader?.sceneReturnedToForeground()
                inspectOverwrites()
            case "W":
                await quiet()
            case "F":
                offline.toggle()
                harness.server.setFailing(offline ? [getRoute, putRoute] : [])
            case "U":
                unanswered.toggle()
                harness.server.setUnanswered(unanswered ? [putRoute] : [])
            case "X":
                if let offer = reader?.offer {
                    reader?.markOfferDrawn()
                    did[offer.editionKey, default: []].insert("dismissed")
                    did[view.edition, default: []].insert("dismissed")
                }
                reader?.dismissOffer()
                inspectOverwrites()
            case "A":
                if let offer = reader?.offer {
                    reader?.markOfferDrawn()
                    did[offer.editionKey, default: []].insert("accepted")
                }
                if let accepted = reader?.acceptOffer() {
                    view.edition = accepted.editionKey
                    view.page = min(units - 1, accepted.pageIndex)
                }
                inspectOverwrites()
            case "C":
                inspectOverwrites()
                if let active = reader {
                    active.close()
                    view.alive = false
                    oldReaders.append(active)
                }
                reader = nil
            case "S":
                await harness.env.syncPendingProgress()
                inspectOverwrites()
            case "H":
                inspectOverwrites()
                if let active = reader {
                    active.close()
                    view.alive = false
                    oldReaders.append(active)
                }
                reader = nil
                await quiet()
                oldReaders.removeAll()
                try await harness.relaunch()
            case "M":
                await quiet()
                inspectOverwrites()
                harness.server.clear(slug: "vol-1")
                activeClearID = harness.server.cleared(slug: "vol-1")
                did = ["raw": [], "en": []]
            case "K":
                inspectOverwrites()
                harness.env.completeVolumeForHandoff(
                    volume: volume,
                    editionKey: view.edition,
                    mediaKind: isBook ? .epub : .comic,
                    totalPages: units,
                    finalChapterIndex: isBook ? 9 : nil
                )
                did[view.edition, default: []].insert("handoff")
                if let active = reader {
                    active.close()
                    view.alive = false
                    oldReaders.append(active)
                }
                reader = nil
            default:
                if token.hasPrefix("Z") {
                    inspectOverwrites()
                    oldReaders.last?.readerMoved(to: place(pageIndex(rest), view.edition, reported: true), began: 0)
                    inspectOverwrites()
                } else if token.hasPrefix("O") {
                    let isEn = rest.hasPrefix("e")
                    let rawSlot = isEn ? String(rest.dropFirst()) : rest
                    let edition = isEn ? "en" : "raw"
                    await quiet()
                    did[edition] = []
                    harness.server.hold(
                        slug: "vol-1",
                        edition: edition,
                        slot: Int(rawSlot.filter(\.isNumber))!,
                        updated: Date().addingTimeInterval(clockOffset),
                        isCompleted: rawSlot.hasSuffix("F")
                    )
                } else if let active = reader {
                    inspectOverwrites()
                    let nextPage = pageIndex(rest)
                    if token.hasPrefix("V") {
                        view.edition = view.edition == "raw" ? "en" : "raw"
                        view.page = nextPage
                        did[view.edition, default: []].insert("editionSwitch")
                        active.readerMoved(to: place(nextPage, view.edition, reported: true))
                    } else {
                        if active.offer != nil {
                            active.markOfferDrawn()
                        }
                        let same = view.page == nextPage
                        view.page = nextPage
                        if !same {
                            did[view.edition, default: []].insert(token.hasPrefix("D") ? "scrolled" : "turned")
                        }
                        active.readerMoved(
                            to: place(nextPage, view.edition, reported: true),
                            began: token.hasPrefix("D") ? 0 : ProcessInfo.processInfo.systemUptime
                        )
                    }
                    inspectOverwrites()
                }
            }
        }

        offline = false
        unanswered = false
        harness.server.setFailing([])
        harness.server.setUnanswered([])
        await quiet()
        if let active = reader {
            active.close()
            view.alive = false
            oldReaders.append(active)
        }
        reader = nil
        await quiet()
        await harness.env.syncPendingProgress()
        await quiet()

        // Verify no stale progress hold was left behind after closing the reader.
        let putsBefore = harness.server.puts.count
        harness.env.saveProgress(
            place(min(77, units - 1), "en", reported: true),
            sourceID: volume.sourceID,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await harness.env.waitForPendingProgressSyncs()
        let staleHold = harness.server.puts.count == putsBefore
        let allPuts = harness.server.puts
        let conflicts = allPuts.filter { $0.status == 409 }.count
        return (lostFinishes, undoneClears, staleHold, allPuts.count, conflicts)
    }

    @Test(
        "Checked saves lose zero finishes across randomized multi-device sequences at equal and disagreeing clocks",
        arguments: [false, true], [TimeInterval(0), 60, -60]
    )
    func testRandomizedMultiDeviceSequencesLoseZeroFinishes(
        isBook: Bool,
        serverClockOffset: TimeInterval
    ) async throws {
        let count = Self.sequencesPerCase
        let pageCounts = [200, 200, 200, 200, 0, 250, 150, 1000]
        var allLostFinishes: [String] = []
        var allUndoneClears: [String] = []
        var staleHoldSeeds: [Int] = []
        var totalPuts = 0
        var totalConflicts = 0

        for index in 0..<count {
            let seedBase: UInt64 = (isBook ? 1_000_000 : 0)
                + UInt64(Int(serverClockOffset + 120)) * 10_000
                + UInt64(index)
            var rng = SeededPRNG(state: seedBase &* 104_729 &+ 7)
            let total = rng.pick(pageCounts)
            let tokens = Self.makeSequence(&rng)
            let result = try await runSequence(
                sequenceSeed: index,
                isBook: isBook,
                clockOffset: serverClockOffset,
                total: total,
                tokens: tokens
            )
            allLostFinishes.append(contentsOf: result.lostFinishes)
            allUndoneClears.append(contentsOf: result.undoneClears)
            if result.staleHold {
                staleHoldSeeds.append(index)
            }
            totalPuts += result.puts
            totalConflicts += result.conflicts
        }

        if ProcessInfo.processInfo.environment["TAIYAKU_PROBE_SUMMARY"] == "1" {
            let kind = isBook ? "book" : "comic"
            print("PROBE_SUMMARY kind=\(kind) clockOffset=\(Int(serverClockOffset))s sequences=\(count) puts=\(totalPuts) conflicts409=\(totalConflicts) lostFinishes=\(allLostFinishes.count) undoneClears=\(allUndoneClears.count) staleHolds=\(staleHoldSeeds.count)")
        }

        #expect(
            allLostFinishes.isEmpty,
            "Lost \(allLostFinishes.count) finishes for isBook=\(isBook) offset=\(serverClockOffset): \(allLostFinishes.prefix(3).joined(separator: "; "))"
        )
        #expect(
            allUndoneClears.isEmpty,
            "Undid \(allUndoneClears.count) clears for isBook=\(isBook) offset=\(serverClockOffset): \(allUndoneClears.prefix(3).joined(separator: "; "))"
        )
        #expect(
            staleHoldSeeds.isEmpty,
            "Left stale hold on seeds \(staleHoldSeeds.prefix(5)) for isBook=\(isBook) offset=\(serverClockOffset)"
        )
    }
}

@Suite("Live taiyaku serve checked position saves", .serialized)
@MainActor
struct LiveServerCheckedSaveTests {
    @Test(
        "End-to-end checked position saves against live taiyaku serve",
        .enabled(if: ProcessInfo.processInfo.environment["TAIYAKU_LIVE_SERVER_URL"] != nil)
    )
    func testLiveServerCheckedSaves() async throws {
        let envVars = ProcessInfo.processInfo.environment
        let baseURL = try #require(envVars["TAIYAKU_LIVE_SERVER_URL"].flatMap(URL.init(string:)))
        let username = envVars["TAIYAKU_LIVE_SERVER_USER"] ?? "tester"
        let password = try #require(envVars["TAIYAKU_LIVE_SERVER_KEY"])
        let creds = TaiyakuCredentials.basic(username: username, password: password)

        let database = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.live.\(UUID().uuidString)"
        let userDefaults = try #require(UserDefaults(suiteName: suiteName))
        let env = AppEnvironment(
            database: database,
            userDefaults: userDefaults,
            urlSession: .shared,
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await env.storedPathRewrite?.value
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let source = try await env.saveSource(
            existingID: nil,
            kind: .taiyaku,
            name: "Live",
            baseURL: baseURL,
            sourceCredentials: .basic(username: username, password: password)
        )

        // Independent client representing a second device (web browser tab) on the same account.
        let webClient = TaiyakuClient(baseURL: baseURL, credentials: creds, session: .shared)

        // Discover the live library works and seed iOS catalog.
        let comicSlug = envVars["TAIYAKU_LIVE_COMIC_SLUG"] ?? "live-comic-demo-v01"
        let bookSlug = envVars["TAIYAKU_LIVE_BOOK_SLUG"] ?? "live-book-raw"
        let comicDetail = try await webClient.fetchWorkDetail(slug: comicSlug)
        let bookDetail = try await webClient.fetchWorkDetail(slug: bookSlug)
        let comicID = TaiyakuClient.volumeID(sourceID: source.id, slug: comicSlug)
        let bookID = TaiyakuClient.volumeID(sourceID: source.id, slug: bookSlug)
        let comicKeys = comicDetail.editions.keys.sorted()
        #expect(comicKeys.count >= 2)
        let edA = comicKeys[0]
        let edB = comicKeys[1]
        let comicEdA = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: comicSlug, key: edA),
            key: edA,
            label: edA,
            pageCount: comicDetail.editions[edA]?.totalPages ?? 20,
            isDefault: true,
            mediaKind: .comic,
            volumeID: comicID
        )
        let comicEdB = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: comicSlug, key: edB),
            key: edB,
            label: edB,
            pageCount: comicDetail.editions[edB]?.totalPages ?? 20,
            isDefault: false,
            mediaKind: .comic,
            volumeID: comicID
        )
        let bookEditionKey = try #require(bookDetail.editions.keys.first)
        let bookTotalPages = max(1, bookDetail.editions[bookEditionKey]?.totalPages ?? 100)
        let bookEd = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: bookSlug, key: bookEditionKey),
            key: bookEditionKey,
            label: bookEditionKey,
            pageCount: bookTotalPages,
            isDefault: true,
            mediaKind: .epub,
            volumeID: bookID
        )
        let comicVolume = Volume(
            id: comicID,
            sourceID: source.id,
            seriesID: "live:series:comic",
            title: "Live Comic Demo",
            mediaKind: .comic,
            editions: [comicEdA, comicEdB]
        )
        let bookVolume = Volume(
            id: bookID,
            sourceID: source.id,
            seriesID: "live:series:book",
            title: "Live Book Raw",
            mediaKind: .epub,
            editions: [bookEd]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [
                Series(id: "live:series:comic", sourceID: source.id, title: "Comic", volumeCount: 1, unreadCount: 1),
                Series(id: "live:series:book", sourceID: source.id, title: "Book", volumeCount: 1, unreadCount: 1),
            ],
            volumes: [comicVolume, bookVolume],
            editions: [comicEdA, comicEdB, bookEd],
            pruneMissing: false
        )
        env.reloadFromStore()

        // Helper: POST /api/library/marks as web tab to mark a work unread by numeric ID.
        @discardableResult
        func markUnreadOnWeb(slug: String) async throws -> String {
            let authHeader = "Basic \(Data("\(username):\(password)".utf8).base64EncodedString())"
            var gridReq = URLRequest(url: baseURL.appendingPathComponent("api/library/series"))
            gridReq.setValue(authHeader, forHTTPHeaderField: "Authorization")
            let (gridData, gridResp) = try await URLSession.shared.data(for: gridReq)
            #expect((gridResp as? HTTPURLResponse)?.statusCode == 200)
            struct GridResp: Decodable {
                struct SeriesItem: Decodable { let id: Int }
                struct WorkItem: Decodable { let id: Int; let slug: String }
                let series: [SeriesItem]?
                let standalone: [WorkItem]?
            }
            struct SeriesDetailResp: Decodable {
                struct WorkItem: Decodable { let id: Int; let slug: String }
                let works: [WorkItem]
            }
            let grid = try JSONDecoder().decode(GridResp.self, from: gridData)
            var numericID = grid.standalone?.first(where: { $0.slug == slug })?.id
            if numericID == nil {
                for s in grid.series ?? [] {
                    var sReq = URLRequest(url: baseURL.appendingPathComponent("api/library/series/\(s.id)"))
                    sReq.setValue(authHeader, forHTTPHeaderField: "Authorization")
                    let (sData, sResp) = try await URLSession.shared.data(for: sReq)
                    guard (sResp as? HTTPURLResponse)?.statusCode == 200 else { continue }
                    let detail = try JSONDecoder().decode(SeriesDetailResp.self, from: sData)
                    if let match = detail.works.first(where: { $0.slug == slug }) {
                        numericID = match.id
                        break
                    }
                }
            }
            let workID = try #require(numericID)
            var markReq = URLRequest(url: baseURL.appendingPathComponent("api/library/marks"))
            markReq.httpMethod = "POST"
            markReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            markReq.setValue(authHeader, forHTTPHeaderField: "Authorization")
            markReq.httpBody = try JSONSerialization.data(withJSONObject: [
                "action": "unread",
                "works": [workID],
                "series": [],
            ])
            let (_, markResp) = try await URLSession.shared.data(for: markReq)
            let httpMark = try #require(markResp as? HTTPURLResponse)
            #expect(httpMark.statusCode == 204)
            return try #require(httpMark.value(forHTTPHeaderField: "Taiyaku-Clear"))
        }

        // 1. Comic conflict: web advances -> iOS turns -> 409 -> Accept sends 0 PUTs -> Dismiss sends 204 with knew.
        let comicSession = env.makeReaderSession(volume: comicVolume, editionKey: edA)
        let comicReader = ReaderProgressSession(environment: env, session: comicSession)
        comicReader.open()
        let comicPrep = try await env.prepareTaiyakuReader(for: comicVolume, currentEditions: comicVolume.editions, explicitEditionKey: edA)
        comicReader.show(ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 0, totalPages: 20, isCompleted: false, updatedAt: Date()))
        comicReader.opened(with: comicPrep)
        comicReader.readerMoved(to: ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 3, totalPages: 20, isCompleted: false, updatedAt: Date()))
        await env.waitForPendingProgressSyncs()

        let afterFirstTurn = try await webClient.fetchPositions(work: comicSlug)
        let iosFirstSave = try #require(afterFirstTurn.first(where: { $0.edition == edA })?.save)
        #expect(afterFirstTurn.first(where: { $0.edition == edA })?.slot == 3)

        // Web saves page 12 knowing iosFirstSave.
        let webRes1 = try await webClient.putProgress(
            work: comicSlug,
            edition: edA,
            pageIndex: 12,
            isCompleted: false,
            detail: comicDetail,
            save: "web-c1",
            knew: [edA: [iosFirstSave]]
        )
        #expect(webRes1 == .saved)

        // iOS turns to page 4 -> live taiyaku serve returns 409 -> offer "Continue from page 13".
        comicReader.readerMoved(to: ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 4, totalPages: 20, isCompleted: false, updatedAt: Date()))
        await env.waitForPendingProgressSyncs()
        let offeredComic = try #require(comicReader.offer)
        #expect(offeredComic.pageIndex == 12)
        #expect(ServerPositionOffer.title(for: offeredComic) == "Continue from page 13")

        // Accepting sends 0 PUTs: server still holds web-c1 at slot 12.
        comicReader.markOfferDrawn()
        let acceptedComic = comicReader.acceptOffer()
        #expect(acceptedComic?.pageIndex == 12)
        await env.waitForPendingProgressSyncs()
        #expect(try await webClient.fetchPositions(work: comicSlug).first(where: { $0.edition == edA })?.save == "web-c1")

        // Web saves page 15 -> iOS turns to 13 -> 409 -> Dismiss sends PUT carrying web-c2 in knew -> 204!
        #expect(try await webClient.putProgress(
            work: comicSlug,
            edition: edA,
            pageIndex: 15,
            isCompleted: false,
            detail: comicDetail,
            save: "web-c2",
            knew: [edA: ["web-c1"]]
        ) == .saved)
        comicReader.readerMoved(to: ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 13, totalPages: 20, isCompleted: false, updatedAt: Date()))
        await env.waitForPendingProgressSyncs()
        #expect(comicReader.offer?.pageIndex == 15)
        comicReader.markOfferDrawn()
        comicReader.dismissOffer()
        await env.waitForPendingProgressSyncs()
        #expect(try await webClient.fetchPositions(work: comicSlug).first(where: { $0.edition == edA })?.slot == 13)

        // 2. Cross-edition finish: web finishes edB -> iOS on edA gets 409 -> "Finished on another device. Go to the last page".
        try await Task.sleep(for: .milliseconds(1100))
        #expect(try await webClient.putProgress(
            work: comicSlug,
            edition: edB,
            pageIndex: 19,
            isCompleted: true,
            detail: comicDetail,
            save: "web-en-fin",
            knew: nil
        ) == .saved)
        comicReader.readerMoved(to: ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 14, totalPages: 20, isCompleted: false, updatedAt: Date()))
        await env.waitForPendingProgressSyncs()
        let finishOffer = try #require(comicReader.offer)
        #expect(finishOffer.editionKey == edB)
        #expect(finishOffer.isCompleted == true)
        #expect(ServerPositionOffer.title(for: finishOffer) == "Finished on another device. Go to the last page")
        comicReader.markOfferDrawn()
        _ = comicReader.acceptOffer()
        await env.waitForPendingProgressSyncs()
        #expect(try await webClient.fetchPositions(work: comicSlug).first?.save == "web-en-fin")
        comicReader.close()

        // 3. Book conflict on live-book-raw: iOS saves -> web advances -> iOS turns -> 409 -> Dismiss -> 204.
        let bookSession = env.makeReaderSession(volume: bookVolume, editionKey: bookEditionKey, preferredMediaKind: .epub)
        let bookReader = ReaderProgressSession(environment: env, session: bookSession)
        bookReader.open()
        let bookPrep = try await env.prepareTaiyakuReader(for: bookVolume, currentEditions: bookVolume.editions, explicitEditionKey: bookEditionKey, preferredMediaKind: .epub)
        bookReader.show(ReadingProgress(volumeID: bookID, editionKey: bookEditionKey, pageIndex: 0, totalPages: bookTotalPages, isCompleted: false, updatedAt: Date(), bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0)))
        bookReader.opened(with: bookPrep)
        let bLoc1 = BookLocator(chapterIndex: 1, chapterProgress: 0.2, bookProgress: 0.15)
        bookReader.readerMoved(to: ReadingProgress(volumeID: bookID, editionKey: bookEditionKey, pageIndex: Int((0.15 * Double(bookTotalPages - 1)).rounded()), totalPages: bookTotalPages, isCompleted: false, updatedAt: Date(), bookLocator: bLoc1))
        await env.waitForPendingProgressSyncs()
        let iosBookSave = try #require(try await webClient.fetchPositions(work: bookSlug).first(where: { $0.edition == bookEditionKey })?.save)

        #expect(try await webClient.putProgress(
            work: bookSlug,
            edition: bookEditionKey,
            pageIndex: Int((0.65 * Double(bookTotalPages - 1)).rounded()),
            isCompleted: false,
            detail: bookDetail,
            bookProgress: 0.65,
            save: "web-b1",
            knew: [bookEditionKey: [iosBookSave]]
        ) == .saved)
        let bLoc2 = BookLocator(chapterIndex: 1, chapterProgress: 0.4, bookProgress: 0.20)
        bookReader.readerMoved(to: ReadingProgress(volumeID: bookID, editionKey: bookEditionKey, pageIndex: Int((0.20 * Double(bookTotalPages - 1)).rounded()), totalPages: bookTotalPages, isCompleted: false, updatedAt: Date(), bookLocator: bLoc2))
        await env.waitForPendingProgressSyncs()
        let offeredBook = try #require(bookReader.offer)
        #expect(ServerPositionOffer.title(for: offeredBook).hasPrefix("Continue from "))
        bookReader.markOfferDrawn()
        bookReader.dismissOffer()
        await env.waitForPendingProgressSyncs()
        #expect(try await webClient.fetchPositions(work: bookSlug).first(where: { $0.edition == bookEditionKey })?.save != "web-b1")
        bookReader.close()

        // 4. Background 409 persisted offer survives cold offline relaunch.
        let offlineSeq = try env.progressStore.nextSaveSequence(volumeID: comicID)
        let knownClearBeforeOffline = try env.progressStore.fetchKnownClear(volumeID: comicID)
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 6, totalPages: 20, isCompleted: false, updatedAt: Date()),
            needsSync: true,
            metadata: PendingProgressSaveMetadata(
                saveID: PositionSaveID.generate(),
                turnKnew: [edA: ["stale-id-unknown-to-server"]],
                mayHaveArrived: false,
                anchor: nil,
                saveSeq: offlineSeq,
                knewClear: knownClearBeforeOffline
            )
        )
        await env.syncPendingProgress()
        let persistedOffers = try env.progressStore.fetchPendingOffers(volumeID: comicID)
        #expect(persistedOffers.count == 1)
        #expect(persistedOffers[0].offeredPosition.editionKey == edB)
        #expect(persistedOffers[0].offeredPosition.isCompleted == true)

        let offlineEnv = AppEnvironment(
            database: database,
            userDefaults: userDefaults,
            urlSession: .shared,
            progressSyncDebounceInterval: .milliseconds(1)
        )
        offlineEnv.reloadFromStore()
        let offlineReader = ReaderProgressSession(
            environment: offlineEnv,
            session: offlineEnv.makeReaderSession(volume: comicVolume, editionKey: edA)
        )
        offlineReader.open()
        offlineReader.show(ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 6, totalPages: 20, isCompleted: false, updatedAt: Date()))
        offlineReader.openedWithoutAnswer()
        #expect(offlineReader.offer?.editionKey == edB)
        #expect(offlineReader.offer?.isCompleted == true)
        offlineReader.close()
        await offlineEnv.storedPathRewrite?.value
        try env.progressStore.clearPendingOffer(volumeID: comicID)

        // 5. Mark unread on web while iOS has a waiting turn -> live 409 {"positions":[],"cleared":"..."} -> dropped cleanly.
        let currentComic = try await webClient.fetchPositions(work: comicSlug)
        var knownKnew: PositionSaveKnewMap = [:]
        for pos in currentComic {
            if let save = pos.save {
                knownKnew[pos.edition] = [save]
            }
        }
        let waitingSeq = try env.progressStore.nextSaveSequence(volumeID: comicID)
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 8, totalPages: 20, isCompleted: false, updatedAt: Date()),
            needsSync: true,
            metadata: PendingProgressSaveMetadata(
                saveID: PositionSaveID.generate(),
                turnKnew: knownKnew,
                mayHaveArrived: false,
                anchor: nil,
                saveSeq: waitingSeq,
                knewClear: knownClearBeforeOffline
            )
        )
        let webClear1 = try await markUnreadOnWeb(slug: comicSlug)
        await env.syncPendingProgress()
        let stateAfterWaitingDrop = try await webClient.fetchProgressState(work: comicSlug)
        #expect(stateAfterWaitingDrop.positions.isEmpty)
        #expect(stateAfterWaitingDrop.cleared == webClear1)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(try env.progressStore.fetchProgress(volumeID: comicID, editionKey: edA) == nil)
        #expect(try env.progressStore.fetchKnownClear(volumeID: comicID) == webClear1)

        // 6. Offline finish (knew omitted, knew_clear: null) vs web mark-unread -> 409 -> dropped cleanly.
        let finishSeq = try env.progressStore.nextSaveSequence(volumeID: comicID)
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 19, totalPages: 20, isCompleted: true, updatedAt: Date()),
            needsSync: true,
            metadata: PendingProgressSaveMetadata(
                saveID: PositionSaveID.generate(),
                turnKnew: [:],
                mayHaveArrived: false,
                anchor: nil,
                saveSeq: finishSeq,
                knewClear: nil
            )
        )
        let webClear2 = try await markUnreadOnWeb(slug: comicSlug)
        await env.syncPendingProgress()
        let stateAfterFinishDrop = try await webClient.fetchProgressState(work: comicSlug)
        #expect(stateAfterFinishDrop.positions.isEmpty)
        #expect(stateAfterFinishDrop.cleared == webClear2)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(try env.progressStore.fetchProgress(volumeID: comicID, editionKey: edA) == nil)
        #expect(try env.progressStore.fetchKnownClear(volumeID: comicID) == webClear2)

        // 7. All-offline waiting turn (knew: {}, knew_clear: null) vs web mark-unread -> 409 -> dropped cleanly.
        let allOfflineSeq = try env.progressStore.nextSaveSequence(volumeID: comicID)
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 3, totalPages: 20, isCompleted: false, updatedAt: Date()),
            needsSync: true,
            metadata: PendingProgressSaveMetadata(
                saveID: PositionSaveID.generate(),
                turnKnew: [:],
                mayHaveArrived: false,
                anchor: nil,
                saveSeq: allOfflineSeq,
                knewClear: nil
            )
        )
        let webClear3 = try await markUnreadOnWeb(slug: comicSlug)
        await env.syncPendingProgress()
        let stateAfterOfflineDrop = try await webClient.fetchProgressState(work: comicSlug)
        #expect(stateAfterOfflineDrop.positions.isEmpty)
        #expect(stateAfterOfflineDrop.cleared == webClear3)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(try env.progressStore.fetchKnownClear(volumeID: comicID) == webClear3)

        // 8. Self mark-unread via iOS refreshes known clear (Taiyaku-Clear), so subsequent reread succeeds with 204.
        try await env.refreshSource(source)
        for s in env.series where s.itemKind == .series {
            await env.refreshSeriesDetail(series: s, taiyakuLibraryID: nil, userInitiated: true)
        }
        let refreshedComic = try #require(try env.catalogStore.fetchVolume(id: comicID, includeEPUB: true))
        env.markVolume(refreshedComic, completed: false)
        await env.waitForPendingProgressSyncs()
        let ownClear = try #require(try env.progressStore.fetchKnownClear(volumeID: comicID))
        #expect(ownClear != webClear3)
        let stateAfterOwnClear = try await webClient.fetchProgressState(work: comicSlug)
        #expect(stateAfterOwnClear.cleared == ownClear)
        #expect(stateAfterOwnClear.positions.isEmpty)

        env.saveProgress(
            ReadingProgress(volumeID: comicID, editionKey: edA, pageIndex: 5, totalPages: 20, isCompleted: false, updatedAt: Date()),
            sourceID: source.id,
            seriesID: refreshedComic.seriesID,
            debounceSync: false
        )
        await env.waitForPendingProgressSyncs()
        let stateAfterReread = try await webClient.fetchProgressState(work: comicSlug)
        #expect(stateAfterReread.positions.first(where: { $0.edition == edA })?.slot == 5)
        #expect(stateAfterReread.cleared == ownClear)
    }
}
