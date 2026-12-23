import Foundation
import SQLite3
import Testing
@testable import AppUI
import CoreModels
import Storage
import TaiyakuAPI

// MARK: - Thread-Safe Mock Direction Server & URLProtocol

private final class CoordinatorMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static nonisolated(unsafe) var handlers: [String: Handler] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler }
    }

    static func unregister(host: String) {
        lock.withLock { _ = handlers.removeValue(forKey: host) }
    }

    private static func handler(for host: String) -> Handler? {
        lock.withLock { handlers[host] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.handler(for: host)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let bodyData = Self.readBody(from: request)
        let currentRequest = request
        let currentClient = client
        let proto = self
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let (response, data) = try handler(currentRequest, bodyData)
                currentClient?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
                currentClient?.urlProtocol(proto, didLoad: data)
                currentClient?.urlProtocolDidFinishLoading(proto)
            } catch {
                currentClient?.urlProtocol(proto, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 {
                result.append(buffer, count: read)
            } else {
                break
            }
        }
        return result
    }
}

private struct RecordedRequest: Sendable {
    let method: String
    let path: String
    let authorization: String?
    let body: Data?
}

/// Faithful in-memory replica of Taiyaku's `/api/me` and `/api/me/reading-direction` endpoints
/// matching `crates/taiyaku-library/src/reading_direction.rs` and `crates/taiyaku-serve/src/reading_direction.rs`.
private final class MockDirectionServer: @unchecked Sendable {
    private struct StoredEntry {
        var direction: ReadingDirection?
        var revision: Int64
    }

    private let lock = NSLock()
    let host: String
    var baseURL: URL { URL(string: "https://\(host)")! }

    private var tokenToUserID: [String: Int]
    private var noAuthUserID: Int?
    private var entriesByUser: [Int: [DirectionTarget: StoredEntry]] = [:]
    private var writerSequenceByUser: [Int: [String: Int64]] = [:]
    private var supportsReadingDirection: Bool
    private var supportsMeEndpoint: Bool = true
    private var rejectedTargets: Set<DirectionTarget> = []
    private var forcedError: URLError.Code?
    private var forcedDirectionStatus: Int?
    private var forcedCatalogStatus: Int?
    private var dropNextPut204ForAuth: String?
    private var holdHook: (@Sendable (URLRequest, Data?) -> Void)?
    private var recorded: [RecordedRequest] = []
    private var recordedPutWrites: [(userID: Int, write: DirectionWrite)] = []
    private var catalogSeriesJSON: String = #"{"series":[],"unfiled":[]}"#
    private var catalogSeriesHits: Int = 0
    private var snapshotUserOverride: Int?

    init(
        host: String = "dir-sync-\(UUID().uuidString.lowercased()).example",
        tokenToUserID: [String: Int] = [:],
        noAuthUserID: Int? = nil,
        supportsReadingDirection: Bool = true,
        supportsMeEndpoint: Bool = true
    ) {
        self.host = host
        self.tokenToUserID = tokenToUserID
        self.noAuthUserID = noAuthUserID
        self.supportsReadingDirection = supportsReadingDirection
        self.supportsMeEndpoint = supportsMeEndpoint
        CoordinatorMockURLProtocol.register(host: host) { [weak self] request, body in
            guard let self else {
                throw URLError(.cancelled)
            }
            return try self.handle(request: request, body: body)
        }
    }

    func unregister() {
        CoordinatorMockURLProtocol.unregister(host: host)
    }

    func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoordinatorMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    func setSupportsReadingDirection(_ supported: Bool) {
        lock.withLock { supportsReadingDirection = supported }
    }

    func setForcedError(_ code: URLError.Code?) {
        lock.withLock { forcedError = code }
    }

    func setForcedDirectionStatus(_ status: Int?) {
        lock.withLock { forcedDirectionStatus = status }
    }

    func setForcedCatalogStatus(_ status: Int?) {
        lock.withLock { forcedCatalogStatus = status }
    }

    func setSnapshotUserOverride(_ userID: Int?) {
        lock.withLock { snapshotUserOverride = userID }
    }

    func setRejectedTargets(_ targets: Set<DirectionTarget>) {
        lock.withLock { rejectedTargets = targets }
    }

    func dropNextPut204(forAuthorization auth: String) {
        lock.withLock { dropNextPut204ForAuth = auth }
    }

    func setHoldHook(_ hook: (@Sendable (URLRequest, Data?) -> Void)?) {
        lock.withLock { holdHook = hook }
    }

    func seedServerEntry(
        userID: Int,
        target: DirectionTarget,
        direction: ReadingDirection?,
        revision: Int64 = 1
    ) {
        lock.withLock {
            var userEntries = entriesByUser[userID, default: [:]]
            userEntries[target] = StoredEntry(direction: direction, revision: revision)
            entriesByUser[userID] = userEntries
        }
    }

    func serverSnapshot(userID: Int) -> [DirectionTarget: ReadingDirection?] {
        lock.withLock {
            let map = entriesByUser[userID] ?? [:]
            return map.mapValues(\.direction)
        }
    }

    func requests() -> [RecordedRequest] {
        lock.withLock { recorded }
    }

    func clearRequests() {
        lock.withLock {
            recorded.removeAll()
            recordedPutWrites.removeAll()
            catalogSeriesHits = 0
        }
    }

    func putWrites(forUserID userID: Int? = nil) -> [DirectionWrite] {
        lock.withLock {
            recordedPutWrites
                .filter { userID == nil || $0.userID == userID }
                .map(\.write)
        }
    }

    func catalogHitCount() -> Int {
        lock.withLock { catalogSeriesHits }
    }

    private func handle(request: URLRequest, body: Data?) throws -> (HTTPURLResponse, Data) {
        guard let url = request.url else {
            throw URLError(.badURL)
        }
        let method = request.httpMethod ?? "GET"
        let path = url.path
        let auth = request.value(forHTTPHeaderField: "Authorization")

        let hook = lock.withLock { () -> (@Sendable (URLRequest, Data?) -> Void)? in
            recorded.append(RecordedRequest(method: method, path: path, authorization: auth, body: body))
            return holdHook
        }
        hook?(request, body)

        if let errorCode = lock.withLock({ forcedError }) {
            throw URLError(errorCode)
        }

        if path == "/api/library/status" {
            return response(url: url, status: 404, body: Data())
        }
        if path == "/api/library/series" {
            let (json, forcedStatus) = lock.withLock { () -> (String, Int?) in
                catalogSeriesHits += 1
                return (catalogSeriesJSON, forcedCatalogStatus)
            }
            if let forcedStatus {
                return response(url: url, status: forcedStatus, body: Data("forced catalog error".utf8))
            }
            return response(url: url, status: 200, body: Data(json.utf8))
        }

        let resolvedUserID: Int? = lock.withLock {
            if let auth, let id = tokenToUserID[auth] {
                return id
            }
            if auth == nil, let noAuthUserID {
                return noAuthUserID
            }
            return nil
        }
        guard let userID = resolvedUserID else {
            return response(url: url, status: 401, body: Data("unauthorized".utf8))
        }

        if path == "/api/me" && method == "GET" {
            let hasMe = lock.withLock { supportsMeEndpoint }
            guard hasMe else {
                return response(url: url, status: 404, body: Data())
            }
            let payload = #"{"user_id":\#(userID)}"#
            return response(url: url, status: 200, body: Data(payload.utf8))
        }

        if path == "/api/me/reading-direction" {
            if let forcedStatus = lock.withLock({ forcedDirectionStatus }) {
                return response(url: url, status: forcedStatus, body: Data("forced error".utf8))
            }
            let supported = lock.withLock { supportsReadingDirection }
            guard supported else {
                return response(url: url, status: 404, body: Data("not found".utf8))
            }

            if method == "GET" {
                let snapshot = lock.withLock { () -> DirectionSnapshot in
                    let userEntries = entriesByUser[userID] ?? [:]
                    let entries = userEntries.map { target, entry in
                        DirectionEntry(target: target, direction: entry.direction, revision: entry.revision)
                    }
                    let reportedUser = snapshotUserOverride ?? userID
                    return DirectionSnapshot(userID: reportedUser, entries: entries)
                }
                let data = try JSONEncoder().encode(snapshot)
                return response(url: url, status: 200, body: data)
            }

            if method == "PUT" {
                guard let body else {
                    return response(url: url, status: 400, body: Data("missing body".utf8))
                }
                let write = try JSONDecoder().decode(DirectionWrite.self, from: body)

                let shouldDrop204: Bool = lock.withLock {
                    if rejectedTargets.contains(write.target) {
                        return false
                    }
                    recordedPutWrites.append((userID: userID, write: write))

                    var writers = writerSequenceByUser[userID, default: [:]]
                    let writerKey = write.writer.lowercased()
                    let previousSeq = writers[writerKey] ?? 0
                    if write.sequence > previousSeq {
                        writers[writerKey] = write.sequence
                        writerSequenceByUser[userID] = writers

                        var userEntries = entriesByUser[userID, default: [:]]
                        if let existing = userEntries[write.target] {
                            if !write.seed {
                                userEntries[write.target] = StoredEntry(
                                    direction: write.direction,
                                    revision: existing.revision + 1
                                )
                            }
                        } else {
                            userEntries[write.target] = StoredEntry(
                                direction: write.direction,
                                revision: 1
                            )
                        }
                        entriesByUser[userID] = userEntries
                    }

                    if let dropAuth = dropNextPut204ForAuth, dropAuth == auth {
                        dropNextPut204ForAuth = nil
                        return true
                    }
                    return false
                }

                if lock.withLock({ rejectedTargets.contains(write.target) }) {
                    return response(url: url, status: 404, body: Data("target not found".utf8))
                }

                if shouldDrop204 {
                    throw URLError(.networkConnectionLost)
                }

                return response(url: url, status: 204, body: Data())
            }
        }

        return response(url: url, status: 404, body: Data())
    }

    private func response(url: URL, status: Int, body: Data) -> (HTTPURLResponse, Data) {
        let http = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (http, body)
    }
}

/// Thread-safe one-shot signal for synchronizing mock URLProtocol handlers with async tests.
private final class AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard !signaled else { return [] }
            signaled = true
            let current = waiters
            waiters.removeAll()
            return current
        }
        for waiter in toResume {
            waiter.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadySignaled: Bool = lock.withLock {
                if signaled {
                    return true
                }
                waiters.append(continuation)
                return false
            }
            if alreadySignaled {
                continuation.resume()
            }
        }
    }
}

/// Thread-safe box for mutable values captured in `@MainActor` test closures.
private final class MutableBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }
}

private func makeEphemeralDefaults() -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suiteName = "taiyaku.direction.test.\(UUID().uuidString)"
    let defaults = InMemoryUserDefaults(suiteName: suiteName)
    return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
}

// MARK: - DirectionCoordinator Tests

@Suite("DirectionCoordinatorTests")
struct DirectionCoordinatorTests {
    @Test @MainActor func directionTwoDevices() async throws {
        let credsA = SourceCredentials.apiKey("tyk_device_a")
        let credsB = SourceCredentials.apiKey("tyk_device_b")
        let server = MockDirectionServer(
            tokenToUserID: [
                credsA.authorizationHeaderValue: 7,
                credsB.authorizationHeaderValue: 7,
            ],
            supportsReadingDirection: true
        )
        defer { server.unregister() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-two-devices-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbAURL = tempDir.appendingPathComponent("device-a.sqlite")
        let dbBURL = tempDir.appendingPathComponent("device-b.sqlite")
        let dbA = try DatabaseManager.onDisk(url: dbAURL)
        let dbB = try DatabaseManager.onDisk(url: dbBURL)
        let (defaultsA, cleanupDefaultsA) = makeEphemeralDefaults()
        let (defaultsB, cleanupDefaultsB) = makeEphemeralDefaults()
        defer {
            cleanupDefaultsA()
            cleanupDefaultsB()
        }

        // Device A is a legacy LTR install; Device B is a new RTL install.
        let deviceDefaultA = MutableBox<ReadingDirection>(.ltr)
        let deviceDefaultB = MutableBox<ReadingDirection>(.rtl)

        let sourceA = Source(
            id: "tyk-a",
            kind: .taiyaku,
            name: "Home",
            baseURL: server.baseURL,
            authRef: "source.tyk-a"
        )
        let sourceB = Source(
            id: "tyk-b",
            kind: .taiyaku,
            name: "Home",
            baseURL: server.baseURL,
            authRef: "source.tyk-b"
        )

        var coordinatorA = DirectionCoordinator(
            store: DirectionStore(database: dbA),
            userDefaults: defaultsA,
            urlSession: server.makeSession(),
            deviceDefault: { deviceDefaultA.get() },
            credentialsProvider: { _ in credsA }
        )
        let coordinatorB = DirectionCoordinator(
            store: DirectionStore(database: dbB),
            userDefaults: defaultsB,
            urlSession: server.makeSession(),
            deviceDefault: { deviceDefaultB.get() },
            credentialsProvider: { _ in credsB }
        )

        let series10 = DirectionContext(target: .series(10), libraries: [.library(1)])
        let series42 = DirectionContext(target: .series(42), libraries: [.library(1)])
        let workSolo = DirectionContext(target: .work(slug: "one-shot"), libraries: [.library(2)])

        // Before first sync, each device sees its own device default locally.
        #expect(coordinatorA.choice(for: series10, source: sourceA) == DirectionChoice(override: nil, inherited: .ltr))
        #expect(coordinatorB.choice(for: series10, source: sourceB) == DirectionChoice(override: nil, inherited: .rtl))

        // Device A syncs first and seeds the missing account global with its legacy LTR default.
        await coordinatorA.sync(source: sourceA)
        #expect(server.serverSnapshot(userID: 7)[.global] == .ltr)
        #expect(coordinatorA.choice(for: DirectionContext(target: .global), source: sourceA).effective == .ltr)

        // Device B syncs second: adopts account global LTR without overwriting B's device default (RTL).
        await coordinatorB.sync(source: sourceB)
        #expect(coordinatorB.choice(for: DirectionContext(target: .global), source: sourceB).effective == .ltr)
        #expect(coordinatorB.choice(for: series10, source: sourceB) == DirectionChoice(override: nil, inherited: .ltr))
        #expect(deviceDefaultB.get() == .rtl)

        // Both devices edit different keys independently and converge.
        try coordinatorA.set(.rtl, for: .library(1), source: sourceA)
        try coordinatorB.set(.ltr, for: .series(42), source: sourceB)
        try coordinatorB.set(.rtl, for: .work(slug: "one-shot"), source: sourceB)

        await coordinatorA.sync(source: sourceA)
        await coordinatorB.sync(source: sourceB)
        await coordinatorA.sync(source: sourceA)

        for ctx in [series10, series42, workSolo] {
            #expect(coordinatorA.choice(for: ctx, source: sourceA) == coordinatorB.choice(for: ctx, source: sourceB))
        }
        #expect(coordinatorA.choice(for: series10, source: sourceA) == DirectionChoice(override: nil, inherited: .rtl))
        #expect(coordinatorA.choice(for: series42, source: sourceA) == DirectionChoice(override: .ltr, inherited: .rtl))
        #expect(coordinatorA.choice(for: workSolo, source: sourceA) == DirectionChoice(override: .rtl, inherited: .ltr))

        // Device A goes offline, clears series 42, relaunches while still offline, then reconnects.
        server.setForcedError(.notConnectedToInternet)
        try coordinatorA.set(nil, for: .series(42), source: sourceA)
        await coordinatorA.sync(source: sourceA)
        #expect(coordinatorA.choice(for: series42, source: sourceA) == DirectionChoice(override: nil, inherited: .rtl))

        // Relaunch Device A with a fresh DatabaseManager on disk + fresh DirectionCoordinator using same UserDefaults.
        let relaunchedDBA = try DatabaseManager.onDisk(url: dbAURL)
        coordinatorA = DirectionCoordinator(
            store: DirectionStore(database: relaunchedDBA),
            userDefaults: defaultsA,
            urlSession: server.makeSession(),
            deviceDefault: { deviceDefaultA.get() },
            credentialsProvider: { _ in credsA }
        )

        // Still offline after relaunch: cleared override and cached library choice remain intact.
        #expect(coordinatorA.choice(for: series42, source: sourceA) == DirectionChoice(override: nil, inherited: .rtl))
        #expect(coordinatorA.choice(for: workSolo, source: sourceA) == DirectionChoice(override: .rtl, inherited: .ltr))

        // Reconnect and sync both devices; both must converge with series 42 cleared.
        server.setForcedError(nil)
        await coordinatorA.sync(source: sourceA)
        await coordinatorB.sync(source: sourceB)

        #expect(coordinatorA.choice(for: series42, source: sourceA) == DirectionChoice(override: nil, inherited: .rtl))
        #expect(coordinatorB.choice(for: series42, source: sourceB) == DirectionChoice(override: nil, inherited: .rtl))
        #expect(coordinatorA.choice(for: series10, source: sourceA) == coordinatorB.choice(for: series10, source: sourceB))
        #expect(coordinatorA.choice(for: workSolo, source: sourceA) == coordinatorB.choice(for: workSolo, source: sourceB))
    }

    @Test @MainActor func directionLostAck() async throws {
        let credsA = SourceCredentials.apiKey("tyk_lost_a")
        let credsB = SourceCredentials.apiKey("tyk_lost_b")
        let server = MockDirectionServer(
            tokenToUserID: [
                credsA.authorizationHeaderValue: 7,
                credsB.authorizationHeaderValue: 7,
            ],
            supportsReadingDirection: true
        )
        defer { server.unregister() }

        let dbA = try DatabaseManager.inMemory()
        let dbB = try DatabaseManager.inMemory()
        let (defaultsA, cleanupA) = makeEphemeralDefaults()
        let (defaultsB, cleanupB) = makeEphemeralDefaults()
        defer {
            cleanupA()
            cleanupB()
        }

        let sourceA = Source(id: "tyk-a", kind: .taiyaku, name: "Home", baseURL: server.baseURL, authRef: "source.tyk-a")
        let sourceB = Source(id: "tyk-b", kind: .taiyaku, name: "Home", baseURL: server.baseURL, authRef: "source.tyk-b")

        let coordinatorA = DirectionCoordinator(
            store: DirectionStore(database: dbA),
            userDefaults: defaultsA,
            urlSession: server.makeSession(),
            deviceDefault: { .rtl },
            credentialsProvider: { _ in credsA }
        )
        let coordinatorB = DirectionCoordinator(
            store: DirectionStore(database: dbB),
            userDefaults: defaultsB,
            urlSession: server.makeSession(),
            deviceDefault: { .rtl },
            credentialsProvider: { _ in credsB }
        )

        // Initial sync establishes bindings and global RTL.
        await coordinatorA.sync(source: sourceA)
        await coordinatorB.sync(source: sourceB)

        let ctx42 = DirectionContext(target: .series(42))

        // Server applies A's write (LTR) but drops the 204 response.
        server.dropNextPut204(forAuthorization: credsA.authorizationHeaderValue)
        try coordinatorA.set(.ltr, for: .series(42), source: sourceA)
        await coordinatorA.sync(source: sourceA)

        // Server received A's write, and A still holds it frozen for retry.
        #expect(server.serverSnapshot(userID: 7)[.series(42)] == .ltr)
        let scopeA = DirectionScope.remote(sourceID: sourceA.id, serverURL: server.baseURL, userID: 7)
        let frozenBeforeRetry = try #require(try DirectionStore(database: dbA).frozenWrite(in: scopeA))
        #expect(frozenBeforeRetry.target == .series(42))
        #expect(frozenBeforeRetry.direction == .ltr)

        // Device B changes the same key to RTL and syncs cleanly.
        try coordinatorB.set(.rtl, for: .series(42), source: sourceB)
        await coordinatorB.sync(source: sourceB)
        #expect(server.serverSnapshot(userID: 7)[.series(42)] == .rtl)

        // Device A retries its frozen write; server ignores duplicate sequence, so B's RTL wins.
        await coordinatorA.sync(source: sourceA)
        #expect(server.serverSnapshot(userID: 7)[.series(42)] == .rtl)
        #expect(coordinatorA.choice(for: ctx42, source: sourceA).override == .rtl)
        #expect(coordinatorB.choice(for: ctx42, source: sourceB).override == .rtl)

        // Now verify a fresh offline edit delivered last wins instead.
        server.setForcedError(.notConnectedToInternet)
        try coordinatorA.set(.ltr, for: .series(42), source: sourceA)
        await coordinatorA.sync(source: sourceA)
        #expect(coordinatorA.choice(for: ctx42, source: sourceA).override == .ltr)

        server.setForcedError(nil)
        await coordinatorA.sync(source: sourceA)
        await coordinatorB.sync(source: sourceB)

        #expect(server.serverSnapshot(userID: 7)[.series(42)] == .ltr)
        #expect(coordinatorA.choice(for: ctx42, source: sourceA).override == .ltr)
        #expect(coordinatorB.choice(for: ctx42, source: sourceB).override == .ltr)
    }

    @Test @MainActor func directionHeldResponseAcrossSaveSourceReplacement() async throws {
        let credsUserA = SourceCredentials.apiKey("tyk_user_a")
        let credsUserB = SourceCredentials.apiKey("tyk_user_b")

        let server1 = MockDirectionServer(
            tokenToUserID: [
                credsUserA.authorizationHeaderValue: 7,
                credsUserB.authorizationHeaderValue: 8,
            ],
            supportsReadingDirection: true
        )
        let server2 = MockDirectionServer(
            tokenToUserID: [
                credsUserB.authorizationHeaderValue: 8,
            ],
            supportsReadingDirection: true
        )
        defer {
            server1.unregister()
            server2.unregister()
        }

        server1.seedServerEntry(userID: 7, target: .global, direction: .ltr, revision: 1)
        server1.seedServerEntry(userID: 7, target: .series(55), direction: .ltr, revision: 1)
        server1.seedServerEntry(userID: 8, target: .global, direction: .rtl, revision: 1)
        server2.seedServerEntry(userID: 8, target: .global, direction: .rtl, revision: 1)

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanupDefaults) = makeEphemeralDefaults()
        defer { cleanupDefaults() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoordinatorMockURLProtocol.self]
        let sharedSession = URLSession(configuration: config)

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: sharedSession
        )

        // Initial source points to server1 as User A (id 7).
        let sourceA = try await env.saveSource(
            kind: .taiyaku,
            name: "Main",
            baseURL: server1.baseURL,
            sourceCredentials: credsUserA,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: sourceA)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(55)), source: sourceA).override == .ltr)

        // Queue a pending edit on User A (series 99 = LTR) and hold its PUT in flight.
        let putEntered = AsyncSignal()
        let releasePut = DispatchSemaphore(value: 0)
        server1.setHoldHook { request, _ in
            if request.httpMethod == "PUT" && request.url?.path == "/api/me/reading-direction" {
                putEntered.signal()
                _ = releasePut.wait(timeout: .now() + 5)
            }
        }

        env.directionCoordinator.autoSyncOnEdit = false
        try env.directionCoordinator.set(.ltr, for: .series(99), source: sourceA)
        let stalePutTask = Task { @MainActor in
            await env.directionCoordinator.sync(source: sourceA)
        }
        // Wait until User A's PUT is actively in flight on server1.
        await putEntered.wait()

        // Replace credentials on the SAME source ID to switch to User B (id 8) on server1.
        let sourceB = try await env.saveSource(
            existingID: sourceA.id,
            kind: .taiyaku,
            name: "Main",
            baseURL: server1.baseURL,
            sourceCredentials: credsUserB,
            replaceCredentials: true
        )

        // Immediately after saveSource (before User B ever syncs), User A's cached binding must be invalidated.
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(55)), source: sourceB).override == nil)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(99)), source: sourceB).override == nil)

        // Release User A's held PUT 204 BEFORE User B syncs and prunes User A's scope, and wait
        // deterministically for the fenced task to finish: User A's frozen row must remain unacknowledged.
        server1.setHoldHook(nil)
        releasePut.signal()
        await stalePutTask.value

        let scopeA = DirectionScope.remote(sourceID: sourceA.id, serverURL: server1.baseURL, userID: 7)
        #expect(try env.directionStore.freezeNext(in: scopeA)?.target == .series(99))

        // User B can sync immediately and User A's pending edit must not replay to User B.
        await env.directionCoordinator.sync(source: sourceB)
        #expect(server1.serverSnapshot(userID: 8)[.series(99)] == nil)
        #expect(server1.putWrites(forUserID: 8).allSatisfy { $0.target != .series(99) })
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(55)), source: sourceB) == DirectionChoice(override: nil, inherited: .rtl))
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(99)), source: sourceB) == DirectionChoice(override: nil, inherited: .rtl))
        #expect(try env.directionStore.hasPendingWrites(in: scopeA) == false)

        // Now hold a GET snapshot on server1 (User B) across saveSource switching to server2 (new URL).
        let getEntered = AsyncSignal()
        let releaseGet = DispatchSemaphore(value: 0)
        server1.seedServerEntry(userID: 8, target: .series(77), direction: .ltr, revision: 2)
        server1.setHoldHook { request, _ in
            if request.httpMethod == "GET" && request.url?.path == "/api/me/reading-direction" {
                getEntered.signal()
                _ = releaseGet.wait(timeout: .now() + 5)
            }
        }

        let staleSyncTask = Task { @MainActor in
            await env.directionCoordinator.sync(source: sourceB)
        }
        await getEntered.wait()

        let sourceServer2 = try await env.saveSource(
            existingID: sourceA.id,
            kind: .taiyaku,
            name: "Main",
            baseURL: server2.baseURL,
            sourceCredentials: credsUserB,
            replaceCredentials: true
        )

        // Release server1's held GET snapshot after switching to server2.
        server1.setHoldHook(nil)
        releaseGet.signal()
        await staleSyncTask.value

        // Stale snapshot from server1 (series 77 = LTR) must NOT have been written to server1's scope or server2.
        let scopeBServer1 = DirectionScope.remote(sourceID: sourceA.id, serverURL: server1.baseURL, userID: 8)
        #expect(try env.directionStore.choices(in: scopeBServer1)[.series(77)] == nil)

        await env.directionCoordinator.sync(source: sourceServer2)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(77)), source: sourceServer2) == DirectionChoice(override: nil, inherited: .rtl))
        #expect(server2.serverSnapshot(userID: 8)[.series(77)] == nil)
    }

    @Test @MainActor func directionOlderServerUpgrade() async throws {
        let creds = SourceCredentials.apiKey("tyk_old_server")
        let server = MockDirectionServer(
            tokenToUserID: [creds.authorizationHeaderValue: 7],
            supportsReadingDirection: false
        )
        defer { server.unregister() }

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanupDefaults) = makeEphemeralDefaults()
        defer { cleanupDefaults() }

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: server.makeSession()
        )
        let source = try await env.saveSource(
            kind: .taiyaku,
            name: "Old Server",
            baseURL: server.baseURL,
            sourceCredentials: creds,
            replaceCredentials: true
        )

        // 1. GET 404 after successful /api/me puts the source into local-only mode without failing catalog refresh.
        try await env.refreshSource(source)
        #expect(env.directionCoordinator.isLocalOnly(source) == true)

        // Local edits work while unsupported and send no PUT traffic.
        server.clearRequests()
        try env.directionCoordinator.set(.ltr, for: .library(1), source: source)
        try env.directionCoordinator.set(.ltr, for: .series(10), source: source)
        try env.directionCoordinator.set(.rtl, for: .series(20), source: source)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(10), libraries: [.library(1)]), source: source).override == .ltr)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(20), libraries: [.library(1)]), source: source).override == .rtl)
        #expect(server.requests().isEmpty)

        // 2. Server upgrades with existing remote choice on series 10 (RTL) and explicit remote clear on series 20 (nil).
        server.setSupportsReadingDirection(true)
        server.seedServerEntry(userID: 7, target: .series(10), direction: .rtl, revision: 1)
        server.seedServerEntry(userID: 7, target: .series(20), direction: nil, revision: 2)

        try await env.refreshSource(source)
        #expect(env.directionCoordinator.isLocalOnly(source) == false)

        // Untouched library 1 and global were seeded; existing remote series 10 and remote clear on series 20 were preserved.
        let upgradedSnapshot = server.serverSnapshot(userID: 7)
        #expect(upgradedSnapshot[.library(1)] == .ltr)
        #expect(upgradedSnapshot[.global] == .rtl)
        #expect(upgradedSnapshot[.series(10)] == .rtl)
        #expect(upgradedSnapshot[.series(20)] == Optional<ReadingDirection>.none)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(10), libraries: [.library(1)]), source: source).override == .rtl)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(20), libraries: [.library(1)]), source: source) == DirectionChoice(override: nil, inherited: .ltr))

        // Every migrated write must have been sent as a seed.
        let upgradePuts = server.putWrites(forUserID: 7)
        let allMigratedWereSeeds = upgradePuts.allSatisfy { $0.seed }
        #expect(allMigratedWereSeeds)
        #expect(!upgradePuts.contains { $0.target == .series(20) })

        // 3. Timeouts preserve pending edits and never reinterpret outages as unsupported.
        server.setForcedError(.timedOut)
        try env.directionCoordinator.set(.rtl, for: .series(30), source: source)
        await env.directionCoordinator.sync(source: source)
        #expect(env.directionCoordinator.isLocalOnly(source) == false)
        let remoteScope = DirectionScope.remote(sourceID: source.id, serverURL: server.baseURL, userID: 7)
        #expect(try env.directionStore.hasPendingWrites(in: remoteScope) == true)

        // 4. PUT 404 drops only the rejected target while valid pending edits still upload.
        server.setForcedError(nil)
        server.setRejectedTargets([.series(404)])
        try env.directionCoordinator.set(.ltr, for: .series(404), source: source)
        await env.directionCoordinator.sync(source: source)
        #expect(try env.directionStore.hasPendingWrites(in: remoteScope) == false)
        #expect(server.serverSnapshot(userID: 7)[.series(30)] == .rtl)
        #expect(server.serverSnapshot(userID: 7)[.series(404)] == nil)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(404), libraries: [.library(1)]), source: source).override == nil)

        // 5. No preference traffic for OPDS or local import sources.
        let opdsSource = try await env.saveSource(
            kind: .opds,
            name: "OPDS",
            baseURL: server.baseURL,
            sourceCredentials: nil,
            replaceCredentials: true
        )
        let localSource = try await env.saveSource(
            kind: .local,
            name: "Local Imports",
            baseURL: nil,
            sourceCredentials: nil,
            replaceCredentials: true
        )

        server.clearRequests()
        try env.directionCoordinator.set(.ltr, for: .localSource, source: opdsSource)
        try env.directionCoordinator.set(.rtl, for: .localTitle("pub-1"), source: opdsSource)
        try env.directionCoordinator.set(.ltr, for: .localSeries("imported"), source: localSource)
        await env.directionCoordinator.sync(source: opdsSource)
        await env.directionCoordinator.sync(source: localSource)
        #expect(server.requests().isEmpty)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .localTitle("pub-1"), libraries: [.localSource]), source: opdsSource) == DirectionChoice(override: .rtl, inherited: .ltr))
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .localSeries("imported"), libraries: [.localSource]), source: localSource) == DirectionChoice(override: .ltr, inherited: .rtl))

        // 6. Foreground sync runs reading-direction sync exactly ONCE on both non-throttled and throttled activation.
        server.clearRequests()
        let t0 = (env.lastAutoRefreshDate ?? Date()).addingTimeInterval(env.autoRefreshCooldown + 10)
        await env.refreshOnForegroundIfNeeded(now: t0)
        #expect(server.catalogHitCount() == 1)
        let nonThrottledDirectionGets = server.requests().filter {
            $0.path == "/api/me/reading-direction" && $0.method == "GET"
        }
        #expect(nonThrottledDirectionGets.count == 1)

        // Server changes series 30 remotely while device is inside 60s catalog cooldown.
        server.seedServerEntry(userID: 7, target: .series(30), direction: .ltr, revision: 9)
        server.clearRequests()
        await env.refreshOnForegroundIfNeeded(now: t0.addingTimeInterval(20))

        // Catalog refresh was throttled (0 hits to /api/library/series), and direction sync ran exactly once.
        #expect(server.catalogHitCount() == 0)
        let throttledDirectionGets = server.requests().filter {
            $0.path == "/api/me/reading-direction" && $0.method == "GET"
        }
        #expect(throttledDirectionGets.count == 1)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(30)), source: source).override == .ltr)

        // Outside cooldown when catalog refresh fails, reading-direction sync still runs exactly once.
        server.seedServerEntry(userID: 7, target: .series(30), direction: .rtl, revision: 10)
        server.setForcedCatalogStatus(500)
        server.clearRequests()
        await env.refreshOnForegroundIfNeeded(now: t0.addingTimeInterval(env.autoRefreshCooldown + 10))
        server.setForcedCatalogStatus(nil)
        #expect(server.catalogHitCount() == 1)
        let failedCatalogDirectionGets = server.requests().filter {
            $0.path == "/api/me/reading-direction" && $0.method == "GET"
        }
        #expect(failedCatalogDirectionGets.count == 1)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(30)), source: source).override == .rtl)
    }

    @Test @MainActor func directionPreDetectionExplicitEditIsNotSeed() async throws {
        let creds = SourceCredentials.apiKey("tyk_pre_detect")
        let server = MockDirectionServer(
            tokenToUserID: [creds.authorizationHeaderValue: 7],
            supportsReadingDirection: true
        )
        defer { server.unregister() }

        // Server already has an explicit choice for series 12 (RTL) and global (RTL).
        server.seedServerEntry(userID: 7, target: .global, direction: .rtl, revision: 1)
        server.seedServerEntry(userID: 7, target: .series(12), direction: .rtl, revision: 1)

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let source = Source(id: "tyk-pre", kind: .taiyaku, name: "Pre", baseURL: server.baseURL, authRef: "source.tyk-pre")
        let coordinator = DirectionCoordinator(
            store: DirectionStore(database: db),
            userDefaults: defaults,
            urlSession: server.makeSession(),
            deviceDefault: { .ltr },
            credentialsProvider: { _ in creds }
        )

        // Start offline before first capability detection; user makes an explicit edit on series 12 (LTR).
        server.setForcedError(.notConnectedToInternet)
        try coordinator.set(.ltr, for: .series(12), source: source)
        await coordinator.sync(source: source)
        // Temporary outage must not mark server unsupported.
        #expect(coordinator.isLocalOnly(source) == false)
        #expect(coordinator.choice(for: DirectionContext(target: .series(12)), source: source).override == .ltr)

        // Reconnect: explicit pre-detection edit is sent with seed=false (overriding server's RTL),
        // while untouched global stays server's RTL (never overwritten by device legacy LTR default).
        server.setForcedError(nil)
        await coordinator.sync(source: source)
        let puts = server.putWrites(forUserID: 7)
        #expect(puts.contains { $0.target == .series(12) && $0.direction == .ltr && $0.seed == false })
        #expect(server.serverSnapshot(userID: 7)[.series(12)] == .ltr)
        #expect(server.serverSnapshot(userID: 7)[.global] == .rtl)
    }

    @Test @MainActor func directionUnsupportedUpgradeRejectsDifferentAccountSeed() async throws {
        let credsUser7 = SourceCredentials.apiKey("tyk_u7")
        let credsUser8 = SourceCredentials.apiKey("tyk_u8")
        let server = MockDirectionServer(
            tokenToUserID: [
                credsUser7.authorizationHeaderValue: 7,
                credsUser8.authorizationHeaderValue: 8,
            ],
            supportsReadingDirection: false
        )
        defer { server.unregister() }

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let activeCreds = MutableBox<SourceCredentials>(credsUser7)
        let source = Source(id: "tyk-switch-old", kind: .taiyaku, name: "Old", baseURL: server.baseURL, authRef: "source.tyk-switch-old")
        let coordinator = DirectionCoordinator(
            store: DirectionStore(database: db),
            userDefaults: defaults,
            urlSession: server.makeSession(),
            deviceDefault: { .rtl },
            credentialsProvider: { _ in activeCreds.get() }
        )

        // Detect unsupported server as User 7 and save local choices.
        await coordinator.sync(source: source)
        #expect(coordinator.isLocalOnly(source) == true)
        try coordinator.set(.ltr, for: .series(88), source: source)
        #expect(coordinator.choice(for: DirectionContext(target: .series(88)), source: source).override == .ltr)

        // Upgrade server, but credentials now authenticate as User 8 (different account).
        server.setSupportsReadingDirection(true)
        activeCreds.set(credsUser8)

        await coordinator.sync(source: source)
        #expect(coordinator.isLocalOnly(source) == false)
        // User 7's local choice for series 88 must NOT migrate into User 8.
        #expect(server.serverSnapshot(userID: 8)[.series(88)] == nil)
        #expect(coordinator.choice(for: DirectionContext(target: .series(88)), source: source).override == nil)
    }

    @Test @MainActor func directionCatalogRefreshDoesNotBlockOnDirectionSyncFailure() async throws {
        let creds = SourceCredentials.apiKey("tyk_dir_500")
        let server = MockDirectionServer(
            tokenToUserID: [creds.authorizationHeaderValue: 7],
            supportsReadingDirection: true
        )
        defer { server.unregister() }
        server.setForcedDirectionStatus(500)

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: server.makeSession()
        )
        let source = try await env.saveSource(
            kind: .taiyaku,
            name: "Catalog OK",
            baseURL: server.baseURL,
            sourceCredentials: creds,
            replaceCredentials: true
        )

        // Catalog refresh succeeds despite reading-direction endpoint returning 500.
        try await env.refreshSource(source)
        #expect(server.catalogHitCount() == 1)
        #expect(env.lastErrorMessage == nil)
        #expect(env.directionCoordinator.isLocalOnly(source) == false)
    }

    @Test @MainActor func directionDeleteSourceCleansUpDirectionState() async throws {
        let creds = SourceCredentials.apiKey("tyk_del")
        let server = MockDirectionServer(
            tokenToUserID: [creds.authorizationHeaderValue: 7],
            supportsReadingDirection: true
        )
        defer { server.unregister() }

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: server.makeSession()
        )
        let source = try await env.saveSource(
            kind: .taiyaku,
            name: "Delete Me",
            baseURL: server.baseURL,
            sourceCredentials: creds,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: source)
        try env.directionCoordinator.set(.ltr, for: .series(5), source: source)
        await env.directionCoordinator.sync(source: source)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(5)), source: source).override == .ltr)

        try env.deleteSource(source)
        let scope = DirectionScope.remote(sourceID: source.id, serverURL: server.baseURL, userID: 7)
        #expect(try env.directionStore.choices(in: scope).isEmpty)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(5)), source: source).override == nil)
    }

    @Test @MainActor func directionLostAckFollowedByNewerLocalChoice() async throws {
        let credsA = SourceCredentials.apiKey("tyk_newer_a")
        let credsB = SourceCredentials.apiKey("tyk_newer_b")
        let server = MockDirectionServer(
            tokenToUserID: [
                credsA.authorizationHeaderValue: 7,
                credsB.authorizationHeaderValue: 7,
            ],
            supportsReadingDirection: true
        )
        defer { server.unregister() }

        let dbA = try DatabaseManager.inMemory()
        let dbB = try DatabaseManager.inMemory()
        let (defaultsA, cleanupA) = makeEphemeralDefaults()
        let (defaultsB, cleanupB) = makeEphemeralDefaults()
        defer {
            cleanupA()
            cleanupB()
        }

        let sourceA = Source(id: "tyk-a", kind: .taiyaku, name: "Home", baseURL: server.baseURL, authRef: "source.tyk-a")
        let sourceB = Source(id: "tyk-b", kind: .taiyaku, name: "Home", baseURL: server.baseURL, authRef: "source.tyk-b")

        let coordinatorA = DirectionCoordinator(
            store: DirectionStore(database: dbA),
            userDefaults: defaultsA,
            urlSession: server.makeSession(),
            deviceDefault: { .rtl },
            credentialsProvider: { _ in credsA }
        )
        let coordinatorB = DirectionCoordinator(
            store: DirectionStore(database: dbB),
            userDefaults: defaultsB,
            urlSession: server.makeSession(),
            deviceDefault: { .rtl },
            credentialsProvider: { _ in credsB }
        )

        await coordinatorA.sync(source: sourceA)
        await coordinatorB.sync(source: sourceB)

        let ctx = DirectionContext(target: .series(42))

        // 1. A sends LTR, server applies it, 204 is lost -> W1 stays frozen.
        server.dropNextPut204(forAuthorization: credsA.authorizationHeaderValue)
        try coordinatorA.set(.ltr, for: .series(42), source: sourceA)
        await coordinatorA.waitForInFlightSync(sourceID: sourceA.id)

        // 2. While offline, A changes its mind to clear series 42 (nil).
        server.setForcedError(.notConnectedToInternet)
        try coordinatorA.set(nil, for: .series(42), source: sourceA)
        await coordinatorA.waitForInFlightSync(sourceID: sourceA.id)
        #expect(coordinatorA.choice(for: ctx, source: sourceA).override == nil)

        // 3. Reconnect: A retries W1 (seq 1, ignored duplicate on server), acknowledges only W1,
        //    then uploads W2 (seq 2, direction: null). The newer local clear wins on both devices.
        server.setForcedError(nil)
        await coordinatorA.sync(source: sourceA)
        await coordinatorB.sync(source: sourceB)

        #expect(server.serverSnapshot(userID: 7)[.series(42)] == Optional<ReadingDirection>.none)
        #expect(coordinatorA.choice(for: ctx, source: sourceA).override == nil)
        #expect(coordinatorB.choice(for: ctx, source: sourceB).override == nil)
    }

    @Test @MainActor func directionSnapshotOwnerMismatchIsRejected() async throws {
        let creds = SourceCredentials.apiKey("tyk_mismatch")
        let server = MockDirectionServer(
            tokenToUserID: [creds.authorizationHeaderValue: 7],
            supportsReadingDirection: true
        )
        defer { server.unregister() }

        server.seedServerEntry(userID: 7, target: .series(50), direction: .ltr, revision: 1)
        // Corrupt snapshot reports user_id 99 instead of /api/me user_id 7.
        server.setSnapshotUserOverride(99)

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let source = Source(id: "tyk-mm", kind: .taiyaku, name: "Mismatch", baseURL: server.baseURL, authRef: "source.tyk-mm")
        let coordinator = DirectionCoordinator(
            store: DirectionStore(database: db),
            userDefaults: defaults,
            urlSession: server.makeSession(),
            deviceDefault: { .rtl },
            credentialsProvider: { _ in creds }
        )

        await coordinator.sync(source: source)
        // Mismatched snapshot must not be applied to user 7's scope.
        #expect(coordinator.choice(for: DirectionContext(target: .series(50)), source: source).override == nil)
        let scope = DirectionScope.remote(sourceID: source.id, serverURL: server.baseURL, userID: 7)
        #expect(try DirectionStore(database: db).hasCleanState(in: scope) == false)
    }

    @Test @MainActor func directionOPDSRefreshRetiresRegroupedStandalone() async throws {
        let host = "opds-retire-\(UUID().uuidString.lowercased()).example"
        let baseURL = URL(string: "https://\(host)/opds.json")!
        let opdsJSON = """
        {
          "metadata": { "title": "OPDS Catalog" },
          "publications": [
            {
              "metadata": {
                "identifier": "pub-regrouped",
                "title": "Regrouped Vol 1",
                "belongsTo": {
                  "series": { "name": "Grouped Series", "position": 1 }
                }
              },
              "links": [
                {
                  "href": "https://\(host)/books/vol1.cbz",
                  "rel": "http://opds-spec.org/acquisition",
                  "type": "application/vnd.comicbook+zip"
                }
              ]
            }
          ]
        }
        """
        CoordinatorMockURLProtocol.register(host: host) { request, _ in
            let url = request.url!
            let http = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/opds+json"]
            )!
            return (http, Data(opdsJSON.utf8))
        }
        defer { CoordinatorMockURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoordinatorMockURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: session
        )
        let opdsSource = try await env.saveSource(
            kind: .opds,
            name: "OPDS",
            baseURL: baseURL,
            sourceCredentials: nil,
            replaceCredentials: true
        )

        // Previously standalone publication had a local title override.
        try env.directionCoordinator.set(.ltr, for: .localTitle("pub-regrouped"), source: opdsSource)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .localTitle("pub-regrouped"), libraries: [.localSource]), source: opdsSource).override == .ltr)

        // Authoritative OPDS refresh regroups pub-regrouped into a series and retires its standalone override.
        try await env.refreshSource(opdsSource)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .localTitle("pub-regrouped"), libraries: [.localSource]), source: opdsSource).override == nil)
    }

    @Test @MainActor func directionStagedEditsSurviveStoreFailureDuringMigration() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-dir-staged-failure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Pre-detection staged edits: a failing DirectionStore.edit retains the failed entry in UserDefaults
        //    while allowing a succeeding sibling edit to persist, then retries cleanly once storage recovers.
        do {
            let dbURL = tempDir.appendingPathComponent("pre-detect.sqlite")
            let db = try DatabaseManager.onDisk(url: dbURL)
            let creds = SourceCredentials.apiKey("tyk_staged_pre")
            let server = MockDirectionServer(
                tokenToUserID: [creds.authorizationHeaderValue: 7],
                supportsReadingDirection: true
            )
            defer { server.unregister() }

            let (defaults, cleanup) = makeEphemeralDefaults()
            defer { cleanup() }

            let source = Source(id: "tyk-staged-pre", kind: .taiyaku, name: "Pre", baseURL: server.baseURL)
            let coordinator = DirectionCoordinator(
                store: DirectionStore(database: db),
                userDefaults: defaults,
                urlSession: server.makeSession(),
                deviceDefault: { .rtl },
                credentialsProvider: { _ in creds }
            )
            coordinator.autoSyncOnEdit = false

            try coordinator.set(.ltr, for: .series(12), source: source)
            try coordinator.set(.ltr, for: .series(13), source: source)

            // Inject a SQLite write failure specifically for series 12 in direction_pending_edits.
            var handle: OpaquePointer?
            #expect(sqlite3_open(dbURL.path, &handle) == SQLITE_OK)
            let dbPtr = try #require(handle)
            defer { sqlite3_close(dbPtr) }
            let triggerSQL = """
            CREATE TRIGGER fail_series_12
            BEFORE INSERT ON direction_pending_edits
            WHEN NEW.targetKey = '["series","12"]'
            BEGIN
                SELECT RAISE(ABORT, 'simulated pending edit failure');
            END;
            """
            #expect(sqlite3_exec(dbPtr, triggerSQL, nil, nil, nil) == SQLITE_OK)

            await coordinator.sync(source: source)

            // Both staged edits remain visible locally, and a fresh coordinator reloaded from
            // UserDefaults + SQLite still preserves series 12 (it was NOT cleared before store.edit succeeded).
            #expect(coordinator.choice(for: DirectionContext(target: .series(12)), source: source).override == .ltr)
            #expect(coordinator.choice(for: DirectionContext(target: .series(13)), source: source).override == .ltr)

            let reloaded = DirectionCoordinator(
                store: DirectionStore(database: db),
                userDefaults: defaults,
                urlSession: server.makeSession(),
                deviceDefault: { .rtl },
                credentialsProvider: { _ in creds }
            )
            reloaded.autoSyncOnEdit = false
            #expect(reloaded.choice(for: DirectionContext(target: .series(12)), source: source).override == .ltr)
            #expect(reloaded.choice(for: DirectionContext(target: .series(13)), source: source).override == .ltr)

            // Recover SQLite writes and re-sync: both edits migrate and upload cleanly.
            #expect(sqlite3_exec(dbPtr, "DROP TRIGGER fail_series_12;", nil, nil, nil) == SQLITE_OK)
            await reloaded.sync(source: source)
            #expect(server.serverSnapshot(userID: 7)[.series(12)] == .ltr)
            #expect(server.serverSnapshot(userID: 7)[.series(13)] == .ltr)
        }

        // 2. Unsupported-server local choices: a failing store.edit during server upgrade keeps the failed
        //    choice and its unsupportedLocalBinding intact for retry on the next sync.
        do {
            let dbURL = tempDir.appendingPathComponent("unsupported-upgrade.sqlite")
            let db = try DatabaseManager.onDisk(url: dbURL)
            let creds = SourceCredentials.apiKey("tyk_staged_unsup")
            let server = MockDirectionServer(
                tokenToUserID: [creds.authorizationHeaderValue: 7],
                supportsReadingDirection: false
            )
            defer { server.unregister() }

            let (defaults, cleanup) = makeEphemeralDefaults()
            defer { cleanup() }

            let source = Source(id: "tyk-staged-unsup", kind: .taiyaku, name: "Old", baseURL: server.baseURL)
            let coordinator = DirectionCoordinator(
                store: DirectionStore(database: db),
                userDefaults: defaults,
                urlSession: server.makeSession(),
                deviceDefault: { .rtl },
                credentialsProvider: { _ in creds }
            )
            coordinator.autoSyncOnEdit = false

            await coordinator.sync(source: source)
            #expect(coordinator.isLocalOnly(source) == true)
            try coordinator.set(.ltr, for: .series(44), source: source)

            // Server upgrades, but SQLite rejects migrating series 44 on the first attempt.
            server.setSupportsReadingDirection(true)
            var handle: OpaquePointer?
            #expect(sqlite3_open(dbURL.path, &handle) == SQLITE_OK)
            let dbPtr = try #require(handle)
            defer { sqlite3_close(dbPtr) }
            let triggerSQL = """
            CREATE TRIGGER fail_series_44
            BEFORE INSERT ON direction_pending_edits
            WHEN NEW.targetKey = '["series","44"]'
            BEGIN
                SELECT RAISE(ABORT, 'simulated unsupported migration failure');
            END;
            """
            #expect(sqlite3_exec(dbPtr, triggerSQL, nil, nil, nil) == SQLITE_OK)

            await coordinator.sync(source: source)
            #expect(coordinator.choice(for: DirectionContext(target: .series(44)), source: source).override == .ltr)

            // Drop failure trigger and reload coordinator from UserDefaults: binding + choice survived and now seed!
            #expect(sqlite3_exec(dbPtr, "DROP TRIGGER fail_series_44;", nil, nil, nil) == SQLITE_OK)
            let reloaded = DirectionCoordinator(
                store: DirectionStore(database: db),
                userDefaults: defaults,
                urlSession: server.makeSession(),
                deviceDefault: { .rtl },
                credentialsProvider: { _ in creds }
            )
            reloaded.autoSyncOnEdit = false
            await reloaded.sync(source: source)
            #expect(reloaded.isLocalOnly(source) == false)
            #expect(server.serverSnapshot(userID: 7)[.series(44)] == .ltr)
            #expect(server.putWrites(forUserID: 7).contains { $0.target == .series(44) && $0.seed == true })
        }
    }

    @Test @MainActor func directionMistypedPasswordCorrectionUploadsLocalChoice() async throws {
        let wrongBasic = SourceCredentials.basic(username: "reader", password: "wrong")
        let rightBasic = SourceCredentials.basic(username: "reader", password: "right")
        let wrongKey = SourceCredentials.apiKey("tyk_wrong")
        let rightKey = SourceCredentials.apiKey("tyk_right")
        let userBKey = SourceCredentials.apiKey("tyk_user_b")

        let server = MockDirectionServer(
            tokenToUserID: [
                rightBasic.authorizationHeaderValue: 7,
                rightKey.authorizationHeaderValue: 7,
                userBKey.authorizationHeaderValue: 8,
            ],
            supportsReadingDirection: true
        )
        defer { server.unregister() }

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: server.makeSession()
        )
        env.directionCoordinator.autoSyncOnEdit = false

        // 1. Mistyped basic password -> 401 -> local edit -> corrected password -> sync uploads choice.
        let basicSource = try await env.saveSource(
            kind: .taiyaku,
            name: "Basic",
            baseURL: server.baseURL,
            sourceCredentials: wrongBasic,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: basicSource)
        #expect(env.directionCoordinator.isLocalOnly(basicSource) == false)

        try env.directionCoordinator.set(.ltr, for: .series(15), source: basicSource)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(15)), source: basicSource).override == .ltr)

        let correctedBasic = try await env.saveSource(
            existingID: basicSource.id,
            kind: .taiyaku,
            name: "Basic",
            baseURL: server.baseURL,
            sourceCredentials: rightBasic,
            replaceCredentials: true
        )
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(15)), source: correctedBasic).override == .ltr)

        await env.directionCoordinator.sync(source: correctedBasic)
        #expect(server.serverSnapshot(userID: 7)[.series(15)] == .ltr)
        #expect(server.putWrites(forUserID: 7).contains { $0.target == .series(15) && $0.direction == .ltr && !$0.seed })

        // 2. Mistyped API key -> 401 -> local edit -> corrected API key -> sync uploads choice.
        let keySource = try await env.saveSource(
            kind: .taiyaku,
            name: "Key",
            baseURL: server.baseURL,
            sourceCredentials: wrongKey,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: keySource)
        try env.directionCoordinator.set(.ltr, for: .series(16), source: keySource)

        let correctedKey = try await env.saveSource(
            existingID: keySource.id,
            kind: .taiyaku,
            name: "Key",
            baseURL: server.baseURL,
            sourceCredentials: rightKey,
            replaceCredentials: true
        )
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(16)), source: correctedKey).override == .ltr)

        await env.directionCoordinator.sync(source: correctedKey)
        #expect(server.serverSnapshot(userID: 7)[.series(16)] == .ltr)

        // 3. Verified User A pre-detection edit (after /api/me succeeded, before capability detection)
        //    must stay hidden and never leak to User B after credential replacement.
        server.setForcedDirectionStatus(500)
        let isolatedSource = try await env.saveSource(
            kind: .taiyaku,
            name: "Isolated",
            baseURL: server.baseURL,
            sourceCredentials: rightKey,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: isolatedSource)
        try env.directionCoordinator.set(.ltr, for: .series(17), source: isolatedSource)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(17)), source: isolatedSource).override == .ltr)

        let switchedToUserB = try await env.saveSource(
            existingID: isolatedSource.id,
            kind: .taiyaku,
            name: "Isolated",
            baseURL: server.baseURL,
            sourceCredentials: userBKey,
            replaceCredentials: true
        )
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(17)), source: switchedToUserB).override == nil)

        server.setForcedDirectionStatus(nil)
        await env.directionCoordinator.sync(source: switchedToUserB)
        #expect(server.serverSnapshot(userID: 8)[.series(17)] == nil)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(17)), source: switchedToUserB).override == nil)
    }

    @Test @MainActor func directionSameUsernamePasswordUpdatePreservesOfflineWhileReplacementHides() async throws {
        let basicOld = SourceCredentials.basic(username: "reader", password: "old")
        let basicNew = SourceCredentials.basic(username: "reader", password: "new")
        let basicUserB = SourceCredentials.basic(username: "other", password: "pass")
        let apiKeyUserA = SourceCredentials.apiKey("tyk_user_a")
        let emptyUserKeyA = SourceCredentials.basic(username: "", password: "tyk_empty_a")
        let emptyUserKeyB = SourceCredentials.basic(username: "", password: "tyk_empty_b")

        let server = MockDirectionServer(
            tokenToUserID: [
                basicOld.authorizationHeaderValue: 7,
                basicNew.authorizationHeaderValue: 7,
                apiKeyUserA.authorizationHeaderValue: 7,
                emptyUserKeyA.authorizationHeaderValue: 7,
                basicUserB.authorizationHeaderValue: 8,
                emptyUserKeyB.authorizationHeaderValue: 8,
            ],
            supportsReadingDirection: true
        )
        defer { server.unregister() }

        server.seedServerEntry(userID: 7, target: .global, direction: .rtl, revision: 1)
        server.seedServerEntry(userID: 7, target: .series(55), direction: .ltr, revision: 1)
        server.seedServerEntry(userID: 8, target: .global, direction: .rtl, revision: 1)

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: server.makeSession()
        )
        env.directionCoordinator.autoSyncOnEdit = false

        let source = try await env.saveSource(
            kind: .taiyaku,
            name: "Home",
            baseURL: server.baseURL,
            sourceCredentials: basicOld,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: source)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(55)), source: source).override == .ltr)

        // Go offline and update password for the same basic-auth username.
        server.setForcedError(.notConnectedToInternet)
        let updatedSameUser = try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: "Home",
            baseURL: server.baseURL,
            sourceCredentials: basicNew,
            replaceCredentials: true
        )
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(55)), source: updatedSameUser).override == .ltr)

        try env.directionCoordinator.set(.ltr, for: .series(56), source: updatedSameUser)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(56)), source: updatedSameUser).override == .ltr)

        // Reconnect: next sync still re-verifies /api/me with the new password and uploads the offline edit.
        server.clearRequests()
        server.setForcedError(nil)
        await env.directionCoordinator.sync(source: updatedSameUser)
        #expect(server.requests().contains { $0.path == "/api/me" && $0.authorization == basicNew.authorizationHeaderValue })
        #expect(server.serverSnapshot(userID: 7)[.series(56)] == .ltr)

        // Changing username still clears verifiedBinding offline so User A's choices stay hidden.
        server.setForcedError(.notConnectedToInternet)
        let switchedUsername = try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: "Home",
            baseURL: server.baseURL,
            sourceCredentials: basicUserB,
            replaceCredentials: true
        )
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(55)), source: switchedUsername).override == nil)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(56)), source: switchedUsername).override == nil)

        // Switching auth kind (basic -> API key) also clears verifiedBinding offline until /api/me.
        server.setForcedError(nil)
        let restoredBasic = try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: "Home",
            baseURL: server.baseURL,
            sourceCredentials: basicNew,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: restoredBasic)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(55)), source: restoredBasic).override == .ltr)

        server.setForcedError(.notConnectedToInternet)
        let switchedAuthKind = try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: "Home",
            baseURL: server.baseURL,
            sourceCredentials: apiKeyUserA,
            replaceCredentials: true
        )
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(55)), source: switchedAuthKind).override == nil)

        // Empty-username basic auth behaves like an API key and must never be treated as same username.
        server.setForcedError(nil)
        let emptyUserSource = try await env.saveSource(
            kind: .taiyaku,
            name: "EmptyUser",
            baseURL: server.baseURL,
            sourceCredentials: emptyUserKeyA,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: emptyUserSource)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(55)), source: emptyUserSource).override == .ltr)

        server.setForcedError(.notConnectedToInternet)
        let emptyUserReplaced = try await env.saveSource(
            existingID: emptyUserSource.id,
            kind: .taiyaku,
            name: "EmptyUser",
            baseURL: server.baseURL,
            sourceCredentials: emptyUserKeyB,
            replaceCredentials: true
        )
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(55)), source: emptyUserReplaced).override == nil)
    }

    @Test @MainActor func directionUnsupportedServerCredentialRotationReconcilesByAccount() async throws {
        let credsU7Old = SourceCredentials.apiKey("tyk_u7_old")
        let credsU7New = SourceCredentials.apiKey("tyk_u7_new")
        let credsU8 = SourceCredentials.apiKey("tyk_u8")

        let server = MockDirectionServer(
            tokenToUserID: [
                credsU7Old.authorizationHeaderValue: 7,
                credsU7New.authorizationHeaderValue: 7,
                credsU8.authorizationHeaderValue: 8,
            ],
            supportsReadingDirection: false
        )
        defer { server.unregister() }

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: server.makeSession()
        )
        env.directionCoordinator.autoSyncOnEdit = false

        // 1. Same user rotates API key on an unsupported server -> local choice survives rotation and upgrade.
        let sameUserSource = try await env.saveSource(
            kind: .taiyaku,
            name: "OldSameUser",
            baseURL: server.baseURL,
            sourceCredentials: credsU7Old,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: sameUserSource)
        #expect(env.directionCoordinator.isLocalOnly(sameUserSource) == true)
        try env.directionCoordinator.set(.ltr, for: .series(88), source: sameUserSource)

        let rotatedSameUser = try await env.saveSource(
            existingID: sameUserSource.id,
            kind: .taiyaku,
            name: "OldSameUser",
            baseURL: server.baseURL,
            sourceCredentials: credsU7New,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: rotatedSameUser)
        #expect(env.directionCoordinator.isLocalOnly(rotatedSameUser) == true)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(88)), source: rotatedSameUser).override == .ltr)

        // 2. Different user replaces API key on an unsupported server -> previous user's local choice is dropped.
        let diffUserSource = try await env.saveSource(
            kind: .taiyaku,
            name: "OldDiffUser",
            baseURL: server.baseURL,
            sourceCredentials: credsU7Old,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: diffUserSource)
        #expect(env.directionCoordinator.isLocalOnly(diffUserSource) == true)
        try env.directionCoordinator.set(.ltr, for: .series(89), source: diffUserSource)

        let switchedDiffUser = try await env.saveSource(
            existingID: diffUserSource.id,
            kind: .taiyaku,
            name: "OldDiffUser",
            baseURL: server.baseURL,
            sourceCredentials: credsU8,
            replaceCredentials: true
        )
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(89)), source: switchedDiffUser).override == nil)
        await env.directionCoordinator.sync(source: switchedDiffUser)
        #expect(env.directionCoordinator.isLocalOnly(switchedDiffUser) == true)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(89)), source: switchedDiffUser).override == nil)

        // 3. Server upgrades: same user's choice seeds, different user never receives user 7's dropped choice.
        server.setSupportsReadingDirection(true)
        await env.directionCoordinator.sync(source: rotatedSameUser)
        await env.directionCoordinator.sync(source: switchedDiffUser)
        #expect(server.serverSnapshot(userID: 7)[.series(88)] == .ltr)
        #expect(server.serverSnapshot(userID: 8)[.series(89)] == nil)
    }

    @Test @MainActor func directionNoAuthTaiyakuSourceRenamePreservesLocalAndPreSyncChoices() async throws {
        let unsupportedServer = MockDirectionServer(
            noAuthUserID: 1,
            supportsReadingDirection: false
        )
        let supportedServer = MockDirectionServer(
            noAuthUserID: 1,
            supportsReadingDirection: true
        )
        defer {
            unsupportedServer.unregister()
            supportedServer.unregister()
        }

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoordinatorMockURLProtocol.self]
        let sharedSession = URLSession(configuration: config)

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: sharedSession
        )
        env.directionCoordinator.autoSyncOnEdit = false

        // 1. Unsupported no-auth Taiyaku source: renaming preserves isLocalOnly and unsupportedLocalChoices.
        let localOnlySource = try await env.saveTaiyakuSourceWithAutoMint(
            name: "storage server",
            baseURL: unsupportedServer.baseURL,
            authMode: .none
        )
        await env.directionCoordinator.sync(source: localOnlySource)
        #expect(env.directionCoordinator.isLocalOnly(localOnlySource) == true)
        try env.directionCoordinator.set(.ltr, for: .series(21), source: localOnlySource)

        let renamedLocalOnly = try await env.saveTaiyakuSourceWithAutoMint(
            existingID: localOnlySource.id,
            name: "storage server Renamed",
            baseURL: unsupportedServer.baseURL,
            authMode: .none
        )
        #expect(env.directionCoordinator.isLocalOnly(renamedLocalOnly) == true)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(21)), source: renamedLocalOnly).override == .ltr)

        // 2. Unsynced no-auth Taiyaku source: renaming preserves preDetectionEdits and uploads them on sync.
        supportedServer.setForcedError(.notConnectedToInternet)
        let preSyncSource = try await env.saveTaiyakuSourceWithAutoMint(
            name: "Home",
            baseURL: supportedServer.baseURL,
            authMode: .none
        )
        try env.directionCoordinator.set(.ltr, for: .series(22), source: preSyncSource)

        let renamedPreSync = try await env.saveTaiyakuSourceWithAutoMint(
            existingID: preSyncSource.id,
            name: "Home Renamed",
            baseURL: supportedServer.baseURL,
            authMode: .none
        )
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(22)), source: renamedPreSync).override == .ltr)

        supportedServer.setForcedError(nil)
        await env.directionCoordinator.sync(source: renamedPreSync)
        #expect(supportedServer.serverSnapshot(userID: 1)[.series(22)] == .ltr)
    }

    @Test @MainActor func directionPreMeUnsupportedServerDropsLocalChoicesOnAccountReplacement() async throws {
        let userABasicOld = SourceCredentials.basic(username: "reader", password: "old")
        let userABasicNew = SourceCredentials.basic(username: "reader", password: "new")
        let userBKey = SourceCredentials.apiKey("tyk_user_b")

        let server = MockDirectionServer(
            tokenToUserID: [
                userABasicOld.authorizationHeaderValue: 7,
                userABasicNew.authorizationHeaderValue: 7,
                userBKey.authorizationHeaderValue: 8,
            ],
            supportsReadingDirection: false,
            supportsMeEndpoint: false
        )
        defer { server.unregister() }

        let db = try DatabaseManager.inMemory()
        let (defaults, cleanup) = makeEphemeralDefaults()
        defer { cleanup() }

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults,
            urlSession: server.makeSession()
        )
        env.directionCoordinator.autoSyncOnEdit = false

        let sourceA = try await env.saveSource(
            kind: .taiyaku,
            name: "PreMe",
            baseURL: server.baseURL,
            sourceCredentials: userABasicOld,
            replaceCredentials: true
        )
        await env.directionCoordinator.sync(source: sourceA)
        #expect(env.directionCoordinator.isLocalOnly(sourceA) == true)
        try env.directionCoordinator.set(.ltr, for: .series(91), source: sourceA)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(91)), source: sourceA).override == .ltr)

        // Same-username basic-auth password update keeps unbound local-only choices.
        let updatedSameUser = try await env.saveSource(
            existingID: sourceA.id,
            kind: .taiyaku,
            name: "PreMe",
            baseURL: server.baseURL,
            sourceCredentials: userABasicNew,
            replaceCredentials: true
        )
        #expect(env.directionCoordinator.isLocalOnly(updatedSameUser) == true)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(91)), source: updatedSameUser).override == .ltr)

        // Switching to another account on a pre-/api/me server must drop unbound local choices so User B never inherits them.
        let switchedToUserB = try await env.saveSource(
            existingID: sourceA.id,
            kind: .taiyaku,
            name: "PreMe",
            baseURL: server.baseURL,
            sourceCredentials: userBKey,
            replaceCredentials: true
        )
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(91)), source: switchedToUserB).override == nil)

        await env.directionCoordinator.sync(source: switchedToUserB)
        #expect(env.directionCoordinator.isLocalOnly(switchedToUserB) == true)
        #expect(env.directionCoordinator.choice(for: DirectionContext(target: .series(91)), source: switchedToUserB).override == nil)
    }
}
