import Foundation
import GRDB
import Testing
@testable import CoreModels
@testable import Storage

/// How the list of works to go on with that a Taiyaku server gives comes into `fetchContinueReading` (O1081). Without
/// one the row has its tests in `ContinueNextVolumeStorageTests`.
struct ServerContinueStorageTests {
    private static let server = Source(id: "taiyaku", kind: .taiyaku, name: "Server")
    private static let otherServer = Source(id: "taiyaku-2", kind: .taiyaku, name: "Other server")

    private let database: DatabaseManager
    private let catalog: CatalogStore
    private let progress: ProgressStore

    init() throws {
        database = try DatabaseManager.inMemory()
        catalog = CatalogStore(database: database)
        progress = ProgressStore(database: database)
        try catalog.upsertSources([Self.server, Self.otherServer])
    }

    private static func series(_ name: String, in source: Source = server, volumeCount: Int = 3) -> Series {
        Series(id: "series-\(name)", sourceID: source.id, title: name, volumeCount: volumeCount, unreadCount: 3)
    }

    private static func volume(
        _ name: String,
        _ number: Int,
        in source: Source = server,
        mediaKind: MediaKind = .comic,
        state: ServerReadState? = nil,
        place: ServerPlace? = nil
    ) -> Volume {
        Volume(
            id: "\(name)\(number)",
            sourceID: source.id,
            seriesID: "series-\(name)",
            title: "\(name) \(number)",
            volumeNumber: Double(number),
            mediaKind: mediaKind,
            remoteWorkID: Int64(number),
            serverReadState: state,
            serverPlace: place
        )
    }

    /// Stores a series with volumes 1 to 3, called "A1" to "A3" for a series "A".
    private func store(
        _ name: String,
        in source: Source = server,
        states: [Int: ServerReadState] = [:],
        places: [Int: ServerPlace] = [:],
        volumeCount: Int = 3
    ) throws {
        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [Self.series(name, in: source, volumeCount: volumeCount)],
            volumes: (1...3).map { Self.volume(name, $0, in: source, state: states[$0], place: places[$0]) },
            pruneMissing: false
        )
    }

    private func read(_ volumeID: String, at time: TimeInterval, finished: Bool = false, needsSync: Bool = false) throws {
        try progress.saveProgress(
            ReadingProgress(
                volumeID: volumeID, editionKey: "default", pageIndex: finished ? 19 : 4, totalPages: 20,
                isCompleted: finished, updatedAt: Date(timeIntervalSince1970: time)
            ),
            needsSync: needsSync
        )
    }

    /// The server's card of a volume that `store` names.
    private static func partRead(_ volumeID: String, at time: TimeInterval, place: ServerPlace? = nil) -> ServerContinueCard {
        ServerContinueCard(
            volumeID: volumeID, seriesID: "series-\(volumeID.dropLast())", date: Date(timeIntervalSince1970: time),
            isUpNext: false, place: place
        )
    }

    private static func upNext(_ volumeID: String, at time: TimeInterval) -> ServerContinueCard {
        ServerContinueCard(
            volumeID: volumeID, seriesID: "series-\(volumeID.dropLast())", date: Date(timeIntervalSince1970: time),
            isUpNext: true, place: nil
        )
    }

    @discardableResult
    private func list(
        _ cards: ServerContinueCard...,
        from source: Source = server,
        changed changedVolumeIDs: Set<String> = []
    ) throws -> Bool {
        try catalog.replaceServerContinue(cards, sourceID: source.id, changedVolumeIDs: changedVolumeIDs)
    }

    private func row() throws -> [String] {
        try catalog.fetchContinueReading().map(\.id)
    }

    @Test func aListedVolumeComesUpWithoutAReadHere() throws {
        try store("A")
        try store("B")
        let place = ServerPlace(page: 19, percent: 40)
        try list(Self.partRead("B1", at: 30, place: place), Self.upNext("A2", at: 20))
        #expect(try row() == ["B1", "A2"])

        let places = try database.dbQueue.read { db in
            try Row.fetchAll(db, sql: "SELECT placePage, placePercent FROM server_continue ORDER BY volumeID")
        }
        #expect(places == [["placePage": nil, "placePercent": nil], ["placePage": 19, "placePercent": 40]])
    }

    /// A book in no series has a card all the same, and holds back no other series.
    @Test func aListedBookInNoSeriesComesUp() throws {
        var book = Self.series("B")
        book.itemKind = .book
        try catalog.upsertCatalog(sourceID: Self.server.id, series: [book], volumes: [Self.volume("B", 1)])
        try store("A")
        try read("A1", at: 10, finished: true)
        try list(
            ServerContinueCard(
                volumeID: "B1", seriesID: nil, date: Date(timeIntervalSince1970: 20), isUpNext: false, place: nil
            )
        )
        #expect(try row() == ["B1", "A2"])

        try catalog.overtakeServerContinue(volumeID: "B1")
        #expect(try row() == ["A2"])
    }

    @Test func everyPartReadVolumeOfASeriesComesUp() throws {
        try store("A")
        try list(Self.upNext("A3", at: 20), Self.partRead("A1", at: 10))
        #expect(try row() == ["A3", "A1"])
    }

    @Test func aVolumeInBothHasOneCardWithTheLaterDate() throws {
        try store("A")
        try store("B")
        try read("A1", at: 10)
        try read("B1", at: 20)
        try list(Self.partRead("A1", at: 30))
        #expect(try row() == ["A1", "B1"])
        #expect(try catalog.fetchContinueReading().first?.progress?.pageIndex == 4)

        try list(Self.partRead("B1", at: 5))
        #expect(try row() == ["B1", "A1"])
    }

    /// The row looks for older series until it is full, and it is not when a volume was counted twice.
    @Test func aVolumeInBothTakesOnePlaceOfTheRow() throws {
        for name in ["A", "B", "C"] {
            try store(name)
        }
        try read("A1", at: 30)
        try list(Self.partRead("A1", at: 25))
        // Nothing is left to read here, so the series has no card.
        try read("B3", at: 20, finished: true)
        try read("C1", at: 10, finished: true)
        #expect(try catalog.fetchContinueReading(limit: 2).map(\.id) == ["A1", "C2"])
    }

    /// The device can find a volume by itself that the list has too, once the list no longer decides for the series.
    @Test func aSuggestedVolumeThatIsListedHasOneCard() throws {
        try store("A", states: [2: .inProgress])
        try store("B")
        try list(Self.partRead("A2", at: 10))
        try read("B1", at: 20)
        try read("A1", at: 30, finished: true)
        try catalog.overtakeServerContinue(volumeID: "A1")
        #expect(try row() == ["A2", "B1"])
    }

    @Test func theListDecidesTheNextVolume() throws {
        try store("A")
        try read("A1", at: 10, finished: true)
        try list(Self.upNext("A3", at: 10))
        #expect(try row() == ["A3"])
    }

    @Test func aSeriesTheListLacksKeepsItsSuggestion() throws {
        try store("A")
        try store("B")
        try read("A1", at: 10, finished: true)
        try list(Self.partRead("B1", at: 20))
        #expect(try row() == ["B1", "A2"])
    }

    @Test func whatIsDoneHereOvertakesTheList() throws {
        try store("A")
        try store("B")
        try list(Self.upNext("B2", at: 40), Self.upNext("A2", at: 20), Self.partRead("A1", at: 10))
        try read("A2", at: 30, finished: true)
        try catalog.overtakeServerContinue(volumeID: "A2")
        // The other part-read volume keeps its card, and another series all of them.
        #expect(try row() == ["B2", "A3", "A1"])
    }

    /// The volume read here need not be on the list for its series to have moved on.
    @Test func aVolumeOffTheListOvertakesTheNextOfItsSeries() throws {
        try store("A")
        try list(Self.upNext("A2", at: 20))
        try read("A1", at: 30)
        try catalog.overtakeServerContinue(volumeID: "A1")
        #expect(try row() == ["A1"])
    }

    enum FirstPlace: CaseIterable {
        case finished, samePage, pageNotTold
        case finishedSince, begunSince, otherPage

        /// How the volume was stored before, with the server's page.
        var stored: (ServerReadState, page: Int?) {
            switch self {
            case .finished: (.finished, nil)
            case .samePage: (.inProgress, 5)
            case .pageNotTold: (.inProgress, nil)
            case .finishedSince: (.inProgress, 5)
            case .begunSince: (.unread, nil)
            case .otherPage: (.inProgress, 4)
            }
        }
    }

    /// The first opening of a volume stores the place that the server has, on page 5 or at the end. The list has another
    /// next volume than the device would suggest, and a later date than the place.
    @Test(arguments: FirstPlace.allCases)
    func onlyAFirstPlaceThatTellsSomethingNewOvertakesTheList(place: FirstPlace) throws {
        let (state, page) = place.stored
        // The percent is no page of this device's, as a book's is not.
        try store("A", states: [1: state], places: page.map { [1: ServerPlace(page: $0, percent: 90)] } ?? [:])
        try list(Self.upNext("A3", at: 20))
        let before = try #require(try catalog.fetchVolume(id: "A1"))
        try read("A1", at: 10, finished: place == .finished || place == .finishedSince)
        try catalog.overtakeServerContinue(byNewsOf: before)
        let expected = switch place {
        case .finished: ["A3"]
        case .samePage, .pageNotTold: ["A3", "A1"]
        case .finishedSince: ["A2"]
        case .begunSince, .otherPage: ["A1"]
        }
        #expect(try row() == expected)
    }

    enum Moved: CaseIterable { case theNextVolume, theOneRead }

    /// The list and the device can have a volume under different series.
    @Test(arguments: Moved.allCases)
    func aVolumeStoredUnderAnotherSeriesIsOvertakenToo(moved: Moved) throws {
        try store("A")
        try store("New")
        func card(_ volumeID: String, at time: TimeInterval, isUpNext: Bool, isMoved: Bool) -> ServerContinueCard {
            ServerContinueCard(
                volumeID: volumeID, seriesID: isMoved ? "series-New" : "series-A",
                date: Date(timeIntervalSince1970: time), isUpNext: isUpNext, place: nil
            )
        }
        let nextOfA = card("A3", at: 20, isUpNext: true, isMoved: moved == .theNextVolume)
        let partRead = card("A1", at: 10, isUpNext: false, isMoved: moved == .theOneRead)
        switch moved {
        case .theNextVolume:
            try list(nextOfA, partRead)
            #expect(try row() == ["A3", "A1"])
        case .theOneRead:
            // What is next in either series went by this volume.
            try list(nextOfA, Self.upNext("New2", at: 15), partRead)
            #expect(try row() == ["A3", "New2", "A1"])
        }

        try read("A1", at: 30, finished: true)
        try catalog.overtakeServerContinue(volumeID: "A1")
        #expect(try row() == ["A2"])
    }

    enum Change: CaseIterable { case unsyncedPlace, pendingMark, confirmedSinceAsked }

    @Test(arguments: Change.allCases)
    func aListOlderThanAChangeHereDoesNotBringItBack(change: Change) throws {
        try store("A")
        var changed: Set<String> = []
        switch change {
        case .unsyncedPlace:
            try read("A2", at: 30, finished: true, needsSync: true)
        case .pendingMark, .confirmedSinceAsked:
            // A mark leaves no place that would hide the volume.
            try catalog.setServerReadState(.finished, forVolumeID: "A2")
            try catalog.setReadHere(Date(timeIntervalSince1970: 30), forVolumeID: "A2")
            if change == .pendingMark {
                try catalog.upsertPendingLibraryMark(
                    PendingLibraryMark(volumeID: "A2", sourceID: Self.server.id, remoteWorkID: 2, action: .read)
                )
            } else {
                changed = ["A2"]
            }
        }
        try list(Self.partRead("A2", at: 20), changed: changed)
        #expect(try row() == ["A3"])

        // Nor does another volume of the series on that list decide which one is next.
        try list(Self.partRead("A2", at: 20), Self.partRead("A1", at: 10), changed: changed)
        #expect(try row() == ["A3", "A1"])
    }

    @Test func aVolumeFinishedHereByItsPlaceIsNotShown() throws {
        try store("A")
        try read("A1", at: 10, finished: true)
        try list(Self.partRead("A1", at: 20))
        #expect(try row() == ["A2"])
    }

    @Test func aListedVolumeThatIsNotStoredHidesNothing() throws {
        try store("A")
        try read("A1", at: 10, finished: true)
        try list(Self.upNext("A4", at: 20))
        #expect(try row() == ["A2"])
    }

    @Test func theFiltersHoldBackListedCards() async throws {
        let groups = [1, 2].map {
            TaiyakuLibraryGroup(
                id: TaiyakuLibraryGroup.id(sourceID: Self.server.id, remoteID: $0), sourceID: Self.server.id,
                remoteID: $0, name: "Group \($0)", position: $0
            )
        }
        let libraries = groups.map {
            TaiyakuLibrary(
                id: "library-\($0.remoteID)", sourceID: Self.server.id, remoteID: $0.remoteID,
                name: "Library \($0.remoteID)", scanned: true, sortOrder: $0.remoteID, groupID: $0.id
            )
        }
        let volumes = (1...3).map { Self.volume("A", $0) } + [Self.volume("B", 1, mediaKind: .epub)]
        try await catalog.upsertTaiyakuCatalog(
            sourceID: Self.server.id,
            series: [Self.series("A"), Self.series("B")],
            volumes: volumes,
            libraries: libraries,
            seriesMemberships: [(0, "A"), (1, "A"), (1, "B")].map {
                TaiyakuLibrarySeriesMembership(
                    libraryID: libraries[$0.0].id, seriesID: "series-\($0.1)", sourceID: Self.server.id,
                    volumeCount: 3, unreadCount: 3
                )
            },
            volumeMemberships: [(0, "A1"), (0, "A2"), (1, "A3"), (1, "B1")].map {
                TaiyakuLibraryVolumeMembership(libraryID: libraries[$0.0].id, volumeID: $0.1, sourceID: Self.server.id)
            },
            groups: groups
        )
        try read("A1", at: 10, finished: true)
        try list(Self.partRead("B1", at: 30), Self.upNext("A3", at: 20))

        // A series whose listed card is held back gets no other card.
        #expect(try catalog.fetchContinueReading(taiyakuLibraryID: libraries[0].id).isEmpty)
        #expect(try catalog.fetchContinueReading(taiyakuGroupID: groups[0].id).isEmpty)
        #expect(try catalog.fetchContinueReading(taiyakuLibraryID: libraries[1].id).map(\.id) == ["A3"])
        #expect(try catalog.fetchContinueReading(taiyakuGroupID: groups[1].id).map(\.id) == ["A3"])
        #expect(try catalog.fetchContinueReading(sourceID: Self.server.id).map(\.id) == ["A3"])
        #expect(try catalog.fetchContinueReading(sourceID: Self.otherServer.id).isEmpty)

        #expect(try catalog.fetchContinueReading(includeEPUB: false).map(\.id) == ["A3"])
        #expect(try catalog.fetchContinueReading(includeEPUB: true).map(\.id) == ["B1", "A3"])

        #expect(try catalog.fetchContinueReading(statusFilter: .downloaded).isEmpty)
        try DownloadStore(database: database).updateState(
            sourceID: Self.server.id, volumeID: "A3", editionKey: "default",
            state: .completed(localPath: "A3.cbz", byteSize: 1)
        )
        #expect(try catalog.fetchContinueReading(statusFilter: .downloaded).map(\.id) == ["A3"])
    }

    /// Cards of all kinds are mixed, volumes with two of them too, so that each length ends in another place.
    @Test func theRowHoldsTwentyWithTheList() throws {
        var cards: [ServerContinueCard] = []
        for index in 0..<40 {
            // The IDs go against the order in which the series are stored.
            let name = "S\(90 - index)-"
            try store(name)
            let time = Double(100 - index / 5)
            switch index % 4 {
            case 0:
                cards.append(Self.partRead(name + "1", at: time))
            case 1:
                try read(name + "1", at: time)
                cards.append(Self.partRead(name + "1", at: time - 3))
            case 2:
                try read(name + "1", at: time, finished: true)
            default:
                try read(name + "1", at: time, finished: true)
                cards.append(Self.upNext(name + "3", at: time))
            }
        }
        try catalog.replaceServerContinue(cards, sourceID: Self.server.id, changedVolumeIDs: [])

        let whole = try catalog.fetchContinueReading(limit: 1_000).map(\.id)
        #expect(whole.count == 40)
        #expect(Set(whole).count == 40)
        #expect(try row() == Array(whole.prefix(20)))
        for limit in 1...41 {
            #expect(try catalog.fetchContinueReading(limit: limit).map(\.id) == Array(whole.prefix(limit)), "limit \(limit)")
        }
    }

    @Test func aNewListReplacesOnlyThatOfItsSource() throws {
        try store("A")
        try store("B")
        try store("C", in: Self.otherServer)
        try list(Self.partRead("A1", at: 30))
        try list(Self.partRead("C1", at: 10), from: Self.otherServer)
        #expect(try row() == ["A1", "C1"])

        // A volume of the other source is no news for this list.
        try list(Self.partRead("B1", at: 20), changed: ["C1"])
        #expect(try row() == ["B1", "C1"])
        try list()
        #expect(try row() == ["C1"])
    }

    @Test func onlyAListThatDiffersIsToldAsNew() throws {
        try store("A")
        try store("B")
        try store("C", in: Self.otherServer)
        try list(Self.upNext("C2", at: 15), from: Self.otherServer)
        let next = Self.upNext("A2", at: 20)
        let partRead = Self.partRead("B1", at: 10, place: ServerPlace(page: 5, percent: 25))
        #expect(try !list())
        #expect(try list(next, partRead))
        #expect(try !list(next, partRead))
        #expect(try !list(partRead, next))

        #expect(try list(next, partRead, changed: ["A1"]))
        #expect(try row() == ["C2", "B1"])
        #expect(try !list(next, partRead, changed: ["A1"]))
        // The volume stays, and only its say in the next one of its series goes.
        #expect(try list(next, partRead, changed: ["A1", "B2"]))
        #expect(try !list(next, partRead, changed: ["A1", "B2"]))

        #expect(try list(next, partRead))
        #expect(try list(next, Self.partRead("B1", at: 11, place: partRead.place)))
        #expect(try list(next, Self.partRead("B1", at: 11, place: ServerPlace(page: 6, percent: 25))))
        #expect(try list())
        #expect(try !list())
    }

    /// A refresh stores the books in no series with their states, and the list after it can fail to come.
    @Test(arguments: [ServerReadState.inProgress, .finished])
    func aBookFinishedElsewhereLeavesTheRowWithTheRefresh(state: ServerReadState) async throws {
        var book = Self.series("B")
        book.itemKind = .book
        try catalog.upsertCatalog(
            sourceID: Self.server.id, series: [book], volumes: [Self.volume("B", 1, state: .inProgress)]
        )
        try list(
            ServerContinueCard(
                volumeID: "B1", seriesID: nil, date: Date(timeIntervalSince1970: 20), isUpNext: false, place: nil
            )
        )
        #expect(try row() == ["B1"])
        try await catalog.upsertTaiyakuCatalog(
            sourceID: Self.server.id, series: [book], volumes: [Self.volume("B", 1, state: state)],
            libraries: [], seriesMemberships: [], volumeMemberships: []
        )
        #expect(try row() == (state == .finished ? [] : ["B1"]))
    }

    @Test(arguments: [true, false])
    func aNewAccountForgetsTheList(clearRemoteWorkIDs: Bool) throws {
        try store("A")
        try store("C", in: Self.otherServer)
        try list(Self.partRead("A1", at: 20))
        try list(Self.partRead("C1", at: 10), from: Self.otherServer)

        try catalog.clearServerReadState(forSourceID: Self.server.id, clearRemoteWorkIDs: clearRemoteWorkIDs)
        #expect(try row() == ["C1"])
    }

    @Test func aNewerAnswerForASeriesOvertakesTheList() throws {
        func answer(_ states: ServerReadState...) throws {
            try catalog.upsertSeriesDetail(
                sourceID: Self.server.id,
                series: Self.series("A"),
                volumes: states.enumerated().map { Self.volume("A", $0.offset + 1, state: $0.element) }
            )
        }
        try store("A")
        try list(Self.partRead("A1", at: 10))
        try answer(.inProgress, .unread, .unread)
        #expect(try row() == ["A1"])
        try answer(.unread, .unread, .unread)
        #expect(try row().isEmpty)

        try list(Self.upNext("A2", at: 10))
        try answer(.finished, .unread, .unread)
        #expect(try row() == ["A2"])
        try answer(.finished, .inProgress, .unread)
        #expect(try row().isEmpty)
    }

    /// Of a series in two libraries each library answers for its own volumes, and what is stored of the others can be
    /// older than the list.
    @Test func anAnswerSaysNothingOfAVolumeItLacks() async throws {
        let library = TaiyakuLibrary(
            id: "library-1", sourceID: Self.server.id, remoteID: 1, name: "Library", scanned: true, sortOrder: 0
        )
        try await catalog.upsertTaiyakuCatalog(
            sourceID: Self.server.id, series: [Self.series("A")], volumes: [Self.volume("A", 1, state: .unread)],
            libraries: [library], seriesMemberships: [], volumeMemberships: []
        )
        try list(Self.partRead("A1", at: 10))
        try catalog.upsertSeriesDetail(
            sourceID: Self.server.id, series: Self.series("A"), volumes: [Self.volume("A", 2, state: .unread)],
            taiyakuLibraryID: library.id
        )
        #expect(try row() == ["A1"])
    }

    // MARK: - Which series are asked for

    /// The titles of the series to ask for after a list that is complete, or that reaches back to `oldest`.
    private func asked(
        since oldest: Date? = nil,
        except openSeriesID: String? = nil,
        limit: Int = 20
    ) throws -> [String] {
        try catalog.seriesToAskAfterServerList(
            sourceID: Self.server.id, listReachesBackTo: oldest, except: openSeriesID, limit: limit
        ).map(\.title)
    }

    @Test func nothingIsAskedForWhereListAndDeviceAgree() throws {
        let place = ServerPlace(page: 9, percent: 40)
        try store("A", states: [1: .inProgress, 2: .unread], places: [1: place])
        try store("B", states: [1: .finished, 2: .unread])
        try read("B1", at: 20, finished: true)
        try list(Self.partRead("A1", at: 30, place: place), Self.upNext("B2", at: 20))
        #expect(try row() == ["A1", "B2"])
        #expect(try asked().isEmpty)
    }

    enum Difference: CaseIterable { case notStored, unreadHere, finishedHere, otherPage, otherPercent }

    @Test(arguments: Difference.allCases)
    func aListedVolumeThatDiffersIsAskedFor(difference: Difference) throws {
        try store("A", states: [1: .unread, 2: .finished, 3: .inProgress], places: [3: ServerPlace(page: 3, percent: 10)])
        switch difference {
        case .notStored: try list(Self.upNext("A4", at: 10))
        case .unreadHere: try list(Self.partRead("A1", at: 10))
        case .finishedHere: try list(Self.upNext("A2", at: 10))
        case .otherPage: try list(Self.partRead("A3", at: 10, place: ServerPlace(page: 9, percent: 10)))
        case .otherPercent: try list(Self.partRead("A3", at: 10, place: ServerPlace(page: 3, percent: 40)))
        }
        #expect(try asked() == ["A"])
    }

    @Test func aPlaceOfThisDeviceIsNotComparedWithTheListedOne() throws {
        try store("A", states: [1: .inProgress], places: [1: ServerPlace(page: 3, percent: 10)])
        try read("A1", at: 10)
        try list(Self.partRead("A1", at: 10, place: ServerPlace(page: 9, percent: 40)))
        #expect(try asked().isEmpty)
    }

    /// Without the ID, Mark as Unread leaves the volume in the row (O1061). A new address takes it away, and only an answer
    /// for the series brings it back.
    @Test(arguments: [true, false])
    func aListedVolumeThatAMarkCannotNameIsAskedFor(isReadHere: Bool) throws {
        let place = ServerPlace(page: 3, percent: 10)
        func answer() throws { try store("A", states: [1: .inProgress], places: [1: place]) }
        try answer()
        if isReadHere { try read("A1", at: 10) }
        try list(Self.partRead("A1", at: 10, place: place))
        #expect(try asked().isEmpty)

        try database.dbQueue.write { try $0.execute(sql: "UPDATE volumes SET remoteWorkID = NULL") }
        #expect(try asked() == ["A"])
        try answer()
        #expect(try asked().isEmpty)
    }

    /// The place decides over whatever the server answers for the volume.
    @Test func aFinishedPlaceOfThisDeviceIsNotAskedFor() throws {
        try store("A")
        try read("A3", at: 10, finished: true)
        try list(Self.partRead("A3", at: 20))
        #expect(try asked().isEmpty)
    }

    /// The finished volume shows no card, so the device suggests the one after it, which can be finished elsewhere.
    @Test func theSuggestionAfterAFinishedPlaceIsAskedFor() throws {
        try store("A")
        try read("A1", at: 10, finished: true)
        try list(Self.partRead("A1", at: 20))
        #expect(try row() == ["A2"])
        #expect(try asked() == ["A"])
    }

    /// An answer that has the volume as unread deletes its place.
    @Test(arguments: [true, false])
    func aPlaceOfAVolumeListedAsUpNextIsAskedFor(finished: Bool) throws {
        try store("A", states: [3: .unread])
        try read("A3", at: 10, finished: finished)
        try list(Self.upNext("A3", at: 20))
        #expect(try asked() == ["A"])
    }

    enum DeviceCard: CaseIterable { case partRead, suggestion, partReadElsewhere }

    /// Gives the series "A" one card of the device that the server was told of.
    private func showCard(_ card: DeviceCard, at time: TimeInterval) throws {
        try store("A", states: card == .partReadElsewhere ? [2: .inProgress] : [:])
        try read("A1", at: time, finished: card != .partRead)
        #expect(try row().first { $0.hasPrefix("A") } == (card == .partRead ? "A1" : "A2"))
    }

    @Test(arguments: DeviceCard.allCases)
    func aCardTheListLacksIsAskedFor(card: DeviceCard) throws {
        try showCard(card, at: 10)
        try store("B", states: [1: .inProgress])
        try list(Self.partRead("B1", at: 20))
        #expect(try asked() == ["A"])
    }

    /// Twenty cards that the device agrees with, dated 100 and later, the oldest last.
    private func fullList() throws -> [ServerContinueCard] {
        try (0..<20).map { index in
            try store("L\(index)-", states: [1: .inProgress])
            return Self.partRead("L\(index)-1", at: Double(119 - index))
        }
    }

    @Test(arguments: DeviceCard.allCases)
    func aCardOlderThanAFullListIsNotAskedFor(card: DeviceCard) throws {
        let cards = try fullList()
        try catalog.replaceServerContinue(cards, sourceID: Self.server.id, changedVolumeIDs: [])
        let oldest = CatalogStore.reach(ofServerList: cards)
        try showCard(card, at: 100)
        #expect(try asked(since: oldest).isEmpty)
        try read("A1", at: 101, finished: card != .partRead)
        #expect(try asked(since: oldest) == ["A"])
    }

    /// The stored list is shorter by then, and reaches less far back.
    @Test(arguments: DeviceCard.allCases)
    func anOvertakenCardDoesNotMakeAFullListShort(card: DeviceCard) throws {
        let cards = try fullList()
        let overtaken = try #require(cards.last?.volumeID)
        try catalog.replaceServerContinue(cards, sourceID: Self.server.id, changedVolumeIDs: [overtaken])
        try showCard(card, at: 99)
        #expect(try asked(since: CatalogStore.reach(ofServerList: cards)).isEmpty)
    }

    @Test func aListReachesBackToItsOldestCardOnceItIsFull() {
        let cards = (1...21).map { Self.partRead("A\($0)", at: Double($0 * 7 % 23)) }
        #expect(CatalogStore.reach(ofServerList: []) == nil)
        #expect(CatalogStore.reach(ofServerList: Array(cards.prefix(19))) == nil)
        #expect(CatalogStore.reach(ofServerList: Array(cards.prefix(20))) == Date(timeIntervalSince1970: 1))
        #expect(CatalogStore.reach(ofServerList: cards) == Date(timeIntervalSince1970: 1))
    }

    enum Unsent: CaseIterable { case place, finishedPlace, mark }

    @Test(arguments: Unsent.allCases)
    func whatIsStillToBeSentIsNotAskedFor(unsent: Unsent) throws {
        try store("A")
        switch unsent {
        case .place: try read("A1", at: 10, needsSync: true)
        case .finishedPlace: try read("A1", at: 10, finished: true, needsSync: true)
        case .mark: try markRead("A1", at: 10)
        }
        try list()
        #expect(try row() == [unsent == .place ? "A1" : "A2"])
        #expect(try asked().isEmpty)

        // The server knows of another part-read volume of the series, and does not list it.
        try read("A3", at: 5)
        #expect(try asked() == ["A"])
    }

    /// Marks a volume read, with the mark still to be sent.
    private func markRead(_ volumeID: String, at time: TimeInterval) throws {
        try catalog.setServerReadState(.finished, forVolumeID: volumeID)
        try catalog.setReadHere(Date(timeIntervalSince1970: time), forVolumeID: volumeID)
        try catalog.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: volumeID, sourceID: Self.server.id, remoteWorkID: 1, action: .read)
        )
    }

    /// The device goes on by its own order where the server has another, and an answer would not change that.
    @Test func aSeriesTheListDecidesIsNotAskedForItsSuggestion() throws {
        try store("A", states: [1: .finished, 3: .unread])
        try read("A1", at: 10, finished: true)
        try list(Self.upNext("A3", at: 10))
        #expect(try asked().isEmpty)
    }

    /// Once another volume of the series is ahead of the list, the device finds the listed one by itself.
    @Test func aSuggestionThatIsListedIsNotAskedFor() throws {
        try store("A", states: [2: .inProgress])
        try read("A1", at: 20, finished: true)
        try list(Self.partRead("A2", at: 10), changed: ["A1"])
        #expect(try row() == ["A2"])
        #expect(try asked().isEmpty)
    }

    @Test func aSeriesReadToItsEndIsAskedForByTheCount() throws {
        for (name, volumeCount) in [("A", 4), ("B", 3)] {
            try store(name, volumeCount: volumeCount)
            try markRead(name + "3", at: 10)
        }
        try list()
        // The mark waits, and would otherwise hide the new volume.
        #expect(try asked() == ["A"])
        #expect(try asked(since: Date(timeIntervalSince1970: 50)) == ["A"])
    }

    @Test func theSeriesInTheReaderAndStandaloneBooksAreLeftOut() throws {
        for name in ["A", "B"] {
            try store(name)
        }
        try store("C", in: Self.otherServer)
        var book = Self.series("D")
        book.itemKind = .book
        try catalog.upsertCatalog(
            sourceID: Self.server.id, series: [book], volumes: [Self.volume("D", 1)], pruneMissing: false
        )
        // "A" differs from the list, and the others have a card that it lacks.
        for name in ["B", "C", "D"] {
            try read(name + "1", at: 10, finished: name == "C")
        }
        try list(Self.partRead("A1", at: 20), Self.partRead("D2", at: 20))
        #expect(try asked() == ["A", "B"])
        #expect(try asked(except: "series-A") == ["B"])
        #expect(try asked(except: "series-B") == ["A"])
    }

    @Test func twentyAtMostAndEachOnce() throws {
        var cards: [ServerContinueCard] = []
        for index in 0..<15 {
            // Listed with two volumes that differ, and read here too, the oldest first.
            try store("L\(index)-")
            try read("L\(index)-3", at: Double(200 + index))
            cards.append(Self.partRead("L\(index)-1", at: Double(index)))
            cards.append(Self.partRead("L\(index)-2", at: Double(100 - index)))
            try store("R\(index)-")
            try read("R\(index)-1", at: Double(300 + index))
        }
        try catalog.replaceServerContinue(cards, sourceID: Self.server.id, changedVolumeIDs: [])

        let whole = (0..<15).map { "L\($0)-" } + (0..<15).reversed().map { "R\($0)-" }
        #expect(try asked() == Array(whole.prefix(20)))
        for limit in [0, 1, 14, 15, 16, 29, 30, 31] {
            #expect(try asked(limit: limit) == Array(whole.prefix(limit)), "limit \(limit)")
        }
    }

    @Test func theMigrationAddsTheTable() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-v24-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // A database can already have the table; adding it twice would fail the migration.
        for hasTable in [false, true] {
            let dbURL = tempDir.appendingPathComponent("pre-v24-\(hasTable).sqlite")
            do {
                let db = try DatabaseManager.onDisk(url: dbURL)
                let catalog = CatalogStore(database: db)
                try catalog.upsertSources([Self.server])
                try catalog.upsertCatalog(sourceID: Self.server.id, series: [Self.series("A")], volumes: [Self.volume("A", 1)])
                try db.dbQueue.write { db in
                    if !hasTable {
                        try db.execute(sql: "DROP TABLE server_continue")
                    }
                    try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v24_server_continue'")
                }
            }

            for _ in 1...2 {
                let migrated = try DatabaseManager.onDisk(url: dbURL)
                let catalog = CatalogStore(database: migrated)
                try catalog.replaceServerContinue(
                    [Self.partRead("A1", at: 10)], sourceID: Self.server.id, changedVolumeIDs: []
                )
                #expect(try catalog.fetchContinueReading().map(\.id) == ["A1"])
                let indexed = try migrated.dbQueue.read { db in
                    try db.indexes(on: "server_continue").filter { !$0.isUnique }.map(\.columns)
                }
                #expect(Set(indexed) == [["sourceID"], ["seriesID"]])
            }

            // The list goes with its source.
            let migrated = try DatabaseManager.onDisk(url: dbURL)
            let left = try migrated.dbQueue.write { db in
                try db.execute(sql: "DELETE FROM sources")
                return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM server_continue")
            }
            #expect(left == 0)
        }
    }
}
