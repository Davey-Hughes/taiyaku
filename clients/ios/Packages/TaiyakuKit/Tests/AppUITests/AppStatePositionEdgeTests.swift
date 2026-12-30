import CoreModels
import Foundation
import os
import Storage
import TaiyakuAPI
import TestSupport
import Testing
@testable import AppUI

/// Which place is kept, sent or offered when the device and its server do not agree.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct AppStatePositionEdgeTests {
    // MARK: - Places stored by a version of the app that did not name its saves

    /// The server refuses a save that does not name the one it replaces, so the app has to learn that one first.
    @Test(arguments: [true, false])
    func aLaterPlaceFromAnOlderVersionReplacesTheServersWithoutAQuestion(opensTheBook: Bool) async throws {
        let device = try ProgressSyncTests(checkedSaves: true)
        let volume = try device.addVolume("vol-1")
        try device.savePending(volume, page: 150)
        device.server.hold(slug: "vol-1", slot: 10, updated: device.localTime.addingTimeInterval(-3_600))

        if opensTheBook {
            let opening = try await device.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
            #expect(opening.resolvedPageIndex == 150)
            #expect(opening.conflictingProgress.isEmpty)
        }
        await device.env.syncPendingProgress()

        #expect(device.server.puts.map(\.status) == [204])
        #expect(device.server.current("raw") == 150)
        #expect(try device.env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(try device.env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
    }

    @Test func aBookOpensAtTheServersPlaceWhenThatIsLaterThanOneFromAnOlderVersion() async throws {
        let device = try ProgressSyncTests(checkedSaves: true)
        let volume = try device.addVolume("vol-1")
        try device.savePending(volume, page: 10)
        device.server.hold(slug: "vol-1", slot: 150, updated: device.localTime.addingTimeInterval(3_600))

        let opening = try await device.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(opening.resolvedPageIndex == 150)
        #expect(opening.adoptedProgress["raw"]?.pageIndex == 150)
        await device.env.syncPendingProgress()
        #expect(device.server.puts.isEmpty)
        #expect(try device.stored(volume)?.pageIndex == 150)
    }

    @Test func aPlaceFromAnOlderVersionThatTheServerHasTooStaysExactAndTheNextTurnIsTaken() async throws {
        let device = try ProgressSyncTests(checkedSaves: true)
        let volume = try device.addVolume("vol-1", edition: "novel", mediaKind: .epub)
        let exact = BookLocator(chapterIndex: 5, chapterProgress: 0.4, bookProgress: 100.0 / 199.0)
        try device.savePending(volume, page: 100, locator: exact)
        device.server.hold(slug: "vol-1", edition: "novel", slot: 100, updated: device.localTime.addingTimeInterval(1))

        let opening = try await device.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(opening.resolvedBookLocator == exact)
        #expect(try device.env.progressStore.fetchUnsyncedProgress().isEmpty)

        let next = BookLocator(chapterIndex: 6, chapterProgress: 0, bookProgress: 120.0 / 199.0)
        device.env.saveProgress(device.turn(volume, to: 120, locator: next), sourceID: volume.sourceID)
        await device.env.waitForPendingProgressSyncs()
        #expect(device.server.puts.map(\.status) == [204])
        #expect(device.server.current("novel") == 120)
    }

    @Test func aPlaceFromAnOlderVersionDoesNotOutrankWhatAnotherDeviceReadsInAnotherEdition() async throws {
        let device = try ProgressSyncTests(checkedSaves: true)
        let volume = try device.addVolume("vol-1", otherComics: ["en"])
        try device.savePending(volume, page: 10)
        device.server.hold(slug: "vol-1", edition: "en", slot: 60, updated: device.localTime.addingTimeInterval(3_600))

        await device.env.syncPendingProgress()

        #expect(device.server.newestEdition() == "en")
        #expect(device.server.current("raw") == nil)
        #expect(try device.env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [10])
        let offers = try device.env.progressStore.fetchPendingOffers(volumeID: volume.id)
        #expect(offers.map(\.offeredPosition.editionKey) == ["en"])
        #expect(offers.map(\.offeredPosition.pageIndex) == [60])
    }

    // MARK: - Several editions

    @Test func aPlaceLeftBehindIsNotSentOverALaterOneOfThisDevice() async throws {
        let device = try ProgressSyncTests(checkedSaves: true)
        let volume = try device.addVolume("vol-1", otherComics: ["en"])
        device.server.setPreFlightErrors(["PUT /api/works/vol-1/progress": .notConnectedToInternet])
        device.env.saveProgress(device.turn(volume, to: 10), sourceID: volume.sourceID)
        await device.env.waitForPendingProgressSyncs()
        device.server.setPreFlightErrors([:])
        device.env.saveProgress(device.turn(volume, edition: "en", to: 20), sourceID: volume.sourceID)
        await device.env.waitForPendingProgressSyncs()
        try #require(device.server.newestEdition() == "en")
        try #require(try device.env.progressStore.fetchUnsyncedProgress().map(\.editionKey) == ["raw"])

        let opening = try await device.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(opening.conflictingProgress.isEmpty)
        #expect(try device.env.progressStore.fetchUnsyncedProgress().isEmpty)
        await device.env.syncPendingProgress()
        #expect(device.server.newestEdition() == "en")
        #expect(device.server.current("raw") == nil)
    }

    /// The app keeps what it once read about a book's editions, and the server can have got another since.
    @Test(arguments: [true, false])
    func aPlaceInAnEditionThatIsNewOnTheServerIsSent(isServerAwayAtFirst: Bool) async throws {
        let device = try ProgressSyncTests(checkedSaves: true)
        let volume = try device.addVolume("vol-1", otherComics: ["fr"])
        _ = try await device.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        device.server.listFrench()
        if isServerAwayAtFirst {
            device.server.setPreFlightErrors(["GET /api/works/vol-1": .notConnectedToInternet])
        }

        device.env.saveProgress(device.turn(volume, edition: "fr", to: 30), sourceID: volume.sourceID)
        await device.env.waitForPendingProgressSyncs()
        if isServerAwayAtFirst {
            #expect(device.server.puts.isEmpty)
            #expect(try device.env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [30])
            device.server.setPreFlightErrors([:])
            await device.env.syncPendingProgress()
        }

        #expect(device.server.puts.map(\.status) == [204])
        #expect(device.server.current("fr") == 30)
        #expect(try device.env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    /// The app cannot tell which of the two places is newer. A turn that it gives up never reaches the server.
    /// It stays unsent here only because the work has no such edition. With O970 fixed it is sent, and the test has to
    /// expect that.
    @Test func aPageTurnedInAnEditionThatTheWorkDoesNotListIsNotGivenUpOnTheServersAnswer() async throws {
        let device = try ProgressSyncTests(checkedSaves: true)
        let volume = try device.addVolume("vol-1", edition: "fr")
        device.server.hold(slug: "vol-1", edition: "fr", slot: 150, updated: device.localTime)
        let reader = ReaderProgressSession(environment: device.env, session: device.env.makeReaderSession(volume: volume))
        reader.open()
        reader.opened(with: try await device.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))

        reader.readerMoved(to: device.turn(volume, to: 11))
        try await eventually("The server's answer did not come") { reader.serverCheck == nil }
        await device.env.waitForPendingProgressSyncs()
        #expect(try device.env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])
        reader.close()
    }

    @Test func aVolumeLastReadInItsNovelOpensTheNovel() async throws {
        let device = try ProgressSyncTests()
        let volume = try device.addVolume("vol-1", withNovel: true)
        try device.savePending(volume, edition: "novel", page: 40)
        let listed = try #require(try device.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true))
        try #require(listed.mediaKind == .comic)

        let opening = try await device.env.prepareTaiyakuReader(for: listed, currentEditions: listed.editions)
        #expect(opening.isBookTarget)
        #expect(opening.resolvedEditionKey == "novel")
        #expect(opening.resolvedPageIndex == 40)
    }

    // MARK: - Where a book opens

    @Test func aChosenPlaceInABookOfUnknownLengthOpensThere() throws {
        let device = try ProgressSyncTests()
        let volume = try device.addVolume("vol-1", edition: "novel", mediaKind: .epub, pageCount: 0)
        let place = BookLocator(chapterIndex: 3, chapterProgress: 0.5, bookProgress: 0.4)
        let session = device.env.makeReaderSession(volume: volume, bookLocator: place)
        #expect(session.initialBookLocator == place)
        #expect(session.initialPage == 0)
    }

    @Test(arguments: [true, false])
    func anOfferTakenInABookLandsOnItsParagraphOrAtItsEnd(isFinished: Bool) throws {
        let paragraphs = (0..<8).map { TaiyakuBookBlock(text: "Paragraph \($0)", heading: false) }
        let book = TaiyakuBookDocument(
            title: "Moon Harbour", hub: nil,
            editions: ["ja": TaiyakuBookEdition(label: "JA", blocks: paragraphs, documentStarts: [0])],
            alignments: []
        )
        let offered = ReadingProgress(
            volumeID: "vol-1", editionKey: "ja", pageIndex: 3, totalPages: 25, isCompleted: isFinished,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.4, blockIndex: 3)
        )
        let destination = ReconciledOfferDestination.resolve(
            accepted: offered, currentEditionKey: "ja", isBookSession: true, hydratedEditions: [],
            allVolumeEditions: [], bookDocument: book
        )
        guard case .sameModeTarget(let target) = destination else {
            Issue.record("Left the edition for \(destination)")
            return
        }
        #expect(target.blockIndex == (isFinished ? 7 : 3))
    }

    // MARK: - A server that moves

    @Test func aPlaceReadFromTheOldAddressIsDroppedWhenTheSourceMovedMeanwhile() async throws {
        let device = try ProgressSyncTests()
        let newServer = ProgressServerStub()
        let volume = try device.addVolume("vol-1")
        device.server.hold(slug: "vol-1", slot: 150, updated: device.localTime)
        let isRead = OSAllocatedUnfairLock(initialState: false)
        let mayAnswer = DispatchSemaphore(value: 0)
        defer { mayAnswer.signal() }
        device.server.setOnPositionsRead {
            isRead.withLock { $0 = true }
            _ = mayAnswer.wait(timeout: .now() + 20)
        }

        let opening = Task {
            try await device.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions).resolvedPageIndex
        }
        try await eventually("The place was not asked for") { isRead.withLock { $0 } }
        try await device.env.saveSource(
            existingID: volume.sourceID, kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(newServer.host)"),
            sourceCredentials: nil
        )
        mayAnswer.signal()

        let result = try await outcome(of: opening, "the book had stopped opening")
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(try device.stored(volume) == nil)
    }

    // MARK: - Marks as read and as unread

    /// The server drops the place in a volume when it marks the volume as unread.
    @Test func aPageTurnedWhileAnUnreadMarkIsOnItsWayIsSentAfterIt() async throws {
        let shelf = try await MarkedShelf()
        // Leaves fewer requests between the turn and the server than the other volume needs.
        _ = try await shelf.env.fetchTaiyakuWorkDetailThrowing(for: shelf.volumes[0])
        shelf.server.hold("unread 1")
        defer { shelf.server.release() }
        shelf.env.markVolume(shelf.volumes[0], completed: false)
        try await eventually("The mark was not sent") { shelf.server.arrived.contains("unread 1") }

        shelf.turn(0, to: 11)
        shelf.turn(1, to: 5)
        try await eventually("The other volume waited too") { shelf.server.done.contains("page 5 of 2") }
        #expect(!shelf.server.arrived.contains("page 11 of 1"))
        shelf.server.release()

        try await eventually("The page was not sent") { shelf.server.done.contains("page 11 of 1") }
        #expect(shelf.server.done == ["page 5 of 2", "unread 1", "page 11 of 1"])
        #expect(shelf.server.pages[1] == 11)
        await shelf.env.waitForPendingProgressSyncs()
    }

    @Test func aPageTurnedWhileAnUnreadMarkMadeOfflineIsOnItsWayIsSentAfterIt() async throws {
        let shelf = try await MarkedShelf()
        // Leaves fewer requests between the turn and the server than the other volume needs.
        _ = try await shelf.env.fetchTaiyakuWorkDetailThrowing(for: shelf.volumes[0])
        try shelf.env.catalogStore.upsertPendingLibraryMark(PendingLibraryMark(
            volumeID: shelf.volumes[0].id, sourceID: shelf.volumes[0].sourceID, remoteWorkID: 1, action: .unread
        ))
        shelf.server.hold("unread 1")
        defer { shelf.server.release() }
        let sync = Task { await shelf.env.syncPendingProgress() }
        try await eventually("The mark was not sent") { shelf.server.arrived.contains("unread 1") }

        shelf.turn(0, to: 11)
        shelf.turn(1, to: 5)
        try await eventually("The other volume waited too") { shelf.server.done.contains("page 5 of 2") }
        #expect(!shelf.server.arrived.contains("page 11 of 1"))
        shelf.server.release()

        try await eventually("The page was not sent") { shelf.server.done.contains("page 11 of 1") }
        #expect(shelf.server.done == ["page 5 of 2", "unread 1", "page 11 of 1"])
        #expect(shelf.server.pages[1] == 11)
        _ = try await outcome(of: sync, "the sync had ended")
        await shelf.env.waitForPendingProgressSyncs()
    }

    @Test func anUnreadMarkIsSentAfterAPlaceThatIsOnItsWay() async throws {
        let shelf = try await MarkedShelf()
        try shelf.device.savePending(shelf.volumes[0], page: 10)
        shelf.server.hold("page 10 of 1")
        defer { shelf.server.release() }
        let sync = Task { await shelf.env.syncPendingProgress() }
        try await eventually("The place was not sent") { shelf.server.arrived.contains("page 10 of 1") }

        shelf.env.markVolume(shelf.volumes[0], completed: false)
        shelf.env.markVolume(shelf.volumes[1], completed: false)
        try await eventually("The other volume waited too") { shelf.server.done.contains("unread 2") }
        #expect(!shelf.server.arrived.contains("unread 1"))
        shelf.server.release()

        try await eventually("The mark was not sent") { shelf.server.done.contains("unread 1") }
        #expect(shelf.server.done == ["unread 2", "page 10 of 1", "unread 1"])
        #expect(shelf.server.pages[1] == nil)
        _ = try await outcome(of: sync, "the sync had ended")
        await shelf.env.waitForPendingProgressSyncs()
        #expect(try shelf.device.stored(shelf.volumes[0]) == nil)
    }

    @Test func everyMarkMadeOfflineReachesAServerThatOnlyKnowsPlaces() async throws {
        let device = try ProgressSyncTests()
        let volumes = [try device.addVolume("vol-1"), try device.addVolume("vol-2"), try device.addVolume("vol-3")]
        for (number, volume) in volumes.enumerated() {
            try device.env.catalogStore.upsertPendingLibraryMark(PendingLibraryMark(
                volumeID: volume.id, sourceID: volume.sourceID, remoteWorkID: Int64(number), action: .read
            ))
        }

        await device.env.syncPendingProgress()
        await device.env.waitForPendingProgressSyncs()

        #expect(["vol-1", "vol-2", "vol-3"].map { device.server.isFinished("raw", slug: $0) } == [true, true, true])
        #expect(try device.env.catalogStore.fetchPendingLibraryMarks(sourceID: volumes[0].sourceID).isEmpty)
    }

    @Test func aBookOfACatalogCanBeMarkedAsRead() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", series: "Moon Tide"), Book(2, "Volume 2", series: "Moon Tide")])
        try await library.refresh()
        try library.read("Moon Tide/Volume 1", page: 3)

        library.environment.markVolume(try library.volume("Moon Tide/Volume 1"), completed: true)

        #expect(try library.contents()["Moon Tide/Volume 1"] == Content(page: 9, isCompleted: true))
        #expect(try library.contents()["Moon Tide/Volume 2"] == Content())
        #expect(library.environment.series.map(\.unreadCount) == [1])
    }

    // MARK: - A device that cannot store

    enum Change: CaseIterable {
        case place, splits, noSplits, widePages, noWidePages, companion, noCompanion, directionOfASeries, directionInAReader
    }

    @Test(arguments: Change.allCases)
    func aChangeThatCannotBeStoredIsNotPassedOverInSilence(change: Change) async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", series: "Moon Tide")])
        try await library.refresh()
        let volume = try library.volume("Moon Tide/Volume 1")
        let environment = library.environment
        let session = environment.makeReaderSession(volume: volume)
        let target = try #require(session.directionContext.target)
        try #require(environment.lastErrorMessage == nil)
        try environment.database.dbQueue.close()

        switch change {
        case .place: library.read(volume, page: 3)
        case .splits: environment.saveRegroupBreakpoints([2], volumeID: volume.id, editionKey: "default")
        case .noSplits: environment.clearRegroupBreakpoints(volumeID: volume.id, editionKey: "default")
        case .widePages: environment.saveLandscapePages([2], volumeID: volume.id, editionKey: "default")
        case .noWidePages: environment.clearLandscapePages(volumeID: volume.id, editionKey: "default")
        case .companion: environment.saveCompanionEditionKey("en", volumeID: volume.id, sourceID: volume.sourceID)
        case .noCompanion: environment.clearCompanionEditionKey(volumeID: volume.id)
        case .directionOfASeries:
            #expect(!environment.applySeriesDirection(.ltr, target: target, source: library.source, knownVolumes: [volume]))
        case .directionInAReader: #expect(!environment.applyReaderSessionDirection(.ltr, for: session))
        }
        #expect(environment.lastErrorMessage != nil)
    }
}

/// Two volumes of a server that takes marks.
@MainActor
private struct MarkedShelf {
    let device: ProgressSyncTests
    let server = MarkServer()
    let volumes: [Volume]

    var env: AppEnvironment { device.env }

    init() async throws {
        let device = try ProgressSyncTests()
        let source = try await device.env.saveSource(
            kind: .taiyaku, name: "Marks", baseURL: URL(string: "https://\(server.host)"), sourceCredentials: nil
        )
        volumes = try (1...2).map { number in
            var volume = try device.addVolume("\(number)", from: source)
            volume.remoteWorkID = Int64(number)
            try device.env.catalogStore.upsertCatalog(
                sourceID: source.id, series: [], volumes: [volume], editions: volume.editions, pruneMissing: false
            )
            return volume
        }
        self.device = device
        env.reloadFromStore()
    }

    func turn(_ index: Int, to page: Int) {
        env.saveProgress(
            device.turn(volumes[index], to: page), sourceID: volumes[index].sourceID, debounceSync: false
        )
    }
}

/// A server whose works are called "1", "2" and so on, and which keeps the order of what it is told.
private final class MarkServer: @unchecked Sendable {
    let host = "marks-\(UUID().uuidString.lowercased()).local"
    private let lock = NSLock()
    private let exit = DispatchSemaphore(value: 0)
    private var held: String?
    private var began: [String] = []
    private var ended: [String] = []
    private var pageByWork: [Int: Int] = [:]

    init() {
        AppUITestURLProtocol.register(host: host) { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            return try self.answer(request)
        }
    }

    deinit {
        AppUITestURLProtocol.unregister(host: host)
    }

    var arrived: [String] { lock.withLock { began } }
    var done: [String] { lock.withLock { ended } }
    var pages: [Int: Int] { lock.withLock { pageByWork } }

    /// Holds back this one request until `release`.
    func hold(_ event: String) {
        lock.withLock { held = event }
    }

    func release() {
        lock.withLock { held = nil }
        exit.signal()
    }

    private func take(_ event: String, _ work: Int, page: Int?) {
        let waits = lock.withLock {
            began.append(event)
            return held == event
        }
        if waits { _ = exit.wait(timeout: .now() + 20) }
        lock.withLock {
            ended.append(event)
            pageByWork[work] = page
        }
    }

    private func answer(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let url = try #require(request.url)
        func respond(_ status: Int, _ json: String = "") -> (HTTPURLResponse, Data) {
            (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
        }
        let work = url.pathComponents.count > 3 ? Int(url.pathComponents[3]) : nil
        switch (request.httpMethod, url.lastPathComponent) {
        case ("POST", "marks"):
            let body = try #require(AppUITestURLProtocol.readBody(from: request))
            let mark = try JSONDecoder().decode(TaiyakuLibraryMarksRequestDTO.self, from: body)
            let work = Int(try #require(mark.works.first))
            take("\(mark.action.rawValue) \(work)", work, page: nil)
            return respond(204)
        case ("PUT", "progress"):
            let body = try #require(AppUITestURLProtocol.readBody(from: request))
            let place = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: body)
            let work = try #require(work)
            take("page \(place.slot) of \(work)", work, page: place.slot)
            return respond(204)
        case ("GET", "progress"):
            return respond(204)
        case ("GET", _) where work != nil:
            return respond(200, """
            {"taiyaku":1,"work":{"title":"Work","reading":"rtl"},"hub":"raw","alignments":[],"editions":{"raw":
             {"label":"Raw","members":[{"path":"raw.cbz","sha256":"comic","pages":200}],"spreads":[]}}}
            """)
        default:
            return respond(404)
        }
    }
}
