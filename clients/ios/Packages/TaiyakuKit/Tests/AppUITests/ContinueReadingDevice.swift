import CoreModels
import Foundation
import Storage
import TaiyakuAPI
import Testing
@testable import AppUI

/// An app whose one source is a stub server.
@MainActor
final class ContinueReadingDevice {
    enum Refresh: CaseIterable {
        case ofTheSource, ofAll
    }

    let server: LibraryMarksServerStub
    let env: AppEnvironment
    private(set) var source: Source

    init(
        libraries: [Int] = [], series: [[LibraryMarksServerStub.WorkFixture]], checkedSaves: Bool = false
    ) async throws {
        server = LibraryMarksServerStub(checkedSaves: checkedSaves)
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

    /// How often the server was asked for its list of works to go on with.
    var listsAsked: Int { server.requests.count { $0 == "GET /api/library/home" } }
}

/// What the tests of Continue Reading are written in.
protocol ContinueReadingTests {}

extension ContinueReadingTests {
    typealias Device = ContinueReadingDevice
    typealias Refresh = ContinueReadingDevice.Refresh
    typealias Work = LibraryMarksServerStub.WorkFixture

    /// Volume 2 of series 1 is called "1-2".
    static func work(
        _ number: Int, of series: Int = 1, _ state: ServerReadState = .unread, place: ServerPlace? = nil,
        isBook: Bool = false
    ) -> Work {
        Work(
            id: Int64(series * 100 + number), slug: "s\(series)-v\(number)", title: "\(series)-\(number)",
            volume: Double(number), editions: [("raw", "Raw", 200, isBook)], unread: state == .unread,
            finished: state == .finished, place: place
        )
    }

    static func works(_ states: ServerReadState..., of series: Int = 1) -> [Work] {
        states.enumerated().map { work($0 + 1, of: series, $1) }
    }
}
