import CoreModels
import Foundation
import Storage
import TaiyakuAPI
import Testing
@testable import AppUI

/// What the app asks a Taiyaku server for so that Continue Reading brings up the right volume. Which volume that is has
/// its tests in `NextVolumeTests` and `ContinueNextVolumeStorageTests`.
@Suite("Asking the server for the next volume", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ContinueNextVolumeTests {
    private typealias Work = LibraryMarksServerStub.WorkFixture

    /// Volume 2 of series 1 is called "1-2".
    private static func work(
        _ number: Int, of series: Int = 1, _ state: ServerReadState = .unread, place: ServerPlace? = nil,
        isBook: Bool = false
    ) -> Work {
        Work(
            id: Int64(series * 100 + number), slug: "s\(series)-v\(number)", title: "\(series)-\(number)",
            volume: Double(number), editions: [("raw", "Raw", 200, isBook)], unread: state == .unread,
            finished: state == .finished, place: place
        )
    }

    private static func works(_ states: ServerReadState..., of series: Int = 1) -> [Work] {
        states.enumerated().map { work($0 + 1, of: series, $1) }
    }

    /// An app whose one source is a stub server.
    @MainActor
    private final class Device {
        let server = LibraryMarksServerStub()
        let env: AppEnvironment
        private(set) var source: Source

        init(libraries: [Int] = [], series: [[Work]]) async throws {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [AppUITestURLProtocol.self]
            env = AppEnvironment(
                database: try DatabaseManager.inMemory(),
                userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.next.\(UUID().uuidString)"),
                urlSession: URLSession(configuration: configuration),
                progressSyncDebounceInterval: .milliseconds(1)
            )
            await env.storedPathRewrite?.value
            source = Source(id: "", kind: .taiyaku, name: "")
            server.setLibraries(libraries)
            for (index, works) in series.enumerated() {
                server.setWorks(works, ofSeries: index + 1)
            }
            try await changeAddress(to: server)
            try await env.refreshSource(source)
            // The list of series has not their volumes, which come when a series is opened.
            for series in env.series {
                await env.refreshSeriesDetail(series: series, taiyakuLibraryID: env.taiyakuLibraries.first?.id)
            }
            await env.waitForPendingProgressSyncs()
            server.resetLogs()
        }

        func changeAddress(to server: LibraryMarksServerStub) async throws {
            source = try await env.saveSource(
                existingID: source.id.isEmpty ? nil : source.id, kind: .taiyaku, name: "Home",
                baseURL: URL(string: "https://\(server.host)")!, sourceCredentials: nil
            )
        }

        func seriesID(_ series: Int = 1) -> String {
            TaiyakuClient.seriesID(sourceID: source.id, remoteID: series)
        }

        func volumeID(_ number: Int, of series: Int = 1) -> String {
            TaiyakuClient.volumeID(sourceID: source.id, slug: "s\(series)-v\(number)")
        }

        func volume(_ number: Int, of series: Int = 1) throws -> Volume {
            try #require(try env.catalogStore.fetchVolume(id: volumeID(number, of: series), includeEPUB: true))
        }

        func changePassword() async throws {
            source = try await env.saveSource(
                existingID: source.id, kind: .taiyaku, name: source.name, baseURL: source.baseURL,
                sourceCredentials: .basic(username: "reader", password: UUID().uuidString), replaceCredentials: true
            )
        }

        /// Stores a place on page 50 that the server has as well.
        func readPart(ofVolume number: Int, of series: Int = 1, at time: TimeInterval = 100) throws {
            try env.progressStore.saveProgress(
                ReadingProgress(
                    volumeID: volumeID(number, of: series), editionKey: "raw", pageIndex: 49, totalPages: 200,
                    isCompleted: false, updatedAt: Date(timeIntervalSince1970: time)
                ),
                needsSync: false
            )
            env.reloadFromStore()
        }

        /// Stores a finish as the reader does before it closes.
        func finish(_ number: Int, of series: Int = 1, at time: TimeInterval = 100, isSent: Bool = true) throws {
            try env.progressStore.saveProgress(
                ReadingProgress(
                    volumeID: volumeID(number, of: series), editionKey: "raw", pageIndex: 199, totalPages: 200,
                    isCompleted: true, updatedAt: Date(timeIntervalSince1970: time)
                ),
                needsSync: !isSent
            )
            env.reloadFromStore()
        }

        func closeReader() async {
            env.finishReaderSession(seriesID: seriesID())
            await env.waitForPendingProgressSyncs()
        }

        /// Refreshes and waits for what the app asks for afterwards.
        func refresh(_ way: Refresh) async throws {
            try await refreshOnly(way)
            await env.waitForPendingProgressSyncs()
        }

        func refreshOnly(_ way: Refresh) async throws {
            switch way {
            case .ofTheSource: try await env.refreshSource(source)
            case .ofAll: await env.refreshAllSources()
            }
        }

        func openUnderAllLibraries() async throws {
            await env.refreshSeriesDetail(series: try #require(env.series.first))
            server.resetLogs()
        }

        var row: [String] { env.continueReading.map(\.title) }

        /// The row as the first library has it.
        var libraryRow: [String] {
            get throws {
                let library = try #require(env.taiyakuLibraries.first)
                let scope = LibraryScope.taiyakuLibrary(sourceID: source.id, libraryID: library.id)
                return env.scopedContinueReading(for: scope).map(\.title)
            }
        }

        /// What the library shows under In Progress.
        var titlesInProgress: [String] {
            get throws { try env.catalogStore.fetchSeries(statusFilter: .inProgress).map(\.title) }
        }

        /// The IDs of the series that were asked for.
        var asked: [Int] {
            let path = "GET /api/library/series/"
            return server.requests.filter { $0.hasPrefix(path) }.compactMap { Int($0.dropFirst(path.count)) }
        }
    }

    enum Refresh: CaseIterable {
        case ofTheSource, ofAll
    }

    // MARK: - After a refresh

    @Test(arguments: Refresh.allCases)
    func aRefreshMovesTheCardPastAVolumeFinishedElsewhere(refresh: Refresh) async throws {
        let device = try await Device(series: [Self.works(.finished, .unread, .unread)])
        try device.finish(1)
        #expect(device.row == ["1-2"])

        device.server.setSeriesWorks(Self.works(.finished, .finished, .unread))
        try await device.refresh(refresh)
        #expect(device.row == ["1-3"])
        #expect(device.asked == [1])
    }

    @Test func aRefreshMovesOnFromAVolumePartReadHereAndFinishedElsewhere() async throws {
        let device = try await Device(series: [Self.works(.finished, .unread, .unread)])
        try device.readPart(ofVolume: 2)
        #expect(device.row == ["1-2"])

        device.server.setSeriesWorks(Self.works(.finished, .finished, .unread))
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["1-3"])
        #expect(device.asked == [1])
    }

    /// A mark deletes the places, and a new password makes the app forget what the server said. Only the date is left.
    @Test func aRefreshBringsBackWhatAChangedPasswordTookAway() async throws {
        let device = try await Device(series: [Self.works(.unread, .unread)])
        device.env.markVolume(try device.volume(1), completed: true)
        await device.env.waitForPendingProgressSyncs()
        #expect(device.row == ["1-2"])

        try await device.changePassword()
        #expect(device.row.isEmpty)
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["1-2"])
    }

    /// An answer that says "finished" deletes a place that the server has.
    @Test func theSeriesInTheReaderIsNotAskedFor() async throws {
        let device = try await Device(series: (1...2).map { Self.works(.unread, .unread, of: $0) })
        for series in 1...2 {
            try device.readPart(ofVolume: 1, of: series)
            device.server.setWorks(Self.works(.finished, .unread, of: series), ofSeries: series)
        }
        device.env.activeReaderSession = device.env.makeReaderSession(volume: try device.volume(1))
        try await device.refresh(.ofTheSource)
        #expect(device.asked == [2])
        #expect(try device.volume(1).progress != nil)
        #expect(try device.volume(1, of: 2).progress == nil)
    }

    /// The server is asked for six series at once, so two still wait when the reader opens.
    @Test func aSeriesOpenedBeforeItsTurnIsNotAskedFor() async throws {
        let device = try await Device(series: (1...8).map { Self.works(.finished, .unread, of: $0) })
        for series in 1...8 {
            try device.finish(1, of: series, at: Double(series))
        }
        let gate = CatalogServer.Gate()
        device.server.setBeforeSeriesDetailResponse { gate.pass() }
        try await device.refreshOnly(.ofTheSource)
        try await eventually("The refresh does not ask") { device.asked.count == 6 }

        // The latest read is asked for first.
        device.env.activeReaderSession = device.env.makeReaderSession(volume: try device.volume(2, of: 2))
        gate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(Set(device.asked) == [1, 3, 4, 5, 6, 7, 8])
        #expect(device.asked.count == 7)
    }

    /// The reader holds the place on page 50, and the answer that says "finished" would delete it.
    @Test func aSeriesOpenedDuringItsRequestKeepsItsPlaces() async throws {
        let device = try await Device(series: [Self.works(.unread, .unread)])
        try device.readPart(ofVolume: 1)
        device.server.setSeriesWorks(Self.works(.finished, .unread, .unread))
        let gate = CatalogServer.Gate()
        device.server.setBeforeSeriesDetailResponse { gate.pass() }
        try await device.refreshOnly(.ofTheSource)
        await gate.reached()

        device.env.activeReaderSession = device.env.makeReaderSession(volume: try device.volume(1))
        gate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(device.asked == [1])
        #expect(try device.volume(1).progress?.pageIndex == 49)
        // The rest of the answer is shown, and the tile counts by the place that stayed.
        #expect(try device.volume(3).title == "1-3")
        #expect(device.env.series.first?.unreadCount == 3)
    }

    @Test func aSeriesOpenedBeforeItsSecondRequestIsNotAskedForAgain() async throws {
        var imported = Self.work(2, .finished)
        imported.isInNoLibrary = true
        let device = try await Device(libraries: [11], series: [[Self.work(1, .finished), imported]])
        try device.finish(1)
        let write = HeldVolumeWrite(untilCommitted: true)
        device.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        device.env.startNextVolumeRound(of: device.source)
        await write.reached()
        // Reading the volume waits for the database, and so lets the write end.
        device.env.activeReaderSession = device.env.makeReaderSession(volume: try device.volume(1))
        await device.env.waitForPendingProgressSyncs()
        #expect(device.server.seriesDetailQueries == ["library=11"])
    }

    @Test func aRefreshShowsAPlaceMadeElsewhere() async throws {
        let first = Self.work(1, .finished, isBook: true)
        let device = try await Device(series: [[first, Self.work(2, isBook: true)]])
        try device.finish(1)

        for percent in [62, 70] {
            device.server.setSeriesWorks([
                first, Self.work(2, .inProgress, place: ServerPlace(page: 310, percent: percent), isBook: true),
            ])
            // The second time the card has the server's place already.
            try await device.refresh(.ofTheSource)
            #expect(device.row == ["1-2"])
            let card = try #require(device.env.continueReading.first)
            #expect(
                VolumeProgressFormatter.continueCaptions(for: card, sourceKind: .taiyaku, showPlace: true).first
                    == "Vol. 2 · \(percent)%"
            )
        }
    }

    @Test func aRefreshFindsAVolumeThatArrived() async throws {
        let device = try await Device(series: [Self.works(.finished, .finished)])
        try device.finish(1)
        try device.finish(2)

        try await device.refresh(.ofTheSource)
        #expect(device.row.isEmpty)
        #expect(device.asked.isEmpty)

        device.server.setSeriesWorks(Self.works(.finished, .finished, .unread))
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["1-3"])
        #expect(device.asked == [1])
    }

    /// The mark keeps the read state of volume 2 as it was tapped, but not the count of the volumes.
    @Test func aMarkThatWaitsDoesNotHideAVolumeThatArrived() async throws {
        let device = try await Device(series: [Self.works(.finished, .unread)])
        try device.finish(1)
        device.server.setMarkStatus(503)
        device.env.markVolume(try device.volume(2), completed: true)
        await device.env.waitForPendingProgressSyncs()
        #expect(device.row.isEmpty)
        device.server.resetLogs()

        device.server.setSeriesWorks(Self.works(.finished, .unread, .unread))
        try await device.refresh(.ofTheSource)
        #expect(try device.env.catalogStore.hasPendingLibraryMark(volumeID: device.volumeID(2)))
        #expect(device.asked == [1])
        #expect(device.row == ["1-3"])
        #expect(device.env.series.first?.unreadCount == 1)
    }

    @Test func aRefreshAsksForTwentySeriesAtMost() async throws {
        let device = try await Device(series: (1...25).map { Self.works(.finished, .unread, of: $0) })
        for series in 1...25 {
            try device.finish(1, of: series, at: Double(series))
        }
        // The place of the series that is being read goes to the next one.
        device.env.activeReaderSession = device.env.makeReaderSession(volume: try device.volume(2, of: 25))
        let gate = CatalogServer.Gate()
        device.server.setBeforeSeriesDetailResponse { gate.pass() }

        let versionBefore = device.env.dataVersion
        try await device.refreshOnly(.ofTheSource)
        // All that are asked for at once are there together, because none is answered yet.
        try await eventually("The refresh does not ask") {
            device.asked.count >= TaiyakuClient.maxConcurrentScopeRequests
        }
        gate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(device.asked.count == 20)
        #expect(Set(device.asked) == Set(5...24))
        #expect(device.server.mostSeriesDetailsAtOnce == TaiyakuClient.maxConcurrentScopeRequests)
        // Its own reload, and one for all the answers.
        #expect(device.env.dataVersion == versionBefore + 2)
    }

    @Test func aLibraryShowsWhatTheRefreshFound() async throws {
        let device = try await Device(libraries: [11], series: [Self.works(.finished)])
        try device.finish(1)
        let library = try #require(device.env.taiyakuLibraries.first)
        let scope = LibraryScope.taiyakuLibrary(sourceID: device.source.id, libraryID: library.id)
        device.env.selectedLibraryScope = scope

        device.server.setSeriesWorks(Self.works(.finished, .unread))
        try await device.refresh(.ofTheSource)
        #expect(device.env.scopedContinueReading(for: scope).map(\.title) == ["1-2"])
        #expect(device.server.seriesDetailQueries == ["library=11"])
    }

    @Test func aSeriesInTwoLibrariesIsAskedForOnce() async throws {
        let device = try await Device(libraries: [11, 12], series: [Self.works(.finished)])
        try device.finish(1)

        device.server.setSeriesWorks(Self.works(.finished, .unread))
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["1-2"])
        #expect(device.server.seriesDetailQueries == [nil])
    }

    /// The answer for a library lacks a volume that is gone and one that is in no library. Only the answer without one
    /// tells them apart.
    @Test func aVolumeRemovedOnTheServerLeavesTheRow() async throws {
        let device = try await Device(libraries: [11], series: [Self.works(.finished, .unread, .unread)])
        try device.finish(1)
        #expect(try device.libraryRow == ["1-2"])
        device.server.setSeriesWorks([Self.work(1, .finished), Self.work(3)])

        let versionBefore = device.env.dataVersion
        try await device.refresh(.ofTheSource)
        #expect(device.server.seriesDetailQueries == ["library=11", nil])
        #expect(device.row == ["1-3"])
        #expect(try device.env.catalogStore.fetchVolume(id: device.volumeID(2), includeEPUB: true) == nil)
        // Its own reload, and one for both answers.
        #expect(device.env.dataVersion == versionBefore + 2)
        // The second answer names no library, and leaves the volumes in the one that the first put them in.
        #expect(try device.libraryRow == ["1-3"])
        let library = try #require(device.env.taiyakuLibraries.first)
        let series = try #require(device.env.series.first)
        #expect(try !device.env.catalogStore.taiyakuLibraryLacksVolumes(of: series, libraryID: library.id))

        device.server.resetLogs()
        try await device.refresh(.ofTheSource)
        #expect(device.server.seriesDetailQueries == ["library=11"])
    }

    /// In the end the server counts as many volumes as the device had at first.
    @Test func aVolumeThatArrivesAfterAnotherWasRemovedComesUp() async throws {
        let device = try await Device(libraries: [11], series: [Self.works(.finished, .finished, .finished)])
        for number in 1...3 {
            try device.finish(number, at: Double(number))
        }
        let left = [Self.work(2, .finished), Self.work(3, .finished)]
        device.server.setSeriesWorks(left)
        try await device.refresh(.ofTheSource)
        #expect(device.server.seriesDetailQueries == ["library=11", nil])

        device.server.setSeriesWorks(left + [Self.work(4)])
        try await device.refresh(.ofTheSource)
        #expect(device.row == ["1-4"])
        #expect(try device.libraryRow == ["1-4"])
    }

    @Test func aVolumeInNoLibraryComesUpThoughItWasNeverStored() async throws {
        var imported = Self.work(2)
        imported.isInNoLibrary = true
        let device = try await Device(libraries: [11], series: [[Self.work(1, .finished), imported]])
        try device.finish(1)
        #expect(device.row.isEmpty)

        try await device.refresh(.ofTheSource)
        #expect(device.server.seriesDetailQueries == ["library=11", nil])
        #expect(device.row == ["1-2"])

        // Read to its end, the series has nothing more to ask for.
        try device.finish(2)
        device.server.resetLogs()
        try await device.refresh(.ofTheSource)
        #expect(device.asked.isEmpty)
    }

    @Test func aVolumeInNoLibraryStays() async throws {
        var imported = Self.work(5)
        imported.isInNoLibrary = true
        let device = try await Device(libraries: [11], series: [Self.works(.finished) + [imported]])
        try await device.openUnderAllLibraries()
        try device.finish(1)
        #expect(device.row == ["1-5"])
        #expect(try device.libraryRow.isEmpty)

        device.server.setSeriesWorks(Self.works(.finished, .unread) + [imported])
        for refreshes in 1...2 {
            try await device.refresh(.ofTheSource)
            #expect(device.server.seriesDetailQueries == Array([["library=11", nil], ["library=11", nil]].prefix(refreshes).joined()))
            #expect(device.row == ["1-2"])
            #expect(try device.libraryRow == ["1-2"])
            #expect(try device.volume(5).title == "1-5")
        }
    }

    /// The load of a series under All Libraries does not say which library its volumes are in.
    @Test func aVolumeLearnedUnderAllLibrariesComesToItsLibrary() async throws {
        let device = try await Device(libraries: [11], series: [Self.works(.finished)])
        try device.finish(1)
        device.server.setSeriesWorks(Self.works(.finished, .unread))
        try await device.openUnderAllLibraries()
        #expect(device.row == ["1-2"])
        #expect(try device.libraryRow.isEmpty)

        try await device.refresh(.ofTheSource)
        #expect(try device.libraryRow == ["1-2"])
        #expect(device.server.seriesDetailQueries == ["library=11"])
    }

    @Test func whatTheLibraryAnsweredIsShownWhenTheRequestWithoutItFails() async throws {
        var imported = Self.work(5)
        imported.isInNoLibrary = true
        let device = try await Device(libraries: [11], series: [Self.works(.finished) + [imported]])
        try await device.openUnderAllLibraries()
        try device.finish(1)
        device.server.setSeriesWorks(Self.works(.finished, .unread) + [imported])
        let server = device.server
        server.setAfterSeriesDetailRead { server.setSeriesDetailTransportError(.notConnectedToInternet) }
        defer { server.setAfterSeriesDetailRead(nil) }

        try await device.refresh(.ofTheSource)
        #expect(server.seriesDetailQueries == ["library=11", nil])
        #expect(device.row == ["1-2"])
        #expect(try device.libraryRow == ["1-2"])
        #expect(try device.volume(5).title == "1-5")
        #expect(device.env.lastErrorMessage == nil)
    }

    @Test(arguments: Refresh.allCases)
    func aFailureIsSilent(refresh: Refresh) async throws {
        let device = try await Device(series: [Self.works(.finished, .unread, .unread)])
        try device.finish(1)

        device.server.setSeriesWorks(Self.works(.finished, .finished, .unread))
        device.server.setSeriesDetailStatus(500)
        let versionBefore = device.env.dataVersion
        try await device.refresh(refresh)
        #expect(device.asked == [1])
        #expect(device.row == ["1-2"])
        #expect(device.env.lastErrorMessage == nil)
        // Nothing was stored, so there is nothing to draw again.
        #expect(device.env.dataVersion == versionBefore + 1)
    }

    @Test(arguments: Refresh.allCases)
    func aRefreshDoesNotWaitForTheRequests(refresh: Refresh) async throws {
        let device = try await Device(series: [Self.works(.finished)])
        try device.finish(1)
        device.server.setSeriesWorks(Self.works(.finished, .unread))
        let gate = CatalogServer.Gate()
        device.server.setBeforeSeriesDetailResponse { gate.pass() }
        let underWay = RefreshUnderWay { try await device.refreshOnly(refresh) }
        await gate.reached()

        try await underWay.end().get()
        #expect(!device.env.isRefreshing)
        #expect(device.row.isEmpty)
        gate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(device.row == ["1-2"])
    }

    /// The server is asked for six series at once, so two still wait when the next refresh comes.
    @Test func theNextRefreshTakesThePlaceOfTheRequests() async throws {
        let device = try await Device(series: (1...8).map { Self.works(.finished, .unread, of: $0) })
        for series in 1...8 {
            try device.finish(1, of: series)
        }
        let gate = CatalogServer.Gate()
        device.server.setBeforeSeriesDetailResponse { gate.pass() }
        try await device.refreshOnly(.ofTheSource)
        try await eventually("The first refresh does not ask") { device.asked.count == 6 }
        try await device.refreshOnly(.ofTheSource)
        try await eventually("The second refresh does not ask") { device.asked.count == 12 }

        gate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(device.asked.count == 6 + 8)
        #expect(Set(device.asked) == Set(1...8))
    }

    @Test func requestsThatAreReplacedShowWhatTheyStored() async throws {
        let device = try await Device(series: (1...2).map { Self.works(.finished, of: $0) })
        for series in 1...2 {
            try device.finish(1, of: series)
            device.server.setWorks(Self.works(.finished, .unread, of: series), ofSeries: series)
        }
        let gate = CatalogServer.Gate()
        let isFirst = AppUITestBox(true)
        device.server.setBeforeSeriesDetailResponse {
            // Both series are asked for at once.
            var passes = false
            isFirst.modify {
                passes = $0
                $0 = false
            }
            if !passes { gate.pass() }
        }
        try await device.refreshOnly(.ofTheSource)
        try await eventually("No answer is stored") {
            try (1...2).contains {
                try device.env.catalogStore.fetchVolume(id: device.volumeID(2, of: $0), includeEPUB: true) != nil
            }
        }
        #expect(device.row.isEmpty)

        let versionBefore = device.env.dataVersion
        try await device.refreshOnly(.ofTheSource)
        // Its own reload, and that of the requests it replaced. Its own requests still wait.
        try await eventually("What was stored is not shown") { device.env.dataVersion == versionBefore + 2 }
        #expect(device.row.count == 1)
        gate.open()
        await device.env.waitForPendingProgressSyncs()
        #expect(device.env.dataVersion == versionBefore + 3)
        #expect(Set(device.row) == ["1-2", "2-2"])
    }

    /// The server is asked for six series at once, so two still wait when the source changes.
    @Test func anEditedSourceIsNotWritten() async throws {
        let device = try await Device(series: (1...8).map { Self.works(.finished, of: $0) })
        for series in 1...8 {
            try device.finish(1, of: series)
            device.server.setWorks(Self.works(.finished, .unread, of: series), ofSeries: series)
        }
        let gate = CatalogServer.Gate()
        device.server.setBeforeSeriesDetailResponse { gate.pass() }
        try await device.refreshOnly(.ofTheSource)
        try await eventually("The refresh does not ask") { device.asked.count == 6 }

        let other = LibraryMarksServerStub()
        try await device.changeAddress(to: other)
        gate.open()
        await device.env.waitForPendingProgressSyncs()

        #expect(device.asked.count == 6)
        #expect(device.row.isEmpty)
        for series in 1...8 {
            #expect(try device.env.catalogStore.fetchVolume(id: device.volumeID(2, of: series)) == nil)
        }
        #expect(other.requests.isEmpty)
        #expect(device.env.lastErrorMessage == nil)
    }

    /// The library's answer lacks a volume, and the next refresh comes before the app has asked without the library.
    @Test func aSeriesOfAReplacedRefreshIsNotAskedForWithoutTheLibrary() async throws {
        var imported = Self.work(2, .finished)
        imported.isInNoLibrary = true
        let device = try await Device(libraries: [11], series: [[Self.work(1, .finished), imported]])
        try device.finish(1)
        let write = HeldVolumeWrite(untilCommitted: true)
        device.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        device.env.startNextVolumeRound(of: device.source)
        await write.reached()
        device.env.startNextVolumeRound(of: device.source)
        // Waits for the database, and so lets the write end.
        _ = try device.volume(1)
        await device.env.waitForPendingProgressSyncs()
        // The second request without the library is that of the second refresh.
        #expect(device.server.seriesDetailQueries == ["library=11", "library=11", nil])
    }

    /// A change of the address drops the ID by which a mark names a volume, and without one Mark as Unread leaves the
    /// volume in the row (O1061).
    @Test func aRefreshAfterAnAddressChangeBringsBackTheIDForMarks() async throws {
        let device = try await Device(series: [Self.works(.unread, .unread)])
        try device.readPart(ofVolume: 1)
        let other = LibraryMarksServerStub()
        other.setSeriesWorks(Self.works(.unread, .unread))
        try await device.changeAddress(to: other)
        #expect(try device.volume(1).remoteWorkID == nil)

        try await device.refresh(.ofTheSource)
        #expect(try device.volume(1).remoteWorkID == 101)
    }

    /// The requests for the series can outlast an absence, and the list of series is from before it.
    @Test func aReturnDuringTheRequestsReadsTheLibraryAgain() async throws {
        let device = try await Device(series: [Self.works(.finished, .unread)])
        try device.finish(1)
        let gate = CatalogServer.Gate()
        device.server.setBeforeSeriesDetailResponse { gate.pass() }
        let refresh = RefreshUnderWay { await device.env.refreshAllSources() }
        await gate.reached()

        device.env.didEnterBackground()
        device.server.setWorks(Self.works(.unread, of: 2), ofSeries: 2)
        let onReturn = RefreshUnderWay {
            await device.env.handleForegroundActivation(now: Date().addingTimeInterval(120))
        }
        try await eventually("The return does not read the library") { device.env.series.count == 2 }
        gate.open()
        for refresh in [refresh, onReturn] { try await refresh.end().get() }
        await device.env.waitForPendingProgressSyncs()
    }

    // MARK: - While something is sent

    /// `ReadUnreadMarksTests` has the marks and finishes that the server takes at other moments.
    @Test func aMarkConfirmedWhileTheAnswerIsStoredIsKept() async throws {
        let device = try await Device(series: [Self.works(.finished, .unread)])
        try device.finish(1)
        device.server.setSeriesWorks(Self.works(.finished, .unread, .unread))
        let answerGate = CatalogServer.Gate(), sendGate = CatalogServer.Gate()
        device.server.setAfterSeriesDetailRead { answerGate.pass() }
        device.server.setBeforeMarkResponse { _ in sendGate.pass() }
        try await device.refreshOnly(.ofTheSource)
        await answerGate.reached()

        device.env.markVolume(try device.volume(2), completed: true)
        await sendGate.reached()
        let versionBefore = device.env.dataVersion
        let write = HeldVolumeWrite()
        device.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        answerGate.open()
        await write.reached()
        sendGate.open()
        await device.env.waitForPendingProgressSyncs()

        #expect(device.asked == [1])
        #expect(try device.volume(2).isFinished)
        #expect(device.row == ["1-3"])
        #expect(device.env.series.first?.unreadCount == 1)
        #expect(device.env.dataVersion == versionBefore + 1)
        #expect(device.env.lastErrorMessage == nil)
    }

    // MARK: - After a finish or a mark

    @Test(arguments: [false, true])
    func aFinishAsksOnceWhenNoVolumeAboveIsKnown(byMark: Bool) async throws {
        for isNextKnown in [false, true] {
            let known = isNextKnown ? Self.works(.unread, .unread) : Self.works(.unread)
            let device = try await Device(series: [known])
            device.server.setSeriesWorks(Self.works(.finished, .unread))
            if byMark {
                device.env.markVolume(try device.volume(1), completed: true)
                await device.env.waitForPendingProgressSyncs()
            } else {
                try device.finish(1)
                await device.closeReader()
            }

            #expect(device.row == ["1-2"])
            let mark = byMark ? ["POST /api/library/marks"] : []
            #expect(device.server.requests == mark + (isNextKnown ? [] : ["GET /api/library/series/1"]))
            #expect(device.env.lastErrorMessage == nil)
        }
    }

    @Test(arguments: [false, true])
    func aFailureAfterAFinishIsSilent(byMark: Bool) async throws {
        let device = try await Device(series: [Self.works(.unread), Self.works(.finished, .unread, of: 2)])
        try device.finish(1, of: 2)
        device.server.setSeriesWorks(Self.works(.finished, .unread))
        device.server.setSeriesDetailStatus(500)
        if byMark {
            device.env.markVolume(try device.volume(1), completed: true)
            await device.env.waitForPendingProgressSyncs()
        } else {
            try device.finish(1)
            await device.closeReader()
        }

        #expect(device.asked == [1])
        #expect(device.row == ["2-2"])
        #expect(device.env.lastErrorMessage == nil)
    }

    /// The answer says what the server knew before the finish, and is stored over it. The series is read to the end and
    /// has as many volumes as the list says, so no refresh asks for it again.
    @Test(arguments: [true, false])
    func anOlderAnswerDoesNotKeepAFinishedSeriesInProgress(isFinishSentFirst: Bool) async throws {
        let device = try await Device(series: [Self.works(.finished, .inProgress)])
        #expect(try device.titlesInProgress == ["Test Series"])
        let answerGate = CatalogServer.Gate(), sendGate = CatalogServer.Gate()
        device.server.setAfterSeriesDetailRead { answerGate.pass() }
        device.server.setBeforePutResponse { sendGate.pass() }
        device.env.saveProgress(
            ReadingProgress(
                volumeID: device.volumeID(2), editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true,
                updatedAt: Date()
            ),
            sourceID: device.source.id, seriesID: device.seriesID(), debounceSync: false
        )
        device.env.finishReaderSession(seriesID: device.seriesID())
        await answerGate.reached()
        await sendGate.reached()
        if isFinishSentFirst {
            sendGate.open()
            try await eventually("The finish is not sent") {
                try device.env.progressStore.fetchUnsyncedProgress().isEmpty
            }
            answerGate.open()
        } else {
            answerGate.open()
            try await eventually("The answer is not stored") {
                try device.volume(2).serverReadState == .inProgress
            }
            sendGate.open()
        }
        await device.env.waitForPendingProgressSyncs()
        #expect(try device.volume(2).serverReadState == .inProgress)
        #expect(try device.volume(2).isFinished)
        #expect(try device.titlesInProgress.isEmpty)
        #expect(device.env.series.first?.unreadCount == 0)

        device.server.setSeriesWorks(Self.works(.finished, .finished))
        for _ in 1...2 { try await device.refresh(.ofTheSource) }
        #expect(device.asked == [1])
        #expect(try device.titlesInProgress.isEmpty)
    }

    @Test func afterAFinishAVolumeRemovedOnTheServerIsRemovedHereToo() async throws {
        let device = try await Device(libraries: [11], series: [Self.works(.finished, .unread)])
        device.server.setSeriesWorks([Self.work(2, .finished), Self.work(3)])
        try device.finish(2)
        await device.closeReader()
        #expect(device.server.seriesDetailQueries == ["library=11", nil])
        #expect(device.row == ["1-3"])
        #expect(try device.env.catalogStore.fetchVolume(id: device.volumeID(1), includeEPUB: true) == nil)
    }

    /// The device's count of the volumes is from before the one that arrived. A book is a volume like any other.
    @Test func afterAFinishALibraryThatHasTheWholeSeriesIsAskedOnce() async throws {
        let device = try await Device(libraries: [11], series: [Self.works(.unread)])
        device.server.setSeriesWorks([Self.work(1, .finished), Self.work(2, isBook: true)])
        try device.finish(1)
        await device.closeReader()
        #expect(device.server.seriesDetailQueries == ["library=11"])
        #expect(device.row == ["1-2"])
    }

    /// Another server can have another series under the same ID.
    @Test func anEditedSourceIsNotAskedWithoutTheLibrary() async throws {
        var imported = Self.work(2, .finished)
        imported.isInNoLibrary = true
        let device = try await Device(libraries: [11], series: [[Self.work(1, .finished), imported]])
        try await device.openUnderAllLibraries()
        try device.finish(1)
        let write = HeldVolumeWrite(untilCommitted: true)
        device.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        device.env.finishReaderSession(seriesID: device.seriesID())
        await write.reached()

        // The edit waits for the database, and the answer is committed by then.
        _ = try await device.env.saveSource(
            existingID: device.source.id, kind: .taiyaku, name: "Renamed", baseURL: device.source.baseURL,
            sourceCredentials: nil
        )
        await device.env.waitForPendingProgressSyncs()
        #expect(device.server.seriesDetailQueries == ["library=11"])
    }

    @Test func aMarkAsksNothingUntilTheServerHasTakenIt() async throws {
        let device = try await Device(series: [Self.works(.unread)])
        device.server.setSeriesWorks(Self.works(.unread, .unread))
        device.server.setMarkStatus(503)
        device.env.markVolume(try device.volume(1), completed: true)
        await device.env.waitForPendingProgressSyncs()
        #expect(device.server.marks.count == 1)
        #expect(device.asked.isEmpty)
    }

    @Test(arguments: [true, false])
    func aMarkAsUnreadAsksNothing(serverTakesMarks: Bool) async throws {
        // Volume 2 is still read to the end, and none is known above it.
        let device = try await Device(series: [Self.works(.finished, .finished)])
        if !serverTakesMarks { device.server.setMarkStatus(404) }
        // The second time the app knows whether the server takes marks.
        for _ in 1...2 {
            device.env.markVolume(try device.volume(1), completed: false)
            await device.env.waitForPendingProgressSyncs()
        }
        #expect(device.server.marks.count == (serverTakesMarks ? 2 : 1))
        #expect(device.asked.isEmpty)
    }

    /// Such a server gets a finished position in place of the mark.
    @Test func aServerWithoutMarksIsAskedAfterAMarkAsRead() async throws {
        let device = try await Device(series: [Self.works(.unread)])
        device.server.setMarkStatus(404)
        for number in 1...2 {
            device.server.setSeriesWorks((1...number).map { Self.work($0, .finished) } + [Self.work(number + 1)])
            device.env.markVolume(try device.volume(number), completed: true)
            await device.env.waitForPendingProgressSyncs()
            #expect(device.row == ["1-\(number + 1)"])
            #expect(device.asked == Array(repeating: 1, count: number))
        }
        // The second time the app knows that the server takes no marks.
        #expect(device.server.marks.count == 1)
    }

    /// The date is all that brings the series back, because the server says the same as before the mark.
    @Test(arguments: [409, 400], [false, true])
    func aRefusedMarkAsUnreadKeepsTheSeriesInTheRow(status: Int, wasMarkedRead: Bool) async throws {
        let device = try await Device(series: [Self.works(.finished, .unread)])
        if wasMarkedRead {
            device.env.markVolume(try device.volume(1), completed: true)
            await device.env.waitForPendingProgressSyncs()
        } else {
            try device.finish(1)
        }
        #expect(device.row == ["1-2"])

        device.server.setMarkStatus(status)
        device.env.markVolume(try device.volume(1), completed: false)
        #expect(device.row.isEmpty)
        await device.env.waitForPendingProgressSyncs()
        #expect(try device.volume(1).isFinished)
        #expect(device.row == ["1-2"])
        #expect(device.env.lastErrorMessage != nil)
    }

    @Test func aFinishInAnOPDSSourceAsksNothing() async throws {
        let device = try await Device(series: [])
        let opds = Source(id: "opds", kind: .opds, name: "OPDS", baseURL: URL(string: "https://\(device.server.host)")!)
        let series = Series(
            id: TaiyakuClient.seriesID(sourceID: opds.id, remoteID: 1), sourceID: opds.id, title: "A", volumeCount: 2,
            unreadCount: 2
        )
        let volume = Volume(id: "opds-1", sourceID: opds.id, seriesID: series.id, title: "A 1", volumeNumber: 1)
        try device.env.catalogStore.upsertSources([opds])
        try device.env.catalogStore.upsertCatalog(sourceID: opds.id, series: [series], volumes: [volume])
        device.env.markVolume(volume, completed: true)
        device.env.finishReaderSession(seriesID: series.id)
        await device.env.waitForPendingProgressSyncs()
        #expect(try device.env.catalogStore.nextVolume(inSeries: series.id) == .noneKnown)
        #expect(device.server.requests.isEmpty)
    }

    /// An answer that says "unread" deletes the places that were sent.
    @Test(arguments: [ServerReadState.inProgress, .unread])
    func aFinishStillToBeSentStays(serverState: ServerReadState) async throws {
        let device = try await Device(series: [Self.works(.unread)])
        try device.finish(1, isSent: false)
        device.server.setSeriesWorks(Self.works(serverState, .unread))
        await device.closeReader()

        #expect(device.asked == [1])
        #expect(try device.volume(1).isFinished)
        #expect(device.row == ["1-2"])
    }
}
