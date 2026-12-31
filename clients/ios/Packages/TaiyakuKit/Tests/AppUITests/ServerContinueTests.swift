import CoreModels
import Foundation
import Storage
import TaiyakuAPI
import Testing
@testable import AppUI

/// How the app fetches the works to go on with that a Taiyaku server lists, and what it does with them. What the row
/// makes of a stored list, and which series it asks for, have their tests in `ServerContinueStorageTests`.
@Suite("Fetching the server's Continue list", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ServerContinueTests: ContinueReadingTests {
    /// A card of the list. Its date is from long before anything a test does.
    private static func listed(
        _ number: Int, of series: Int = 1, _ state: ServerReadState = .unread, at time: TimeInterval = 300
    ) -> LibraryMarksServerStub.ContinuingFixture {
        .init(work: work(number, of: series, state), series: series, date: Date(timeIntervalSince1970: time))
    }

    /// A device on which nothing was read, with a list that is stored: the server has volume 1 of series 1 as finished.
    private static func deviceWithAList() async throws -> Device {
        let device = try await Device(series: [works(.finished, .unread, .unread)])
        device.server.setContinuing([listed(2)])
        try await device.refresh(.ofTheSource)
        try #require(device.row == ["1-2"])
        device.server.resetLogs()
        return device
    }

    // MARK: - What the row shows

    @Test(arguments: Refresh.allCases)
    func whatWasReadOnTheWebComesUp(refresh: Refresh) async throws {
        let device = try await Device(series: [Self.works(.unread, .unread)])
        #expect(device.row.isEmpty)

        device.server.setSeriesWorks(Self.works(.finished, .unread))
        device.server.setContinuing([Self.listed(2)])
        try await device.refresh(refresh)
        #expect(device.row == ["1-2"])
        #expect(device.listsAsked == 1)
    }

    /// The mark as unread takes the date away by which the device would bring the series up.
    @Test func aSeriesMarkedUnreadHereMovesOnWithTheWeb() async throws {
        let device = try await Device(series: [Self.works(.finished, .unread)])
        try device.finish(1)
        device.env.markVolume(try device.volume(1), completed: false)
        await device.env.waitForPendingProgressSyncs()
        #expect(device.row.isEmpty)

        device.server.setSeriesWorks(Self.works(.finished, .unread))
        device.server.setContinuing([Self.listed(2)])
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["1-2"])
    }

    @Test func aListedVolumeOfASeriesNeverOpenedComesUp() async throws {
        let device = try await Device(libraries: [11], series: [Self.works(.unread)])
        device.server.setWorks(Self.works(.finished, .unread, of: 2), ofSeries: 2)
        device.server.setContinuing([Self.listed(2, of: 2)])
        try await device.refresh(.ofTheSource)
        #expect(device.asked == [2])
        #expect(device.server.seriesDetailQueries == ["library=11"])
        #expect(device.row == ["2-2"])
        #expect(try device.libraryRow == ["2-2"])
    }

    @Test func aListedVolumeTheSeriesLacksHasNoCard() async throws {
        let device = try await Device(series: [Self.works(.finished, .unread)])
        device.server.setContinuing([Self.listed(9)])
        try await device.refresh(.ofTheSource)
        #expect(device.asked == [1])
        #expect(device.row.isEmpty)
        #expect(device.env.lastErrorMessage == nil)
    }

    @Test func theRowStaysOffline() async throws {
        let device = try await Self.deviceWithAList()
        device.server.setOffline(true)
        await #expect(throws: (any Error).self) { try await device.refresh(.ofTheSource) }
        #expect(device.row == ["1-2"])
    }

    // MARK: - Which series are asked for

    @Test func aSecondRefreshWithNothingNewAsksForNoSeries() async throws {
        let device = try await Device(series: [Self.works(.finished, .unread)])
        try device.finish(1)
        device.server.setContinuing([Self.listed(2)])
        try await device.refresh(.ofTheSource)

        device.server.resetLogs()
        try await device.refresh(.ofTheSource)
        #expect(device.asked == [])
        #expect(device.listsAsked == 1)
        #expect(device.row == ["1-2"])
    }

    /// Reading the library anew takes long where there are many series.
    @Test(arguments: [true, false])
    func onlyAListThatDiffersReloadsTheLibrary(isSame: Bool) async throws {
        let device = try await Self.deviceWithAList()
        device.server.setContinuing([Self.listed(isSame ? 2 : 3)])
        let gate = CatalogServer.Gate()
        device.server.setAfterHomeRead { gate.pass() }
        try await device.refreshOnly(.ofTheSource)
        await gate.reached()
        let version = device.env.dataVersion
        gate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(device.asked == [])
        #expect(device.env.dataVersion == version + (isSame ? 0 : 1))
        #expect(device.row == [isSame ? "1-2" : "1-3"])
    }

    @Test func anAnswerIsShownThoughTheListIsTheSame() async throws {
        let device = try await Device(series: [Self.works(.unread)])
        device.server.setWorks(Self.works(.finished, .unread, of: 2), ofSeries: 2)
        device.server.setContinuing([Self.listed(2, of: 2)])
        device.server.setSeriesDetailStatus(500)
        try await device.refresh(.ofTheSource)
        #expect(device.row.isEmpty)

        device.server.setSeriesDetailStatus(200)
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["2-2"])
    }

    /// The server lists the volume as the device has it, but a new address drops the ID by which a mark names it, and
    /// without one Mark as Unread leaves it in the row (O1061).
    @Test func aRefreshAfterAnAddressChangeLetsAMarkNameAListedVolume() async throws {
        let works = Self.works(.inProgress, .unread)
        let device = try await Device(series: [works])
        try device.readPart(ofVolume: 1)
        let other = LibraryMarksServerStub()
        other.setSeriesWorks(works)
        other.setContinuing([Self.listed(1, .inProgress)])
        try await device.changeAddress(to: other)

        try await device.refresh(.ofTheSource)
        #expect(other.seriesDetailQueries.count == 1)
        #expect(device.row == ["1-1"])

        other.resetLogs()
        try await device.refresh(.ofTheSource)
        #expect(other.seriesDetailQueries.isEmpty)

        device.env.markVolume(try device.volume(1), completed: false)
        await device.env.waitForPendingProgressSyncs()
        #expect(device.row.isEmpty)
    }

    /// The list is shorter once a card is overtaken, and would then seem to have been given whole.
    @Test func aFullListIsKnownByTheCardsThatCame() async throws {
        let device = try await Device(series: [Self.works(.finished, .unread), Self.works(.inProgress, of: 2)])
        // Read before the oldest card of the list, so that the list says nothing about it.
        try device.readPart(ofVolume: 1, of: 2, at: 100)
        device.server.setContinuing([Self.listed(2)] + (3...21).map { Self.listed($0, .inProgress, at: 200) })
        let gate = CatalogServer.Gate()
        device.server.setAfterHomeRead { gate.pass() }
        try await device.refreshOnly(.ofTheSource)
        await gate.reached()
        device.env.markVolume(try device.volume(2), completed: true)
        gate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(!device.asked.contains(2))
    }

    /// A reader can open while the list is on its way.
    @Test func theSeriesOpenedDuringTheRequestIsNotAskedFor() async throws {
        let device = try await Device(series: [Self.works(.unread, .unread)])
        device.server.setSeriesWorks(Self.works(.finished, .unread))
        device.server.setContinuing([Self.listed(1, .inProgress)])
        let gate = CatalogServer.Gate()
        device.server.setAfterHomeRead { gate.pass() }
        try await device.refreshOnly(.ofTheSource)
        await gate.reached()
        device.env.activeReaderSession = device.env.makeReaderSession(volume: try device.volume(1))
        gate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(device.asked == [])
    }

    /// The list of the round that was replaced would be fetched for nothing.
    @Test func aRoundThatIsReplacedBeforeItBeginsFetchesNoList() async throws {
        let device = try await Self.deviceWithAList()
        device.env.startNextVolumeRound(of: device.source)
        device.env.startNextVolumeRound(of: device.source)
        await device.env.waitForPendingProgressSyncs()
        #expect(device.listsAsked == 1)
    }

    enum NoList: CaseIterable {
        case notFound, withoutTheFields, empty
    }

    @Test(arguments: NoList.allCases)
    func anOlderServerIsAskedAsBefore(answer: NoList) async throws {
        let device = try await Device(series: [Self.works(.finished, .unread), Self.works(.finished, .unread, of: 2)])
        try device.finish(1)
        device.server.setContinuing([Self.listed(2, of: 2)])
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["2-2", "1-2"])

        device.server.resetLogs()
        var card = Self.listed(2, of: 2)
        card.isOfOlderServer = true
        switch answer {
        case .notFound: device.server.setContinuing(nil)
        case .withoutTheFields: device.server.setContinuing([card])
        case .empty: device.server.setContinuing([])
        }
        // So that nothing but the list itself can draw the row again.
        device.server.setSeriesDetailStatus(500)
        try await device.refresh(.ofTheSource)
        #expect(device.asked == [1])
        #expect(device.row == ["1-2"])
        #expect(device.env.lastErrorMessage == nil)
    }

    @Test func aFailedListKeepsTheOldOneAndAsksAsBefore() async throws {
        let device = try await Device(series: [Self.works(.finished, .unread), Self.works(.finished, .unread, of: 2)])
        try device.finish(1)
        device.server.setContinuing([Self.listed(2, of: 2)])
        try await device.refresh(.ofTheSource)

        device.server.resetLogs()
        device.server.setHomeStatus(500)
        try await device.refresh(.ofTheSource)
        #expect(device.asked == [1])
        #expect(device.row == ["2-2", "1-2"])
        #expect(device.env.lastErrorMessage == nil)
    }

    // MARK: - What happens during the request

    @Test(arguments: Refresh.allCases)
    func aRefreshDoesNotWaitForTheList(refresh: Refresh) async throws {
        let device = try await Device(series: [Self.works(.finished, .unread)])
        device.server.setContinuing([Self.listed(2)])
        let gate = CatalogServer.Gate()
        device.server.setAfterHomeRead { gate.pass() }
        let underWay = RefreshUnderWay { try await device.refreshOnly(refresh) }
        await gate.reached()

        try await underWay.end().get()
        #expect(!device.env.isRefreshing)
        #expect(device.row.isEmpty)
        gate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(device.row == ["1-2"])
    }

    /// The list is from before volume 3 was begun, and has volume 2 as the next one. Volume 1 of series 2 is on it to
    /// show when it is stored.
    @Test(arguments: [true, false])
    func aTurnDuringTheRequestHoldsAgainstTheList(isSentFirst: Bool) async throws {
        try await holdsAgainstTheList(isSentFirst: isSentFirst) { device in
            device.env.saveProgress(
                ReadingProgress(
                    volumeID: device.volumeID(3), editionKey: "raw", pageIndex: 49, totalPages: 200, isCompleted: false,
                    updatedAt: Date()
                ),
                sourceID: device.source.id, seriesID: device.seriesID(), debounceSync: false
            )
        }
    }

    /// As with a turn, but volume 2 is marked as read.
    @Test(arguments: [true, false])
    func aMarkDuringTheRequestHoldsAgainstTheList(isSentFirst: Bool) async throws {
        try await holdsAgainstTheList(isSentFirst: isSentFirst) { device in
            device.env.markVolume(try device.volume(2), completed: true)
        }
    }

    private func holdsAgainstTheList(isSentFirst: Bool, _ change: (Device) throws -> Void) async throws {
        let device = try await Device(series: [Self.works(.finished, .unread, .unread), Self.works(.unread, of: 2)])
        device.server.setContinuing([Self.listed(2), Self.listed(1, of: 2, .inProgress)])
        // An answer for the series would put right what the list got wrong.
        device.server.setSeriesDetailStatus(500)
        let listGate = CatalogServer.Gate(), sendGate = CatalogServer.Gate()
        device.server.setAfterHomeRead { listGate.pass() }
        device.server.setBeforePutResponse { sendGate.pass() }
        device.server.setBeforeMarkResponse { _ in sendGate.pass() }
        try await device.refreshOnly(.ofTheSource)
        await listGate.reached()

        func isWaiting() throws -> Bool {
            try !device.env.progressStore.fetchUnsyncedProgress().isEmpty
                || device.env.catalogStore.hasPendingLibraryMark(volumeID: device.volumeID(2))
        }
        try change(device)
        await sendGate.reached()
        #expect(try isWaiting())
        if isSentFirst {
            sendGate.open()
            try await eventually("The change is not sent") { try !isWaiting() }
        }
        listGate.open()
        try await eventually("The list is not stored") { device.row.contains("2-1") }
        #expect(try isWaiting() == !isSentFirst)
        #expect(device.row == ["1-3", "2-1"])
        sendGate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(device.row == ["1-3", "2-1"])
    }

    enum Edit: CaseIterable {
        case newAddress, newName, deletion
    }

    /// The database refuses the cards of a source that is gone, so the deletion only holds that the user is not told of
    /// it. That the app itself writes nothing is seen with the new address and the new name.
    @Test(arguments: Edit.allCases, [true, false])
    func anEditDuringTheRequestWritesNothing(edit: Edit, isListEmpty: Bool) async throws {
        let device = try await Self.deviceWithAList()
        device.server.setContinuing(isListEmpty ? [] : [Self.listed(3)])
        let gate = CatalogServer.Gate()
        device.server.setAfterHomeRead { gate.pass() }
        try await device.refreshOnly(.ofTheSource)
        await gate.reached()

        let other = LibraryMarksServerStub()
        switch edit {
        case .newAddress:
            try await device.changeAddress(to: other)
        case .newName:
            _ = try await device.env.saveSource(
                existingID: device.source.id, kind: .taiyaku, name: "Renamed", baseURL: device.source.baseURL,
                sourceCredentials: nil
            )
        case .deletion:
            try device.env.deleteSource(device.source)
        }
        gate.open()
        await device.env.waitForPendingProgressSyncs()
        // A new name leaves the list that was there, and the others take it away.
        #expect(device.row == (edit == .newName ? ["1-2"] : []))
        #expect(device.asked == [])
        #expect(other.requests.isEmpty)
        #expect(device.env.lastErrorMessage == nil)
    }

    // MARK: - What happens after it

    enum Change: CaseIterable {
        case turn, markAsRead, markAsUnread
    }

    /// Offline, so that no answer can put the row right.
    @Test(arguments: Change.allCases)
    func whatIsDoneHereOvertakesTheStoredList(change: Change) async throws {
        let device = try await Self.deviceWithAList()
        device.server.setOffline(true)
        switch change {
        case .turn:
            device.env.saveProgress(
                ReadingProgress(
                    volumeID: device.volumeID(3), editionKey: "raw", pageIndex: 49, totalPages: 200, isCompleted: false,
                    updatedAt: Date()
                ),
                sourceID: device.source.id, seriesID: device.seriesID(), debounceSync: false
            )
            device.env.recordSeriesProgressChange(seriesID: device.seriesID())
        case .markAsRead:
            device.env.markVolume(try device.volume(2), completed: true)
        case .markAsUnread:
            device.env.markVolume(try device.volume(1), completed: false)
        }
        #expect(device.row == (change == .markAsUnread ? [] : ["1-3"]))
        await device.env.waitForPendingProgressSyncs()
    }

    /// What opening a volume finds on the server.
    struct Opening: CustomTestStringConvertible {
        /// The volume that is on the list: volume 1 as part-read, with volume 3 as up next, or volume 2 as up next.
        let listed: Int
        let opened: Int
        let found: ServerReadState
        /// A place in one that the device lacks leaves nothing here but the read state.
        var edition = "raw"
        let row: [String]

        var testDescription: String { "\(listed) listed, \(opened) found \(found.rawValue) in \(edition)" }
    }

    /// A finish in volume 3 makes volume 4 the next one, as it does when it is read here.
    @Test(arguments: [
        Opening(listed: 1, opened: 1, found: .unread, row: []),
        Opening(listed: 1, opened: 1, found: .inProgress, row: ["1-1", "1-3"]),
        Opening(listed: 1, opened: 1, found: .inProgress, edition: "lost", row: ["1-1", "1-3"]),
        Opening(listed: 2, opened: 2, found: .finished, edition: "lost", row: []),
        Opening(listed: 2, opened: 3, found: .inProgress, row: ["1-3"]),
        Opening(listed: 2, opened: 3, found: .finished, row: ["1-4"]),
        Opening(listed: 2, opened: 3, found: .finished, edition: "lost", row: []),
    ])
    func whatOpeningAVolumeFindsOvertakesTheListWhereTheyDiffer(opening: Opening) async throws {
        let isPartRead = opening.listed == 1
        let device = try await Device(series: [
            Self.works(isPartRead ? .inProgress : .finished, .unread, .unread, .unread),
        ])
        device.server.setContinuing(
            isPartRead ? [Self.listed(1, .inProgress), Self.listed(3, at: 200)] : [Self.listed(2)]
        )
        try await device.refresh(.ofTheSource)
        #expect(device.row == (isPartRead ? ["1-1", "1-3"] : ["1-2"]))

        if opening.found != .unread {
            device.server.setServerPosition(
                slug: "s1-v\(opening.opened)", edition: opening.edition, slot: 5,
                isCompleted: opening.found == .finished
            )
        }
        try await Self.open(opening.opened, on: device)
        #expect(try device.volume(opening.opened).serverReadState == opening.found)
        #expect(device.row == opening.row)
    }

    /// The device has volume 1 as the server has it, and only its place is new here. The list goes on with volume 3, where
    /// the device would suggest volume 2.
    @Test(arguments: [ServerReadState.finished, .inProgress], [false, true])
    func aFirstOpeningThatFindsNothingNewLeavesTheList(state: ServerReadState, isBook: Bool) async throws {
        // Page 6 of 200, which the server measures in a book by its text.
        let place = state == .inProgress ? ServerPlace(page: 6, percent: isBook ? 40 : 3) : nil
        let device = try await Device(series: [
            [Self.work(1, state, place: place, isBook: isBook), Self.work(2), Self.work(3)],
        ])
        device.server.setServerPosition(slug: "s1-v1", slot: 5, isCompleted: state == .finished)
        device.server.setContinuing([Self.listed(3)])
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["1-3"])

        try await Self.open(1, on: device)
        #expect(try device.volume(1).progress?.isCompleted == (state == .finished))
        #expect(device.row.contains("1-3"))
    }

    private static func open(_ number: Int, on device: Device) async throws {
        let volume = try device.volume(number)
        _ = try await device.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        device.env.reloadFromStore()
    }

    /// The device has the volume as unread, because the answer for its series never came. So nothing changes here.
    @Test func aListedVolumeThatIsFoundUnreadLosesItsCard() async throws {
        let device = try await Device(series: [Self.works(.unread)])
        device.server.setContinuing([Self.listed(1, .inProgress)])
        device.server.setSeriesDetailStatus(500)
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["1-1"])

        try await Self.open(1, on: device)
        #expect(device.row.isEmpty)
    }

    /// The list was made with the place in volume 3, and has volume 2 as the next one all the same.
    ///
    /// A place read here has the time of this device, and the server's own time comes back with it.
    @Test(arguments: [false, true], [false, true])
    func reopeningAVolumeThatHasNotChangedLeavesTheList(checkedSaves: Bool, isReadHere: Bool) async throws {
        let device = try await Device(series: [Self.works(.finished, .unread, .unread)], checkedSaves: checkedSaves)
        device.server.setServerPosition(slug: "s1-v3", slot: 49)
        if isReadHere {
            try device.readPart(ofVolume: 3, at: 1_000)
        } else {
            try await Self.open(3, on: device)
        }
        device.server.setContinuing([Self.listed(2)])
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["1-3", "1-2"])

        try await Self.open(3, on: device)
        #expect(device.row == ["1-3", "1-2"])
    }

    enum Taken: CaseIterable {
        /// From a server that does not name its saves, which the app can only compare by their time.
        case newerPosition
        case acceptedOffer
        /// An offer that is drawn replaces a position that was stored on opening, whatever is answered.
        case drawnOffer
    }

    /// Another device reads on in volume 3 while it is open here, and the reader asks the server again.
    @Test(arguments: Taken.allCases)
    func whatAnOpenReaderTakesFromTheServerOvertakesTheList(taken: Taken) async throws {
        let device = try await Device(
            series: [Self.works(.finished, .unread, .unread)], checkedSaves: taken != .newerPosition
        )
        if taken == .drawnOffer {
            device.server.setServerPosition(slug: "s1-v3", slot: 5)
        }
        try await Self.open(3, on: device)
        device.server.setContinuing([Self.listed(2)])
        try await device.refresh(.ofTheSource)
        #expect(device.row == (taken == .drawnOffer ? ["1-3", "1-2"] : ["1-2"]))

        device.server.setServerPosition(slug: "s1-v3", slot: 50)
        let reader = UUID()
        device.env.holdProgress(volumeID: device.volumeID(3), owner: reader)
        let reading = try #require(
            await device.env.readServerPosition(for: try device.volume(3), editionKey: "raw", owner: reader)
        )
        guard case .newer(let position) = reading.answer else {
            Issue.record("The position is no news: \(reading.answer)")
            return
        }
        switch taken {
        case .newerPosition:
            device.env.keepServerPosition(position, owner: reader)
        case .acceptedOffer:
            let offer = try #require(reading.pendingOffer)
            device.env.recordOfferDrawn(offer)
            device.env.acceptCheckedOffer(offer, preservingExactBookLocator: nil)
        case .drawnOffer:
            device.env.recordOfferDrawn(try #require(reading.pendingOffer))
        }
        #expect(try device.volume(3).progress?.pageIndex == position.pageIndex)
        device.env.reloadFromStore()
        #expect(device.row == ["1-3"])
    }
}
