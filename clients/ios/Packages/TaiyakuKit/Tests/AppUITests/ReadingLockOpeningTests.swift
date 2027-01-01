import CoreModels
import Foundation
import OPDSClient
import Storage
import Testing
@testable import AppUI

private let began = Date(timeIntervalSince1970: 1_800_000_000)
private let week: TimeInterval = 7 * 24 * 60 * 60

/// The ways to open a book.
private enum Way: CaseIterable, Sendable {
    case volume, standaloneBook, downloadInTheCatalog, downloadAlone, publication
}

/// A library behind a lock whose store and clock a test sets. The trial has ended, unless a test says otherwise.
@MainActor
private final class LockedLibrary {
    let store = StubStore()
    let library: MovingLibrary
    let lock: ReadingLock
    private let clock: Clock

    private final class Clock {
        var now = began + week
    }

    var environment: AppEnvironment { library.environment }

    var now: Date {
        get { clock.now }
        set { clock.now = newValue }
    }

    /// Without an answer of the store, the lock knows of no purchase.
    init(hasAnswer: Bool = true) async throws {
        let clock = Clock()
        self.clock = clock
        lock = ReadingLock(store: store, userDefaults: EphemeralUserDefaults().defaults, now: { clock.now })
        library = try await MovingLibrary(readingLock: lock)
        try await library.fill()
        if hasAnswer { await answer(.absent) }
    }

    func answer(_ unlock: StoreAnswer.Unlock) async {
        store.held = StoreAnswer(trialBegan: began, unlock: unlock)
        await lock.refresh()
    }

    /// Taps a book, and the lock screen appears.
    func tapAndSeeTheScreen(_ way: Way) async throws {
        try await library.tap(way)
        environment.didPresentLockScreen()
    }
}

extension MovingLibrary {
    /// Three saved books, and two that only the server has: a comic whose pages only its manifest has, and an EPUB.
    fileprivate func fill() async throws {
        let saved = [
            Book(1, "Volume 1", series: "Moon Tide"), Book(2, "Volume 2", series: "Moon Tide"), Book(3, "Single"),
        ]
        server.serve(saved)
        try await refresh()
        let comic = """
        {"metadata":{"title":"New","numberOfPages":10},
         "links":[{"rel":"self","href":"/books/4/manifest","type":"application/webpub+json"}]}
        """
        let epub = Book(5, "Text", isEPUB: true)
        server["/opds"] = .feed(CatalogServer.feed(volumes: (saved + [epub]).map { $0.entry(below: "") } + [comic]))
        server["/books/4/manifest"] = .page(Book(4, "New").entry(below: ""), type: "application/webpub+json")
    }

    fileprivate func publication(_ title: String) async throws -> OPDSPublication {
        try await publication(of: Book(0, title), from: server)
    }

    fileprivate func tap(_ way: Way) async throws {
        switch way {
        case .volume:
            environment.openReader(volume: try volume("Moon Tide/Volume 2"), editionKey: "default", page: 4)
        case .standaloneBook:
            environment.openStandaloneBook(series: try #require(environment.series.first { $0.itemKind == .book }))
        case .downloadInTheCatalog:
            let volume = try volume("Moon Tide/Volume 1")
            let record = download(volumeID: volume.id, editionKey: "default")
            environment.openDownloadedRecord(record, catalogVolume: volume)
        case .downloadAlone:
            environment.openDownloadedRecord(download(volumeID: "gone", editionKey: "en"))
        case .publication:
            try await environment.openOPDSPublication(
                try await publication("New"), source: source,
                from: OPDSSeriesList(
                    series: OPDSSeriesContext(id: nil, title: "Paper Boats", coverURL: nil), books: [], nextPage: nil
                )
            )
        }
    }

    private func download(volumeID: String, editionKey: String) -> DownloadRecord {
        DownloadRecord(
            sourceID: source.id, volumeID: volumeID, editionKey: editionKey,
            state: .completed(localPath: "/nowhere/\(volumeID).cbz", byteSize: 1)
        )
    }

    fileprivate func expectOpened(_ way: Way, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("The book did not open.", sourceLocation: sourceLocation) {
            environment.activeReaderSession != nil
        }
        let session = try #require(environment.activeReaderSession)
        let expected: (title: String, editionKey: String?, page: Int) = switch way {
        case .volume: ("Volume 2", "default", 4)
        case .standaloneBook: ("Single", nil, 0)
        case .downloadInTheCatalog: ("Volume 1", "default", 0)
        case .downloadAlone: ("gone", "en", 0)
        case .publication: ("New", "default", 0)
        }
        #expect(session.volume.title == expected.title, sourceLocation: sourceLocation)
        #expect(session.explicitEditionKey == expected.editionKey, sourceLocation: sourceLocation)
        #expect(session.initialPage == expected.page, sourceLocation: sourceLocation)
        if way == .publication {
            #expect(environment.series.first { $0.id == session.volume.seriesID }?.title == "Paper Boats")
        }
        #expect(environment.lockScreen == nil, sourceLocation: sourceLocation)
        #expect(environment.lastErrorMessage == nil, sourceLocation: sourceLocation)
    }

    /// Fails if a book opens, also one that opens in a task.
    fileprivate func expectNothingOpens(sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<100 {
            await Task.yield()
            guard environment.activeReaderSession == nil else { break }
        }
        #expect(environment.activeReaderSession == nil, sourceLocation: sourceLocation)
    }
}

@Suite("Opening a book while reading is locked", .timeLimit(.minutes(1)))
@MainActor
struct ReadingLockOpeningTests {
    private let link = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_secret123")!

    @Test(arguments: Way.allCases)
    fileprivate func eachWayInIsHeldBack(way: Way) async throws {
        let locked = try await LockedLibrary()
        try await locked.library.tap(way)
        #expect(locked.environment.lockScreen?.book != nil)
        await locked.library.expectNothingOpens()
    }

    @Test(arguments: ["New", "Text"])
    func aHeldBackPublicationAsksNothing(title: String) async throws {
        let locked = try await LockedLibrary()
        let publication = try await locked.library.publication(title)
        let requests = locked.library.server.requests.count
        let volumes = try locked.library.volumes()

        try await locked.environment.openOPDSPublication(publication, source: locked.library.source)
        #expect(locked.environment.lockScreen != nil)
        #expect(locked.library.server.requests.count == requests)
        #expect(try locked.library.volumes() == volumes)
    }

    @Test(arguments: Way.allCases)
    fileprivate func theBookOpensOnceUnlocked(way: Way) async throws {
        let locked = try await LockedLibrary()
        try await locked.tapAndSeeTheScreen(way)
        await locked.answer(.owned)
        #expect(locked.environment.lockScreen == nil)
        // The screen is still on its way out.
        await locked.library.expectNothingOpens()

        locked.environment.didDismissLockScreen()
        try await locked.library.expectOpened(way)
    }

    @Test
    func aBookOfAListComesWithItsSeriesOnceUnlocked() async throws {
        let locked = try await LockedLibrary()
        let (library, environment) = (locked.library, locked.environment)
        let books = (11...13).map { Book($0, "Chapter \($0)").entry(below: "") }
        library.server["/list"] = .feed(CatalogServer.feed(volumes: Array(books.prefix(2)), next: "/list/2"))
        library.server["/list/2"] = .feed(CatalogServer.feed(volumes: Array(books.suffix(1))))
        let page = OPDSFeedPage(
            environment: environment, source: library.source, url: library.server.url("/list"),
            series: OPDSSeriesContext(id: "boats", title: "Paper Boats", coverURL: nil), isRoot: false
        )
        await page.loadIfNeeded()
        let list = try #require(page.seriesList)
        let requests = library.server.requests.count
        let volumes = try library.volumes()

        try await environment.openOPDSPublication(try #require(list.books.first), source: library.source, from: list)
        environment.didPresentLockScreen()
        await environment.seriesListsAreRead()
        #expect(environment.lockScreen?.book != nil)
        #expect(library.server.requests.count == requests)
        #expect(try library.volumes() == volumes)

        await locked.answer(.owned)
        await environment.didDismissLockScreen()?.value
        #expect(environment.activeReaderSession?.volume.title == "Chapter 11")
        // Those of the page that was on screen, before anything more is read.
        #expect(try library.volumes().keys.filter { $0.hasPrefix("Paper Boats/") }.count >= 2)
        await environment.seriesListsAreRead()
        let added = Set(try library.volumes().keys).subtracting(volumes.keys)
        #expect(added == ["Paper Boats/Chapter 11", "Paper Boats/Chapter 12", "Paper Boats/Chapter 13"])
    }

    @Test(arguments: Way.allCases)
    fileprivate func aLateAnswerOpensTheBook(way: Way) async throws {
        let locked = try await LockedLibrary(hasAnswer: false)
        #expect(locked.lock.access == .trialNotStarted)
        try await locked.tapAndSeeTheScreen(way)
        #expect(locked.environment.lockScreen != nil)

        await locked.answer(.owned)
        #expect(locked.environment.lockScreen == nil)
        locked.environment.didDismissLockScreen()
        try await locked.library.expectOpened(way)
    }

    @Test(arguments: [false, true])
    func notNowLetsTheBookGo(isUnlockedBeforeTheScreenHasGone: Bool) async throws {
        let locked = try await LockedLibrary()
        try await locked.tapAndSeeTheScreen(.volume)
        locked.environment.lockScreen = nil
        if isUnlockedBeforeTheScreenHasGone { await locked.answer(.owned) }
        locked.environment.didDismissLockScreen()
        await locked.answer(.owned)
        #expect(locked.lock.access.mayRead)
        await locked.library.expectNothingOpens()
    }

    enum LinkTime: CaseIterable, Sendable { case screenIsUp, unlockComesBeforeTheScreenHasGone, screenIsOnItsWayOut }

    @Test(arguments: LinkTime.allCases, [false, true])
    func aLinkLetsTheBookGo(time: LinkTime, isMalformed: Bool) async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        try await locked.tapAndSeeTheScreen(.volume)
        let modal = UUID()
        environment.registerChildModal(modal)

        if time == .screenIsOnItsWayOut { await locked.answer(.owned) }
        #expect(environment.handleIncomingURL(isMalformed ? URL(string: "taiyaku://unknown")! : link))
        #expect(environment.lockScreen == nil)
        #expect(environment.pendingConnectRequest == nil)
        if time == .unlockComesBeforeTheScreenHasGone { await locked.answer(.owned) }
        environment.unregisterChildModal(modal)
        environment.didDismissLockScreen()
        #expect((environment.pendingConnectRequest != nil) == !isMalformed)
        #expect(environment.canPresentRootAlert == isMalformed)
        await locked.library.expectNothingOpens()

        await locked.answer(.owned)
        environment.didDismissLockScreen()
        await locked.library.expectNothingOpens()
    }

    @Test
    func aLinkComesBeforeAPublicationThatIsAboutToOpen() async throws {
        let locked = try await LockedLibrary()
        try await locked.environment.openOPDSPublication(
            try await locked.library.publication("Text"), source: locked.library.source
        )
        locked.environment.didPresentLockScreen()
        await locked.answer(.owned)
        locked.environment.didDismissLockScreen()
        #expect(locked.environment.handleIncomingURL(link))
        #expect(locked.environment.pendingConnectRequest != nil)
        await locked.library.expectNothingOpens()
    }

    @Test(arguments: Way.allCases)
    fileprivate func anUnlockBeforeTheScreenAppearsOpensTheBook(way: Way) async throws {
        let locked = try await LockedLibrary()
        try await locked.library.tap(way)
        await locked.answer(.owned)
        try await locked.library.expectOpened(way)
    }

    @Test(arguments: [Way.volume, .publication], [false, true])
    fileprivate func aLinkWinsOverAScreenThatHasNotAppeared(way: Way, isUnlockedFirst: Bool) async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        try await locked.library.tap(way)
        if isUnlockedFirst { await locked.answer(.owned) }
        #expect(environment.handleIncomingURL(link))
        #expect(environment.lockScreen == nil)
        await locked.answer(.owned)
        await locked.library.expectNothingOpens()
        // The reader that a volume got at the unlock has to go first.
        environment.didDismissReaderSession()
        #expect(environment.pendingConnectRequest != nil)
    }

    enum AfterThePicker: CaseIterable, Sendable { case nothing, unlock, link, unlockAndLink }

    /// A book chosen in the edition picker, which is a sheet itself and has to go first.
    @Test(arguments: AfterThePicker.allCases)
    func theScreenWaitsUntilThePickerHasGone(then: AfterThePicker) async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        let modals = [UUID(), UUID()]
        modals.forEach(environment.registerChildModal)
        try await locked.library.tap(.volume)
        environment.unregisterChildModal(modals[0])
        environment.tell("The refresh failed.")
        #expect(environment.lockScreen == nil)
        if then == .unlock || then == .unlockAndLink { await locked.answer(.owned) }
        if then == .link || then == .unlockAndLink { #expect(environment.handleIncomingURL(link)) }
        await locked.library.expectNothingOpens()

        environment.unregisterChildModal(modals[1])
        #expect((environment.lockScreen != nil) == (then == .nothing))
        #expect((environment.activeReaderSession != nil) == (then == .unlock))
        #expect((environment.pendingConnectRequest != nil) == (then == .link || then == .unlockAndLink))
        #expect(environment.lastErrorMessage == nil)
        if then != .unlock {
            environment.lockScreen = nil
            await locked.answer(.owned)
            await locked.library.expectNothingOpens()
        }
    }

    @Test
    func aSecondScreenWaitsForItsOwnDismissal() async throws {
        let locked = try await LockedLibrary()
        try await locked.tapAndSeeTheScreen(.volume)
        locked.environment.lockScreen = nil
        locked.environment.didDismissLockScreen()
        try await locked.tapAndSeeTheScreen(.standaloneBook)
        await locked.answer(.owned)
        await locked.library.expectNothingOpens()
        locked.environment.didDismissLockScreen()
        try await locked.library.expectOpened(.standaloneBook)
    }

    @Test
    func aScreenThatComesUpAfterItWasTakenAwayDoesNotCount() async throws {
        let locked = try await LockedLibrary()
        try await locked.library.tap(.volume)
        locked.environment.lockScreen = nil
        locked.environment.didPresentLockScreen()
        #expect(!locked.environment.isLockScreenUp)
        try await locked.library.tap(.standaloneBook)
        await locked.answer(.owned)
        try await locked.library.expectOpened(.standaloneBook)
    }

    /// Another `id` would make SwiftUI take the screen away and present it again.
    @Test(arguments: [false, true])
    func anotherBookBehindTheSameScreenTakesThePlaceOfTheFirst(hasAppeared: Bool) async throws {
        let locked = try await LockedLibrary()
        try await locked.library.tap(.volume)
        let id = try #require(locked.environment.lockScreen?.id)
        if hasAppeared { locked.environment.didPresentLockScreen() }
        try await locked.library.tap(.standaloneBook)
        #expect(locked.environment.lockScreen?.id == id)
        await locked.answer(.owned)
        if hasAppeared { locked.environment.didDismissLockScreen() }
        try await locked.library.expectOpened(.standaloneBook)
    }

    // MARK: Under the sheet for a code

    @Test
    func theScreenWaitsForTheSheetForACode() async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        try await locked.tapAndSeeTheScreen(.volume)
        environment.isCodeSheetOverLockScreen = true
        await locked.answer(.owned)
        #expect(locked.lock.access == .unlocked)
        #expect(environment.lockScreen != nil)
        await locked.library.expectNothingOpens()

        environment.isCodeSheetOverLockScreen = false
        #expect(environment.lockScreen == nil)
        await locked.library.expectNothingOpens()
        environment.didDismissLockScreen()
        try await locked.library.expectOpened(.volume)
    }

    @Test
    func anUnlockAfterTheSheetForACodeOpensTheBook() async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        try await locked.tapAndSeeTheScreen(.volume)
        environment.isCodeSheetOverLockScreen = true
        environment.isCodeSheetOverLockScreen = false
        #expect(environment.lockScreen != nil)
        await locked.answer(.owned)
        #expect(environment.lockScreen == nil)
        environment.didDismissLockScreen()
        try await locked.library.expectOpened(.volume)
    }

    /// The screen of Settings, which a trial does not close.
    @Test
    func aSheetForACodeClosedWithoutACodeLeavesTheScreen() async throws {
        let locked = try await LockedLibrary()
        locked.now = began
        locked.environment.showLockScreen()
        locked.environment.didPresentLockScreen()
        locked.environment.isCodeSheetOverLockScreen = true
        locked.environment.isCodeSheetOverLockScreen = false
        #expect(locked.lock.access.mayRead)
        #expect(locked.environment.lockScreen != nil)
    }

    enum Meanwhile: CaseIterable, Sendable { case link, book }

    @Test(arguments: Meanwhile.allCases)
    func whatComesAfterAnUnlockUnderTheSheetForACodeWins(meanwhile: Meanwhile) async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        try await locked.tapAndSeeTheScreen(.volume)
        environment.isCodeSheetOverLockScreen = true
        await locked.answer(.owned)
        switch meanwhile {
        case .link: #expect(environment.handleIncomingURL(link))
        case .book: try await locked.library.tap(.standaloneBook)
        }
        environment.isCodeSheetOverLockScreen = false
        #expect(environment.lockScreen == nil)
        environment.didDismissLockScreen()
        switch meanwhile {
        case .link:
            #expect(environment.pendingConnectRequest != nil)
            await locked.library.expectNothingOpens()
        case .book: try await locked.library.expectOpened(.standaloneBook)
        }
    }

    /// The system need not tell of the end of its sheet. Before the unlock, Not Now lets the book go. After it, the book
    /// opens as it does without the sheet.
    @Test(arguments: [false, true])
    func theScreenCanGoWhileTheSheetForACodeIsUp(isUnlockedFirst: Bool) async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        try await locked.tapAndSeeTheScreen(.volume)
        environment.isCodeSheetOverLockScreen = true
        if isUnlockedFirst { await locked.answer(.owned) }
        environment.lockScreen = nil
        environment.didDismissLockScreen()
        #expect(!environment.isCodeSheetOverLockScreen)
        if isUnlockedFirst {
            try await locked.library.expectOpened(.volume)
            return
        }

        // The next screen has no sheet to wait for.
        try await locked.tapAndSeeTheScreen(.standaloneBook)
        await locked.answer(.owned)
        #expect(environment.lockScreen == nil)
        environment.didDismissLockScreen()
        try await locked.library.expectOpened(.standaloneBook)
    }

    /// The sheet is up until the first screen has gone, and the second waits for that.
    @Test
    func aScreenThatWaitsForTheFirstDoesNotWaitForItsSheet() async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        try await locked.tapAndSeeTheScreen(.volume)
        let modal = UUID()
        environment.registerChildModal(modal)
        environment.isCodeSheetOverLockScreen = true
        environment.lockScreen = nil
        try await locked.library.tap(.standaloneBook)
        #expect(environment.deferredLockScreen != nil)
        await locked.answer(.owned)
        #expect(environment.deferredLockScreen == nil)
        environment.unregisterChildModal(modal)
        environment.didDismissLockScreen()
        try await locked.library.expectOpened(.standaloneBook)
    }

    @Test(arguments: [false, true])
    func theScreenSaysNothingOfEarlierAttempts(isAfterwards: Bool) async throws {
        let locked = try await LockedLibrary()
        locked.store.restoreFails = true
        if isAfterwards { locked.environment.showLockScreen() }
        await locked.lock.restore()
        #expect(locked.lock.message != nil)
        if isAfterwards {
            locked.environment.lockScreen = nil
            locked.environment.didDismissLockScreen()
        } else {
            locked.environment.showLockScreen()
        }
        #expect(locked.lock.message == nil)
    }

    @Test
    func aBookOpenedMeanwhileStays() async throws {
        let locked = try await LockedLibrary()
        try await locked.tapAndSeeTheScreen(.volume)
        await locked.answer(.owned)
        try await locked.library.tap(.standaloneBook)
        locked.environment.didDismissLockScreen()
        try await locked.library.expectOpened(.standaloneBook)
    }

    @Test
    func anApprovalOpensNothing() async throws {
        let locked = try await LockedLibrary()
        await locked.answer(.owned)
        #expect(locked.lock.access.mayRead)
        locked.environment.didDismissLockScreen()
        await locked.library.expectNothingOpens()
    }

    @Test
    func anOpenBookStays() async throws {
        let locked = try await LockedLibrary()
        locked.now = began
        let environment = locked.environment
        let first = try locked.library.volume("Moon Tide/Volume 1")
        environment.openReader(volume: first)
        let session = try #require(environment.activeReaderSession)

        locked.now = began + week
        // An earlier trial, so that the environment hears of a change.
        locked.store.held = StoreAnswer(trialBegan: began - 1, unlock: .absent)
        await locked.lock.refresh()
        #expect(!locked.lock.access.mayRead)
        #expect(environment.activeReaderSession?.id == session.id)
        let next = try #require(environment.nextVolumeResolution(
            after: first, activeEditionKey: "default", activeMediaKind: .comic
        ))
        let handoff = environment.makeHandoffReaderSession(for: next, preferredMediaKind: .comic)
        #expect(handoff.volume.title == "Volume 2")
        #expect(environment.lockScreen == nil)
    }

    @Test(arguments: [false, true])
    func aSlowerOpeningDoesNotComeOverTheScreen(isScreenOfSettings: Bool) async throws {
        let locked = try await LockedLibrary()
        locked.now = began
        let publication = try await locked.library.publication("New")
        let gate = locked.library.server.hold("/books/4/manifest")
        defer { gate.open() }
        let slow = Task { try await locked.environment.openOPDSPublication(publication, source: locked.library.source) }
        await gate.reached()

        locked.now = began + week
        if isScreenOfSettings {
            locked.environment.showLockScreen()
        } else {
            try await locked.library.tap(.volume)
        }
        gate.open()
        try await slow.value
        #expect(locked.environment.lockScreen != nil)
        #expect(locked.environment.activeReaderSession == nil)
    }

    @Test
    func theScreenOfSettingsStaysInATrialUntilTheUnlock() async throws {
        let locked = try await LockedLibrary()
        locked.now = began
        locked.environment.showLockScreen()
        locked.environment.didPresentLockScreen()
        await locked.answer(.absent)
        #expect(locked.environment.lockScreen != nil)
        #expect(locked.environment.lockScreen?.book == nil)

        await locked.answer(.owned)
        #expect(locked.environment.lockScreen == nil)
        locked.environment.didDismissLockScreen()
        await locked.library.expectNothingOpens()
    }

    @Test
    func theScreenStaysWhileReadingIsLocked() async throws {
        let locked = try await LockedLibrary(hasAnswer: false)
        try await locked.library.tap(.volume)
        // A trial of this account that has ended.
        await locked.answer(.absent)
        #expect(locked.lock.access == .trialEnded)
        #expect(locked.environment.lockScreen != nil)
    }

    @Test
    func aFailureOfTheBookThatWaitedIsTold() async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        try await environment.openOPDSPublication(
            OPDSPublication(id: "x", title: "No Pages", links: []), source: locked.library.source
        )
        #expect(environment.lockScreen != nil)
        environment.didPresentLockScreen()
        await locked.answer(.owned)
        environment.didDismissLockScreen()
        try await eventually("The failure was not told.") { environment.lastErrorMessage != nil }
        #expect(environment.activeReaderSession == nil)
    }

    enum Newer: CaseIterable, Sendable { case link, book, lockScreen }

    @Test(arguments: Newer.allCases)
    func aFailureOfABookThatWasLetGoStaysSilent(newer: Newer) async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        try await locked.tapAndSeeTheScreen(.publication)
        await locked.answer(.owned)
        locked.library.server["/books/4/manifest"] = .status(404)
        let gate = locked.library.server.hold("/books/4/manifest")
        defer { gate.open() }
        let opening = try #require(environment.didDismissLockScreen())
        await gate.reached()

        switch newer {
        case .link: #expect(environment.handleIncomingURL(link))
        case .book: try await locked.library.tap(.volume)
        case .lockScreen: environment.showLockScreen()
        }
        gate.open()
        await opening.value

        // A message would wait until these have gone.
        environment.pendingConnectRequest = nil
        environment.activeReaderSession = nil
        environment.lockScreen = nil
        environment.didDismissConnectSheet()
        #expect(environment.lastErrorMessage == nil)
    }

    @Test
    func aMessageWaitsUntilTheScreenHasGone() async throws {
        let locked = try await LockedLibrary()
        let environment = locked.environment
        try await locked.tapAndSeeTheScreen(.volume)
        environment.tell("The refresh failed.")
        #expect(environment.lastErrorMessage == nil)

        let modal = UUID()
        environment.registerChildModal(modal)
        environment.lockScreen = nil
        environment.unregisterChildModal(modal)
        environment.didDismissLockScreen()
        #expect(environment.lastErrorMessage == "The refresh failed.")
    }

    @Test(arguments: Way.allCases)
    fileprivate func theDefaultNeverLocks(way: Way) async throws {
        let library = try await MovingLibrary()
        try await library.fill()
        #expect(library.environment.readingLock === ReadingLock.open)
        // The lock is shared, so it must not tell the last environment that was made.
        #expect(ReadingLock.open.didChange == nil)
        try await library.tap(way)
        try await library.expectOpened(way)
    }

    @Test
    func theDefaultNeverShowsTheScreen() async throws {
        let library = try await MovingLibrary()
        library.environment.showLockScreen()
        #expect(library.environment.lockScreen == nil)
    }
}
