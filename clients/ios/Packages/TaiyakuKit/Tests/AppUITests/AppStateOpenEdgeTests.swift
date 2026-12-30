import CoreModels
import DownloadEngine
import Foundation
import OPDSClient
import os
import TaiyakuAPI
import TestSupport
import Testing
@testable import AppUI

/// What opens when a server answers late, wrongly or not at all.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct AppStateOpenEdgeTests {
    // MARK: - The text of a book

    @Test func aBookThatWasOpenedOnceOpensAgainWithoutItsServer() async throws {
        let shelf = try BookShelf()
        shelf.server["/book"] = try shelf.bookAnswer
        guard case .loaded(let first, fromCache: false, isOffline: false) = await shelf.load() else {
            Issue.record("The book did not come from the server")
            return
        }
        #expect(first == shelf.book)

        shelf.server["/book"] = .failure(.notConnectedToInternet)
        #expect(await shelf.load() == .loaded(book: shelf.book, fromCache: true, isOffline: false))
    }

    /// The file opens instead, and the reason decides what the person is told.
    @Test(arguments: [(403, TaiyakuBookUnavailableReason.streamingNotAllowed), (404, .endpointUnsupported)])
    func aServerThatGivesNoTextSaysWhy(status: Int, reason: TaiyakuBookUnavailableReason) async throws {
        let shelf = try BookShelf()
        shelf.server["/book"] = .status(status)
        #expect(await shelf.load() == .fallback(reason: reason, errorMessage: nil))
    }

    @Test func theTextOfTheServerBeforeIsNotKeptForTheNewOne() async throws {
        let shelf = try BookShelf()
        shelf.server["/book"] = try shelf.bookAnswer
        let gate = shelf.server.hold("/book")
        defer { gate.open() }
        let opening = Task { await shelf.load() }
        try await eventually("The book was not asked for") { shelf.server.paths.contains("/book") }
        try await shelf.moveSource()
        gate.open()

        let result = try await outcome(of: opening, "the book had stopped opening").get()
        if case .loaded = result { Issue.record("Opened the text of the server before") }
        let isKept = shelf.env.hasCachedTaiyakuBook(for: shelf.volume)
        #expect(!isKept)
    }

    @Test func aBookBeingReadStaysOpenWhenItsServerStopsGivingTheText() async throws {
        let shelf = try BookShelf()
        shelf.server["/book"] = try shelf.bookAnswer
        _ = await shelf.load()
        shelf.server["/book"] = .status(403)

        let outcome = await shelf.env.revalidateTaiyakuBookOutcome(volume: shelf.volume, source: nil)
        #expect(outcome == .unavailable(.streamingNotAllowed))
        let next = shelf.resolution(after: outcome, current: "en", requested: nil)
        #expect(next.targetEditionKey == "en")
        #expect(!next.shouldFallbackToArchive)
    }

    // MARK: - Which edition is shown after the server's answer

    @Test func theEditionAskedForIsShownOnceTheServerHasIt() throws {
        let shelf = try BookShelf()
        let next = shelf.resolution(after: .updated(shelf.book), current: "ja", requested: "en")
        #expect(next.targetEditionKey == "en")
    }

    @Test func anEditionPickedMeanwhileStaysWhenTheServerSendsANewText() throws {
        let shelf = try BookShelf()
        let next = shelf.resolution(after: .updated(shelf.book), current: "ja", requested: "en", isPicked: true)
        #expect(next.targetEditionKey == "ja")
    }

    @Test func anotherEditionIsShownWhenTheServerNoLongerHasTheOneOnScreen() throws {
        let shelf = try BookShelf()
        var editions = shelf.book.editions
        editions["en"] = nil
        let book = TaiyakuBookDocument(title: "Moon Harbour", hub: nil, editions: editions, alignments: [])
        let next = shelf.resolution(after: .updated(book), current: "en", requested: nil)
        #expect(next.targetEditionKey == "ja")
        #expect(!next.shouldFallbackToArchive)
    }

    @Test func aBookWithoutTextForAnyOfItsFilesOpensAFile() throws {
        let shelf = try BookShelf()
        let empty = TaiyakuBookDocument(title: "Moon Harbour", hub: nil, editions: [:], alignments: [])
        let opening = TaiyakuBookOpenPolicy.resolveInitialOpen(
            book: empty, editions: shelf.volume.editions, requestedEditionKey: "en", isOffline: false
        )
        #expect(opening.shouldFallbackToArchive)
        #expect(opening.targetEditionKey == nil)
    }

    // MARK: - A downloaded book

    @Test func aPictureThatFailsOnceIsThereOffline() async throws {
        let shelf = try BookShelf()
        shelf.server["/book"] = try shelf.bookAnswer
        shelf.server["/en/book/images/4"] = .data(Data("picture".utf8), type: "image/png")
        shelf.server.failOnce("/en/book/images/4")

        #expect(await shelf.pin("en") == .completed)
        shelf.server["/en/book/images/4"] = .failure(.notConnectedToInternet)
        let picture = await shelf.env.loadTaiyakuBookImage(
            volume: shelf.volume, source: nil, editionKey: "en", imageIndex: 4, imageVersion: nil
        )
        #expect(picture?.data == Data("picture".utf8))
    }

    /// Without this a book would count as complete offline and show gaps there.
    @Test func aDownloadWithoutItsPicturesFailsAndIsNotKeptAsAnOfflineBook() async throws {
        let shelf = try BookShelf()
        shelf.server["/book"] = try shelf.bookAnswer
        shelf.server["/en/book/images/4"] = .status(500)

        let outcome = await shelf.pin("en")
        guard case .failed = outcome else {
            Issue.record("The download counts as \(outcome)")
            return
        }
        #expect(try shelf.env.bookCacheStore.loadBookJSON(volumeID: shelf.volume.id)?.record.isPinned != true)
    }

    @Test func aDownloadStopsWhenItsSourceMovesBetweenTheTextAndThePictures() async throws {
        let shelf = try BookShelf()
        shelf.server["/book"] = try shelf.bookAnswer
        shelf.server["/en/book/images/4"] = .data(Data("picture".utf8), type: "image/png")
        let gate = shelf.server.hold("/en/book/images/4")
        defer { gate.open() }
        let download = Task { await shelf.pin("en") }
        try await eventually("The picture was not asked for") { shelf.server.paths.contains("/en/book/images/4") }
        try await shelf.moveSource()
        gate.open()

        let result = try await outcome(of: download, "the download had ended").get()
        if result == .completed { Issue.record("The download of the server before counts as complete") }
        let picture = await shelf.env.loadTaiyakuBookImage(
            volume: shelf.volume, source: nil, editionKey: "en", imageIndex: 4, imageVersion: nil
        )
        #expect(picture == nil)
    }

    // MARK: - A downloaded book whose server is asked first

    @Test func aBookOpensWithTheServersAnswerWhenThatComesInTime() async {
        #expect(await openingSteps(grace: .seconds(30)) { .answer } == ["answer"])
    }

    @Test func aBookOpensFromTheDeviceWhenItsServerFails() async {
        #expect(await openingSteps(grace: .seconds(30)) { throw URLError(.cannotConnectToHost) } == ["device", "no answer"])
    }

    @Test func aBookThatDidNotWaitForItsServerIsToldWhenThatFailsLater() async throws {
        let hasOpened = AsyncStream<Void>.makeStream()
        let opening = Task {
            await openingSteps(grace: .zero, onDevice: { hasOpened.continuation.finish() }) {
                for await _ in hasOpened.stream {}
                throw URLError(.cannotConnectToHost)
            }
        }
        let steps = try await outcome(of: opening, "the book had opened and its server failed").get()
        #expect(steps == ["device", "no answer"])
    }

    @Test func aBookThatWasClosedWhileItWaitedDoesNotOpen() async throws {
        let isAsked = OSAllocatedUnfairLock(initialState: false)
        let never = AsyncStream<Void>.makeStream()
        let opening = Task {
            await openingSteps(grace: .seconds(30)) {
                isAsked.withLock { $0 = true }
                for await _ in never.stream {}
                try Task.checkCancellation()
                return .answer
            }
        }
        try await eventually("The server was not asked") { isAsked.withLock { $0 } }
        opening.cancel()
        #expect(try await outcome(of: opening, "closing had ended the wait").get().isEmpty)
        never.continuation.finish()
    }

    /// What is done, in order, to open a downloaded book.
    private func openingSteps(
        grace: Duration, onDevice: () -> Void = {},
        prepare: @escaping @MainActor () async throws -> TaiyakuReaderPreparation
    ) async -> [String] {
        var steps: [String] = []
        await LocalBookOpeningRace.run(
            gracePeriod: grace, prepare: prepare,
            onPrepared: { _ in steps.append("answer") },
            openLocal: {
                steps.append("device")
                onDevice()
                return true
            },
            onLatePrepared: { _ in steps.append("late answer") },
            onOpenedWithoutAnswer: { steps.append("no answer") }
        )
        return steps
    }

    // MARK: - Going on to the next volume

    @Test func goingOnAgainWhileTheLastVolumeStillFadesLeavesOnlyTheTwoInUse() {
        func session(_ name: String) -> ReaderSession {
            ReaderSession(volume: Volume(id: name, sourceID: "home", seriesID: "moon", title: name), editions: [])
        }
        let (first, second, third) = (session("1"), session("2"), session("3"))
        var state = ReaderSessionHandoffState(initialSession: first)
        state.beginHandoff(previousSnapshot: first, previousVolumeShortLabel: nil, nextSession: second)
        state.promoteReadySession(second.id, animateOutgoingFade: true)
        #expect(state.activeSession.volume.title == "2")

        state.beginHandoff(previousSnapshot: second, previousVolumeShortLabel: nil, nextSession: third)
        #expect(state.mountedEntries.map(\.session.volume.title) == ["2", "3"])
        #expect(state.fadingOutSessionID == nil)
        #expect(state.activeSession.volume.title == "2")
    }

    // MARK: - Other ways to open

    @Test func aComicOfAServerGetsItsPagesFromTheEditionThatIsOpen() async throws {
        let shelf = try BookShelf()
        shelf.server["/comic/pages/2"] = .data(Data("page".utf8), type: "image/png")
        let edition = Edition(id: "comic", key: "comic", label: "Comic", pageCount: 3, isDefault: true)
        let pages = try #require(shelf.env.makePageProvider(for: shelf.volume, edition: edition))
        #expect(pages.pageCount == 3)
        #expect(try await pages.pageData(at: 2) == Data("page".utf8))
    }

    /// Some catalogs link a book's file without saying that it is there to be fetched.
    @Test func aCatalogsBookOpensFromALinkThatOnlyItsTypeTells() async throws {
        let library = try await MovingLibrary()
        let file = OPDSLink(href: library.server.url("/files/1"), type: "application/epub+zip")
        let cover = OPDSLink(href: library.server.url("/covers/1.png"), type: "image/png")
        let publication = OPDSPublication(id: "1", title: "Volume 1", links: [cover, file])
        try await library.environment.openOPDSPublication(publication, source: library.source)
        let session = try #require(library.environment.activeReaderSession)
        #expect(session.volume.mediaKind == .epub)
        #expect(session.editions.map(\.remoteURL) == [file.href])
    }

    @Test func aCatalogsBookWithoutPagesOrFileIsRefusedAndOpensNoReader() async throws {
        let library = try await MovingLibrary()
        let cover = OPDSLink(href: library.server.url("/covers/1.png"), type: "image/png")
        let publication = OPDSPublication(id: "1", title: "Volume 1", links: [cover])
        await #expect(throws: AppEnvironmentError.self) {
            try await library.environment.openOPDSPublication(publication, source: library.source)
        }
        #expect(library.environment.activeReaderSession == nil)
    }

    @Test func aBookOfItsOwnOpensAlthoughTheIDItWasListedUnderIsGone() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Moon Harbour")])
        try await library.refresh()
        var listed = try #require(library.environment.series.first)
        let volume = try #require(try library.allVolumes().first)
        listed.standaloneVolumeID = "gone"
        library.environment.openStandaloneBook(series: listed)
        #expect(library.environment.activeReaderSession?.volume.id == volume.id)
    }

    // MARK: - Files of books that are kept for a while

    @Test func aKeptFileIsAskedForAgainOnlyIfItChanged() async throws {
        let shelf = try BookShelf()
        let file = try BookShelf.makeEPUB()
        shelf.server["/en/download"] = .data(file, type: "application/epub+zip", ["Last-Modified": "Mon, 21 Dec 2026 10:00:00 GMT"])
        let first = try await shelf.file("en")
        shelf.server["/en/download"] = .status(304)

        let second = try await shelf.file("en")
        #expect(shelf.server.requests.last?.value(forHTTPHeaderField: "If-Modified-Since") == "Mon, 21 Dec 2026 10:00:00 GMT")
        #expect(second == first)
        #expect(try Data(contentsOf: second) == file)
    }

    enum BadFile: CaseIterable { case refusedSignIn, notABook }

    @Test(arguments: BadFile.allCases)
    func anAnswerThatIsNoBookIsNotKept(answer: BadFile) async throws {
        let shelf = try BookShelf()
        shelf.server["/en/download"] = switch answer {
        case .refusedSignIn: .status(401)
        case .notABook: .data(Data("not a book".utf8), type: "application/epub+zip")
        }
        do {
            _ = try await shelf.file("en")
            Issue.record("Opened a file that is no book")
        } catch {
            switch answer {
            case .refusedSignIn: #expect(error as? TaiyakuAPIError == .unauthorized)
            case .notABook:
                guard case AppEnvironmentError.unsupportedLocalArchive = error else {
                    Issue.record("Told \(error)")
                    return
                }
            }
        }
        let place = shelf.env.cachedEPUBURL(for: shelf.volume, edition: shelf.edition("en"))
        #expect(!FileManager.default.fileExists(atPath: place.path))
    }

    @Test func aBookLargerThanTheRoomForFilesStaysWhileItOpensAndTheOthersGo() async throws {
        let shelf = try BookShelf(roomForFiles: 1)
        shelf.server["/ja/download"] = .data(try BookShelf.makeEPUB(), type: "application/epub+zip")
        shelf.server["/en/download"] = .data(try BookShelf.makeEPUB(), type: "application/epub+zip")
        let first = try await shelf.file("ja")
        #expect(FileManager.default.fileExists(atPath: first.path))
        let second = try await shelf.file("en")
        #expect(FileManager.default.fileExists(atPath: second.path))
        #expect(!FileManager.default.fileExists(atPath: first.path))
    }
}

private extension TaiyakuReaderPreparation {
    static let answer = TaiyakuReaderPreparation(
        detail: nil, comicEditions: [], resolvedEditionKey: nil, resolvedPageIndex: 0, adoptedProgress: [:],
        conflictingProgress: [:], didReadServerPositions: true, unmappedEditionKeys: []
    )
}
