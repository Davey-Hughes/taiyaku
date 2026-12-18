import Foundation
import Testing
import ZIPFoundation
@testable import AppUI
import CoreModels
@testable import DownloadEngine
import Storage
import TestSupport

/// Edits a source whose downloads are unfinished, and checks what its servers are asked for afterwards.
///
/// The address that was the source's before may belong to another device by then.
@Suite(.needsLoopback, .timeLimit(.minutes(5)))
struct SourceEditTests {
    enum Edit: CaseIterable, Sendable {
        case name, path, address, userName, password, addressAndPassword, passwordRemoved

        var movesAddress: Bool { self == .address || self == .addressAndPassword }
        var changesNothing: Bool { self == .name || self == .path }

        /// What a request to the address before may carry once the edit is saved.
        var user: String? {
            switch self {
            case .name, .path: return "reader:old"
            case .userName: return "other:old"
            case .password: return "reader:new"
            case .address, .addressAndPassword, .passwordRemoved: return nil
            }
        }
    }

    @Test("A paused download sends what its source has now, and goes on where it stopped only without an edit", arguments: Edit.allCases)
    @MainActor
    func pausedDownload(edit: Edit) async throws {
        let library = try await Library()
        defer { library.close() }
        let id = try library.download("a")
        #expect(await library.hasHalf(id))
        try library.manager.pause(id: id)
        try await library.resumeDataToArrive()

        let before = library.server.requests.count
        try await library.apply(edit)
        library.server.sendWholeFiles()
        try library.resume(id)
        #expect(await library.hasEnded(id))

        let asked = Array(library.server.requests.dropFirst(before))
        #expect(asked.map(\.user) == [edit.user])
        #expect(asked.allSatisfy { ($0.start > 0) == edit.changesNothing })
        #expect(library.manager.downloads[id]?.state.isCompleted == (edit.user != nil))
        #expect(library.otherServer.requests.isEmpty)
    }

    @Test("A download that waits for its turn sends what its source has now, and is paused when the address is another", arguments: Edit.allCases)
    @MainActor
    func queuedDownload(edit: Edit) async throws {
        let library = try await Library(maxConcurrentDownloads: 1)
        defer { library.close() }
        let running = try library.download("a")
        let queued = try library.download("b")
        #expect(await library.hasHalf(running))
        #expect(library.manager.queuedIDs == [queued])

        let before = library.server.requests.count
        try await library.apply(edit)
        library.server.sendWholeFiles()
        if edit.movesAddress {
            #expect(library.manager.downloads[queued]?.state == .paused)
            #expect(library.server.requests.count == before)
            try library.resume(queued)
        }
        #expect(await library.hasEnded(queued))

        let asked = Array(library.server.requests.dropFirst(before))
        #expect(asked.filter { $0.path == "/b.cbz" }.map(\.user) == [edit.user])
        #expect(asked.allSatisfy { $0.user == edit.user && $0.start == 0 })
        #expect(library.otherServer.requests.isEmpty)
    }

    @Test("A running download goes on with the new password, and stays paused when the address is another", arguments: Edit.allCases)
    @MainActor
    func runningDownload(edit: Edit) async throws {
        let library = try await Library()
        defer { library.close() }
        let id = try library.download("a")
        #expect(await library.hasHalf(id))

        let before = library.server.requests.count
        try await library.apply(edit)
        let old = ArchiveServer.Request(path: "/a.cbz", user: "reader:old", start: 0)
        #expect(await library.wait { library.server.unfinished.contains(old) == edit.changesNothing })
        library.server.sendWholeFiles()
        if edit.movesAddress {
            #expect(library.manager.downloads[id]?.state == .paused)
            #expect(library.server.requests.count == before)
            try library.resume(id)
        }
        #expect(await library.hasEnded(id))

        let asked = Array(library.server.requests.dropFirst(before))
        #expect(asked == (edit.changesNothing ? [] : [.init(path: "/a.cbz", user: edit.user, start: 0)]))
        #expect(library.manager.downloads[id]?.state.isCompleted == (edit.user != nil))
        #expect(library.otherServer.requests.isEmpty)
    }

    @Test("A running download from a server that gets no password goes on where it stopped")
    @MainActor
    func fileOnAnotherServer() async throws {
        let library = try await Library()
        defer { library.close() }
        let files = library.otherServer
        files.needsPassword = false
        let id = try library.download("a", from: files)
        #expect(await library.hasHalf(id))

        try await library.apply(.password)
        files.sendWholeFiles()
        #expect(await library.hasEnded(id))

        #expect(files.requests.map(\.user) == [nil, nil])
        #expect(files.requests.last.map { $0.start > 0 } == true)
        #expect(library.manager.downloads[id]?.state.isCompleted == true)
    }

    /// How a file is reached that stays at its address.
    enum Route: CaseIterable, Sendable { case direct, redirected, redirectedTwice, redirectedToAnotherServer }

    @Test("A paused download goes on where it stopped while its address stays the same, also where a redirect led it", arguments: Route.allCases, [
        false, true,
    ])
    @MainActor
    func addressStays(route: Route, isRelaunched: Bool) async throws {
        var library = try await Library()
        defer { library.close() }
        library.otherServer.needsPassword = false
        library.server.list(["a"])
        library.server.redirects = switch route {
        case .direct: [:]
        case .redirected: ["/a.cbz": "/files/a.cbz"]
        case .redirectedTwice: ["/a.cbz": "/b.cbz", "/b.cbz": "/files/a.cbz"]
        case .redirectedToAnotherServer: ["/a.cbz": library.otherServer.url("/files/a.cbz").absoluteString]
        }
        let host = route == .redirectedToAnotherServer ? library.otherServer : library.server
        let path = route == .direct ? "/a.cbz" : "/files/a.cbz"
        let user = route == .redirectedToAnotherServer ? nil : "reader:old"
        try await library.refresh()
        let id = try library.downloadListed("a")
        #expect(await library.hasHalf(id))

        try await library.refresh()
        if isRelaunched {
            try library.relaunch()
            #expect(await library.wait { library.manager.activeIDs == [id] })
        }
        let before = library.server.files.count + library.otherServer.files.count
        // The second time, the data comes from a transfer that went on from such data itself.
        for round in 1...2 {
            try library.manager.pause(id: id)
            try await library.resumeDataToArrive()
            let start = host.files.last?.start ?? 0
            if round == 2 { host.sendWholeFiles() }
            try library.resume(id)
            #expect(await library.wait { library.server.files.count + library.otherServer.files.count == before + round })
            let asked = try #require(host.files.last)
            #expect(asked == .init(path: path, user: user, start: asked.start))
            #expect(asked.start > start)
            if round == 1 { #expect(await library.hasMore(id, than: asked.start)) }
        }
        #expect(await library.hasEnded(id))
        #expect(library.manager.downloads[id]?.state.isCompleted == true)
        #expect(library.server.files.count + library.otherServer.files.count == before + 2)
    }

    /// How the address of a file changes while its server stays the same.
    enum PathChange: CaseIterable, Sendable {
        case listing, sourcePath, listingWhenRedirected
        /// The catalog now gives the address that the one before redirects to.
        case listingOfTheRedirect
    }

    enum Stop: CaseIterable, Sendable {
        case pause, pauseAfterRelaunch
        /// What was paused before its file moved, and gets its resume data only afterwards.
        case earlierPause
    }

    @Test("A download whose path changes while it runs starts over at the new one once it is paused and resumed", arguments: PathChange.allCases, Stop.allCases)
    @MainActor
    func pathChangesWhileItRuns(change: PathChange, stop: Stop) async throws {
        var library = try await Library()
        defer { library.close() }
        let server = library.server
        server.list(["a"], hasIdentifiers: true)
        if change == .listingWhenRedirected || change == .listingOfTheRedirect {
            server.redirects = ["/a.cbz": "/files/a.cbz"]
        }
        try await library.refresh()
        let id = try library.downloadListed("a")
        #expect(await library.hasHalf(id))
        if stop == .earlierPause {
            library.transport.holdNextStop()
            try library.manager.pause(id: id)
            #expect(await library.wait { library.transport.isHoldingAStop })
        }

        let before = server.files.count
        let directory = change == .listingOfTheRedirect ? "/files" : "/moved"
        server.list(["a"], in: directory, hasIdentifiers: true)
        if change == .sourcePath { try await library.apply(.path) }
        try await library.refresh()
        let newAddress = server.url("\(directory)/a.cbz")
        #expect(library.manager.downloads[id]?.remoteURL == newAddress)
        switch stop {
        case .earlierPause:
            library.transport.endHeldStop()
        case .pause, .pauseAfterRelaunch:
            if stop == .pauseAfterRelaunch { try library.relaunch() }
            #expect(await library.wait { library.manager.activeIDs == [id] })
            #expect(server.unfinished.count == 1)
            try library.manager.pause(id: id)
        }
        try await library.resumeDataToArrive()
        #expect(server.files.count == before)
        try library.resume(id)
        #expect(await library.wait { server.files.count > before })
        try #require(server.files.dropFirst(before) == [.init(path: newAddress.path, user: "reader:old", start: 0)])

        // From here on it is an ordinary download again.
        #expect(await library.hasHalf(id))
        try library.manager.pause(id: id)
        try await library.resumeDataToArrive()
        server.sendWholeFiles()
        try library.resume(id)
        #expect(await library.hasEnded(id))
        let last = try #require(server.files.last)
        #expect(server.files.count == before + 2)
        #expect(last == .init(path: newAddress.path, user: "reader:old", start: last.start))
        #expect(last.start > 0)
        #expect(library.manager.downloads[id]?.state.isCompleted == true)
    }

    @Test("A download whose path changes while it runs is finished at the old one when nothing interrupts it")
    @MainActor
    func pathChangesWithoutAPause() async throws {
        let library = try await Library()
        defer { library.close() }
        library.server.list(["a"], hasIdentifiers: true)
        try await library.refresh()
        let id = try library.downloadListed("a")
        #expect(await library.hasHalf(id))
        library.server.list(["a"], in: "/moved", hasIdentifiers: true)
        try await library.refresh()
        library.server.sendWholeFiles()
        #expect(await library.hasEnded(id))

        #expect(library.server.files == [.init(path: "/a.cbz", user: "reader:old", start: 0)])
        #expect(library.manager.downloads[id]?.state.isCompleted == true)
    }

    enum Moment: CaseIterable, Sendable { case running, waiting, paused }

    @Test("After a change of server and a refresh, Resume asks the new server with the sign-in", arguments: Moment.allCases, [
        Edit.address, .addressAndPassword,
    ])
    @MainActor
    func movedWithItsBook(moment: Moment, edit: Edit) async throws {
        let library = try await Library(maxConcurrentDownloads: 1)
        defer { library.close() }
        library.server.list(["a", "b"])
        library.otherServer.list(["a", "b"])
        try await library.refresh()
        let first = try library.downloadListed("a")
        #expect(await library.hasHalf(first))
        let id = moment == .waiting ? try library.downloadListed("b") : first
        if moment == .paused {
            try library.manager.pause(id: id)
            try await library.resumeDataToArrive()
        }

        let before = library.server.requests.count
        try await library.apply(edit)
        try await library.refresh()
        #expect(library.manager.downloads[id]?.state == .paused)
        #expect(library.otherServer.files.isEmpty)
        library.otherServer.sendWholeFiles()
        try library.resume(id)
        #expect(await library.hasEnded(id))

        let path = moment == .waiting ? "/b.cbz" : "/a.cbz"
        let user = edit == .address ? "reader:old" : "reader:new"
        #expect(library.otherServer.files == [.init(path: path, user: user, start: 0)])
        #expect(library.manager.downloads[id]?.state.isCompleted == true)
        #expect(library.server.requests.count == before)
    }

    @Test("A running download whose file moves to another server without an edit does not go on at the old one once it is paused", arguments: [
        false, true,
    ])
    @MainActor
    func fileMovesWhileItRuns(toTheSource: Bool) async throws {
        let library = try await Library()
        defer { library.close() }
        library.otherServer.needsPassword = false
        let (old, new) = toTheSource ? (library.otherServer, library.server) : (library.server, library.otherServer)
        library.server.list(["a"], on: old)
        try await library.refresh()
        let id = try library.downloadListed("a")
        #expect(await library.hasHalf(id))

        library.server.list(["a"], on: new)
        try await library.refresh()
        #expect(library.manager.activeIDs == [id])
        try library.manager.pause(id: id)
        try await library.resumeDataToArrive()
        new.sendWholeFiles()
        try library.resume(id)
        #expect(await library.hasEnded(id))

        #expect(old.files == [.init(path: "/a.cbz", user: toTheSource ? nil : "reader:old", start: 0)])
        #expect(new.files == [.init(path: "/a.cbz", user: toTheSource ? "reader:old" : nil, start: 0)])
        #expect(library.manager.downloads[id]?.state.isCompleted == true)
    }

    enum Fault: CaseIterable, Sendable { case password, library, source }

    @Test("When an edit cannot be saved, the source and its running download stay as they were", arguments: Fault.allCases, [
        Edit.password, .addressAndPassword, .passwordRemoved,
    ])
    @MainActor
    func editNotSaved(fault: Fault, edit: Edit) async throws {
        // Nothing has to be stored to remove a password.
        guard fault == .source || edit != .passwordRemoved else { return }
        // Only an edit of the address looks at the books the source has.
        guard fault != .library || edit == .addressAndPassword else { return }
        let library = try await Library()
        defer { library.close() }
        let id = try library.download("a")
        #expect(await library.hasHalf(id))

        let before = library.server.requests.count
        switch fault {
        case .password:
            library.credentials.refusesToSave = true
        case .library:
            try await library.database.dbQueue.write { db in
                try db.execute(sql: "ALTER TABLE series RENAME TO unreadable")
            }
        case .source:
            try await library.database.dbQueue.write { db in
                try db.execute(sql: "CREATE TRIGGER refuse BEFORE UPDATE ON sources BEGIN SELECT RAISE(ABORT, 'full'); END")
            }
        }
        await #expect(throws: (any Error).self) { try await library.apply(edit) }
        library.server.sendWholeFiles()
        #expect(await library.hasEnded(id))

        let asked = Array(library.server.requests.dropFirst(before))
        #expect(asked.allSatisfy { $0.user == "reader:old" && $0.start > 0 })
        #expect(library.manager.downloads[id]?.state.isCompleted == true)
        #expect(library.otherServer.requests.isEmpty)
        let source = try #require(library.environment.source(id: library.source.id))
        #expect(source == library.source)
        #expect(library.environment.credentials(for: source) == .basic(username: "reader", password: "old"))
    }

    @Test("An edit that begins while another waits for its downloads is saved after it", arguments: [
        Edit.name, .path, .address, .userName, .passwordRemoved,
    ])
    @MainActor
    func editsInTurn(second: Edit) async throws {
        let library = try await Library()
        defer { library.close() }
        #expect(await library.hasHalf(try library.download("a")))

        library.transport.holdNextStop()
        let first = Task { try await library.apply(.password) }
        #expect(await library.wait { library.transport.isHoldingAStop })
        let next = Task { try await library.apply(second) }
        // Long enough for the second edit to be saved, if it does not wait.
        try await Task.sleep(for: .milliseconds(300))
        library.transport.endHeldStop()
        try await first.value
        try await next.value

        let source = try #require(library.environment.source(id: library.source.id))
        #expect(source.name == (second == .name ? "Renamed" : "Source"))
        #expect(source.baseURL == library.address(after: second))
        let credentials: SourceCredentials? = switch second {
        case .passwordRemoved: nil
        case .userName: .basic(username: "other", password: "old")
        default: .basic(username: "reader", password: "new")
        }
        #expect(library.environment.credentials(for: source) == credentials)
    }

    @Test("A source that is deleted during an edit stays deleted, and a later edit does nothing")
    @MainActor
    func deletedDuringAnEdit() async throws {
        let library = try await Library()
        defer { library.close() }
        let id = try library.download("a")
        #expect(await library.hasHalf(id))

        let before = library.server.requests.count
        library.transport.holdNextStop()
        let edit = Task { try await library.apply(.password) }
        #expect(await library.wait { library.transport.isHoldingAStop })
        try library.environment.deleteSource(library.source)
        library.transport.endHeldStop()
        await #expect(throws: AppEnvironmentError.self) { try await edit.value }
        await #expect(throws: AppEnvironmentError.self) { try await library.apply(.addressAndPassword) }

        #expect(library.environment.sources.isEmpty)
        #expect(try library.credentials.credentials(for: #require(library.source.authRef)) == nil)
        #expect(library.manager.downloads[id]?.state == .remote)
        #expect(library.server.requests.count == before)
        #expect(library.otherServer.requests.isEmpty)
    }
}

/// A source with two servers: the one at its address, and the one it can be moved to.
@MainActor
private struct Library {
    let server: ArchiveServer
    let otherServer: ArchiveServer
    let database: DatabaseManager
    let credentials = RefusableCredentials()
    let transport: HoldableTransport
    private(set) var environment: AppEnvironment
    let source: Source
    private let directory: URL
    private let defaults: EphemeralUserDefaults

    var manager: DownloadManager { environment.downloadManager }

    init(maxConcurrentDownloads: Int = 2) async throws {
        let archive = try Self.makeArchive()
        server = try ArchiveServer(archive)
        otherServer = try ArchiveServer(archive)
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-source-edit-\(UUID().uuidString)", isDirectory: true)
        database = try DatabaseManager.inMemory()
        transport = HoldableTransport(BackgroundURLSessionTransport(
            sessionIdentifier: "unused",
            stagingDirectory: directory,
            configurationOverride: .ephemeral
        ))
        defaults = EphemeralUserDefaults()
        environment = Self.launch(
            database: database,
            credentials: credentials,
            transport: transport,
            directory: directory,
            defaults: defaults.defaults,
            maxConcurrentDownloads: maxConcurrentDownloads
        )
        source = try await environment.saveSource(
            kind: .opds,
            name: "Source",
            baseURL: server.url("/opds"),
            sourceCredentials: .basic(username: "reader", password: "old")
        )
    }

    /// Opens the app again on what it has stored. The transfers go on meanwhile, as the system has them do.
    mutating func relaunch() throws {
        environment = Self.launch(
            database: database,
            credentials: credentials,
            transport: transport,
            directory: directory,
            defaults: defaults.defaults,
            maxConcurrentDownloads: manager.maxConcurrentDownloads
        )
    }

    private static func launch(
        database: DatabaseManager,
        credentials: RefusableCredentials,
        transport: HoldableTransport,
        directory: URL,
        defaults: UserDefaults,
        maxConcurrentDownloads: Int
    ) -> AppEnvironment {
        let store = CatalogStore(database: database)
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: database),
            transport: transport,
            downloadsDirectory: directory.appendingPathComponent("Downloads", isDirectory: true),
            maxConcurrentDownloads: maxConcurrentDownloads,
            progressPublishInterval: 0,
            authHeaderProvider: { sourceID in
                guard let source = try? store.fetchSources().first(where: { $0.id == sourceID }),
                      let stored = source.authRef.flatMap({ try? credentials.credentials(for: $0) })
                else {
                    return nil
                }
                return SourceAuthorization(headerValue: stored.authorizationHeaderValue, sourceURL: source.baseURL)
            }
        )
        return AppEnvironment(
            database: database,
            downloadManager: manager,
            credentials: credentials,
            localStorageDirectory: directory.appendingPathComponent("Local", isDirectory: true),
            epubCacheDirectory: directory.appendingPathComponent("EPUB", isDirectory: true),
            userDefaults: defaults
        )
    }

    func close() {
        server.close()
        otherServer.close()
        defaults.cleanup()
        try? FileManager.default.removeItem(at: directory)
    }

    func apply(_ edit: SourceEditTests.Edit) async throws {
        let changed: SourceCredentials? = switch edit {
        case .name, .path, .address: nil
        case .userName: .basic(username: "other", password: "old")
        case .password, .addressAndPassword: .basic(username: "reader", password: "new")
        case .passwordRemoved: nil
        }
        _ = try await environment.saveSource(
            existingID: source.id,
            kind: .opds,
            name: edit == .name ? "Renamed" : "Source",
            baseURL: address(after: edit),
            sourceCredentials: changed,
            replaceCredentials: changed != nil || edit == .passwordRemoved
        )
    }

    func address(after edit: SourceEditTests.Edit) -> URL {
        (edit.movesAddress ? otherServer : server).url(edit == .path ? "/opds/v2" : "/opds")
    }

    func download(_ name: String, from host: ArchiveServer? = nil) throws -> String {
        let edition = Edition(
            id: "\(name):default",
            key: "default",
            label: "CBZ",
            pageCount: 1,
            isDefault: true,
            mediaKind: .comic,
            volumeID: name,
            remoteURL: (host ?? server).url("/\(name).cbz")
        )
        let volume = Volume(
            id: name,
            sourceID: source.id,
            seriesID: "s",
            title: name,
            mediaKind: .comic,
            editions: [edition]
        )
        try environment.enqueueDownload(volume: volume, editions: [edition])
        return DownloadManager.downloadID(sourceID: source.id, volumeID: name, editionKey: "default")
    }

    func refresh() async throws {
        try await environment.refreshSource(source)
        #expect(environment.refreshNotices(for: .all).isEmpty)
    }

    /// Starts the download of a book that a refresh has found.
    func downloadListed(_ name: String) throws -> String {
        let volumes = try environment.series.flatMap { try environment.catalogStore.fetchVolumes(seriesID: $0.id) }
        let volume = try #require(volumes.first { $0.title == name })
        try environment.enqueueDownload(volume: volume, editions: volume.editions)
        return DownloadManager.downloadID(sourceID: source.id, volumeID: volume.id, editionKey: "default")
    }

    func resume(_ id: String) throws {
        try environment.resumeDownload(record: #require(manager.downloads[id]))
    }

    /// URLSession may hold back the last bytes of the half that the server has sent.
    func hasHalf(_ id: String) async -> Bool {
        await hasMore(id, than: server.half / 2)
    }

    func hasMore(_ id: String, than count: Int) async -> Bool {
        await wait {
            guard case .downloading(let received, _) = manager.downloads[id]?.state else { return false }
            return received > count
        }
    }

    func hasEnded(_ id: String) async -> Bool {
        await wait {
            switch manager.downloads[id]?.state {
            case .completed, .failed: return true
            default: return false
            }
        }
    }

    /// Nothing shows when the data that a paused download goes on from has arrived.
    func resumeDataToArrive() async throws {
        try await Task.sleep(for: .seconds(1))
    }

    func wait(until condition: () -> Bool) async -> Bool {
        for _ in 0..<1500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// Large enough for URLSession to write it to disk and go on from there.
    private static func makeArchive() throws -> Data {
        let archive = try Archive(accessMode: .create)
        let page = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try archive.addEntry(with: "001.png", type: .file, uncompressedSize: Int64(page.count)) { position, size in
            page.subdata(in: Int(position)..<Int(position) + size)
        }
        return try #require(archive.data)
    }
}

/// Can keep back the news that a transfer has stopped, which `URLSession` gives within milliseconds.
private final class HoldableTransport: DownloadTransport, @unchecked Sendable {
    private let transport: BackgroundURLSessionTransport
    private let lock = NSLock()
    private var holdsNextStop = false
    private var heldStop: (@Sendable () -> Void)?

    init(_ transport: BackgroundURLSessionTransport) {
        self.transport = transport
    }

    var isHoldingAStop: Bool { lock.withLock { heldStop != nil } }

    func holdNextStop() { lock.withLock { holdsNextStop = true } }

    func endHeldStop() {
        let stop = lock.withLock {
            defer { heldStop = nil }
            return heldStop
        }
        stop?()
    }

    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {
        let isHeld = lock.withLock {
            defer { holdsNextStop = false }
            return holdsNextStop
        }
        transport.pauseDownload(id: id) { [self] data in
            guard isHeld else { return completion(data) }
            lock.withLock { heldStop = { completion(data) } }
        }
    }

    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) { transport.setEventHandler(handler) }
    func setBackgroundCommitWaiter(_ waiter: (@Sendable () async -> Void)?) { transport.setBackgroundCommitWaiter(waiter) }
    func startDownload(_ request: DownloadRequest) { transport.startDownload(request) }
    func cancelDownload(id: String) { transport.cancelDownload(id: id) }
    func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {
        transport.reconnectActiveDownloads(completion: completion)
    }
}

private final class RefusableCredentials: CredentialProvider, @unchecked Sendable {
    private struct Refusal: Error {}
    private let stored = InMemoryCredentialProvider()
    private let lock = NSLock()
    private var refuses = false

    var refusesToSave: Bool {
        get { lock.withLock { refuses } }
        set { lock.withLock { refuses = newValue } }
    }

    func credentials(for authRef: String) throws -> SourceCredentials? {
        try stored.credentials(for: authRef)
    }

    func saveCredentials(_ credentials: SourceCredentials, for authRef: String) throws {
        if refusesToSave { throw Refusal() }
        try stored.saveCredentials(credentials, for: authRef)
    }

    func deleteCredentials(for authRef: String) throws {
        try stored.deleteCredentials(for: authRef)
    }
}

/// An HTTP server on 127.0.0.1 with one archive under every path. It sends half of what is asked for and
/// waits, until it is told to send whole files.
private final class ArchiveServer: @unchecked Sendable {
    struct Request: Equatable {
        let path: String
        /// The user name and password it came with.
        let user: String?
        /// The first byte it asked for.
        let start: Int
    }

    let half: Int
    private let archive: Data
    private let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var recorded: [Request] = []
    private var sendsWholeFiles = false
    private var isClosed = false
    private var waiting: [Request] = []
    private var wantsPassword = true
    private var redirectTargets: [String: String] = [:]
    private var catalog: Data?

    var requests: [Request] { lock.withLock { recorded } }

    /// The requests for archives.
    var files: [Request] { requests.filter { $0.path.hasSuffix(".cbz") } }

    /// Lists archives of this server, or of another, in the catalog that is at "/opds" and below. It names its
    /// books by their addresses only, unless they have identifiers.
    func list(_ names: [String], on server: ArchiveServer? = nil, in directory: String = "", hasIdentifiers: Bool = false) {
        let books = names.map { name in
            """
            {"metadata":{"title":"\(name)","numberOfPages":1\(hasIdentifiers ? #","identifier":"urn:book:\#(name)""# : "")},
             "links":[{"rel":"http://opds-spec.org/acquisition",
             "href":"\((server ?? self).url("\(directory)/\(name).cbz"))","type":"application/x-cbz"}]}
            """
        }
        let feed = #"{"metadata":{"title":"Catalog"},"publications":[\#(books.joined(separator: ","))]}"#
        lock.withLock { catalog = Data(feed.utf8) }
    }

    var needsPassword: Bool {
        get { lock.withLock { wantsPassword } }
        set { lock.withLock { wantsPassword = newValue } }
    }

    var redirects: [String: String] {
        get { lock.withLock { redirectTargets } }
        set { lock.withLock { redirectTargets = newValue } }
    }

    /// The requests that have had the first half and whose connection is still open.
    var unfinished: [Request] { lock.withLock { waiting } }

    func sendWholeFiles() { lock.withLock { sendsWholeFiles = true } }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    init(_ archive: Data) throws {
        self.archive = archive
        half = archive.count / 2
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0
                    && listen(descriptor, 32) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard descriptor >= 0, isListening else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }
                var enabled: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread {
                    self?.answer(client)
                    Darwin.close(client)
                }
            }
        }
    }

    func close() {
        let wasClosed = lock.withLock {
            defer { isClosed = true }
            return isClosed
        }
        guard !wasClosed else { return }
        shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
    }

    private func answer(_ client: Int32) {
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while received.range(of: Data("\r\n\r\n".utf8)) == nil {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { return }
            received.append(buffer, count: count)
        }
        let lines = String(decoding: received, as: UTF8.self).components(separatedBy: "\r\n")
        let field = { (name: String) -> String? in
            lines.first { $0.lowercased().hasPrefix("\(name):") }
                .map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
        }
        let path = String(lines[0].split(separator: " ")[1])
        let user = field("authorization")
            .flatMap { Data(base64Encoded: String($0.dropFirst("Basic ".count))) }
            .map { String(decoding: $0, as: UTF8.self) }
        let start = field("range").flatMap { Int($0.dropFirst("bytes=".count).prefix { $0.isNumber }) } ?? 0
        let request = Request(path: path, user: user, start: start)
        let (isRefused, target, feed) = lock.withLock {
            recorded.append(request)
            return (wantsPassword && user == nil, redirectTargets[path], path.hasPrefix("/opds") ? catalog : nil)
        }
        guard !isRefused else {
            return send("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", to: client)
        }
        if let target {
            return send("HTTP/1.1 302 Found\r\nLocation: \(target)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", to: client)
        }
        if let feed {
            send(
                "HTTP/1.1 200 OK\r\nContent-Type: application/opds+json\r\nContent-Length: \(feed.count)\r\n"
                    + "Connection: close\r\n\r\n",
                to: client
            )
            return send(feed, to: client)
        }
        let status = start > 0
            ? "206 Partial Content\r\nContent-Range: bytes \(start)-\(archive.count - 1)/\(archive.count)"
            : "200 OK"
        send(
            "HTTP/1.1 \(status)\r\nContent-Length: \(archive.count - start)\r\nContent-Type: application/zip\r\n"
                + "ETag: \"one\"\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n",
            to: client
        )
        let middle = (start + archive.count) / 2
        send(archive[start..<middle], to: client)
        guard waitToSendTheRest(of: request, to: client) else { return }
        send(archive[middle...], to: client)
    }

    /// Returns `false` when the connection or the server closes first.
    private func waitToSendTheRest(of request: Request, to client: Int32) -> Bool {
        lock.withLock { waiting.append(request) }
        defer { lock.withLock { _ = waiting.firstIndex(of: request).map { waiting.remove(at: $0) } } }
        while true {
            let (isClosed, sendsWholeFiles) = lock.withLock { (isClosed, sendsWholeFiles) }
            if isClosed { return false }
            var byte: UInt8 = 0
            if recv(client, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 0 { return false }
            if sendsWholeFiles { return true }
            usleep(5000)
        }
    }

    private func send(_ text: String, to client: Int32) {
        send(Data(text.utf8), to: client)
    }

    private func send(_ data: Data, to client: Int32) {
        data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = write(client, bytes.baseAddress! + sent, bytes.count - sent)
                guard count > 0 else { return }
                sent += count
            }
        }
    }
}
