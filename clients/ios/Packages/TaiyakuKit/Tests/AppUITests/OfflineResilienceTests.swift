import Darwin
import Foundation
import os
import Testing
import TestSupport
@testable import AppUI
@testable import CoreModels
@testable import DownloadEngine
@testable import Storage
@testable import TaiyakuAPI

/// Loopback TCP server that accepts connections and never sends any bytes.
private final class LocalBlackholeServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let state = OSAllocatedUnfairLock<(stopped: Bool, acceptedCount: Int, clientFDs: [Int32])>(
        initialState: (false, 0, [])
    )

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    var acceptedConnectionCount: Int {
        state.withLock(\.acceptedCount)
    }

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE)
        }
        guard Darwin.listen(fd, 32) == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard gotName == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop()
        }
    }

    private func acceptLoop() {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if state.withLock(\.stopped) { return }
                continue
            }
            let keepOpen = state.withLock { box -> Bool in
                if box.stopped { return false }
                box.acceptedCount += 1
                box.clientFDs.append(clientFD)
                return true
            }
            if !keepOpen {
                Darwin.close(clientFD)
                return
            }
        }
    }

    func stop() {
        let fdsToClose = state.withLock { box -> [Int32] in
            guard !box.stopped else { return [] }
            box.stopped = true
            let fds = box.clientFDs
            box.clientFDs.removeAll()
            return fds
        }
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        for fd in fdsToClose {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    deinit {
        stop()
    }
}

private final class OfflineStubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let handlers = OSAllocatedUnfairLock<[String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)]>(
        initialState: [:]
    )

    static func register(
        host: String,
        handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)
    ) {
        handlers.withLock { $0[host] = handler }
    }

    static func unregister(host: String) {
        _ = handlers.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let req = request
        guard let host = req.url?.host,
              let handler = Self.handlers.withLock({ $0[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let (response, data) = try handler(req)
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}

@Suite("Offline resilience and unreachable servers", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct OfflineResilienceTests {
    private static func makeEnvironment(session: URLSession) throws -> (env: AppEnvironment, defaults: EphemeralUserDefaults) {
        let db = try DatabaseManager.inMemory()
        let defaults = EphemeralUserDefaults(prefix: "taiyaku.offline")
        let env = AppEnvironment(
            database: db,
            userDefaults: defaults.defaults,
            urlSession: session
        )
        return (env, defaults)
    }

    private static func seedPendingVolumes(
        count: Int,
        in env: AppEnvironment,
        source: Source,
        slugPrefix: String = "vol"
    ) throws -> [Volume] {
        try env.catalogStore.upsertSources([source])
        let seriesID = "\(source.id):series:1"
        let series = Series(id: seriesID, sourceID: source.id, title: "Series \(source.name)", volumeCount: count)
        var volumes: [Volume] = []
        var editions: [Edition] = []
        for i in 1...count {
            let slug = "\(slugPrefix)-\(i)"
            let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: slug)
            let ed = Edition(
                id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: "jp"),
                key: "jp",
                label: "JP",
                pageCount: 20,
                isDefault: true,
                mediaKind: .comic,
                downloadState: .remote,
                volumeID: volID
            )
            let vol = Volume(
                id: volID,
                sourceID: source.id,
                seriesID: seriesID,
                title: "Vol \(i)",
                volumeNumber: Double(i),
                mediaKind: .comic,
                editions: [ed]
            )
            volumes.append(vol)
            editions.append(ed)
        }
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: volumes,
            editions: editions,
            pruneMissing: false
        )
        for (idx, vol) in volumes.enumerated() {
            try env.progressStore.saveProgress(
                ReadingProgress(
                    volumeID: vol.id,
                    editionKey: "jp",
                    pageIndex: 3 + idx,
                    totalPages: 20,
                    isCompleted: false,
                    updatedAt: Date()
                ),
                needsSync: true
            )
        }
        env.reloadFromStore()
        return volumes
    }

    private nonisolated static func sidecarJSON(slug: String, pages: Int = 20) -> Data {
        Data("""
        {
          "taiyaku": 1,
          "work": { "title": "\(slug)", "reading": "rtl" },
          "hub": "jp",
          "editions": {
            "jp": {
              "label": "JP",
              "members": [{ "path": "jp.cbz", "sha256": "aaa", "pages": \(pages) }],
              "spreads": []
            }
          }
        }
        """.utf8)
    }

    @Test("Pending sync stops at first connection failure against a hanging TCP server and keeps all rows pending", .needsLoopback)
    func pendingSyncStopsOnFirstBlackholeTimeout() async throws {
        let server = try LocalBlackholeServer()
        defer { server.stop() }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.35
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (env, defaults) = try Self.makeEnvironment(session: session)
        defer { defaults.cleanup() }
        let deadSource = Source(
            id: "dead-blackhole",
            kind: .taiyaku,
            name: "Dead Home Server",
            baseURL: server.baseURL
        )
        let volumes = try Self.seedPendingVolumes(count: 5, in: env, source: deadSource)

        await env.syncPendingProgress(for: deadSource.id)

        let unsynced = try env.progressStore.fetchUnsyncedProgress()
        #expect(unsynced.count == volumes.count)
        #expect(
            server.acceptedConnectionCount == 1,
            "Expected pending sync to stop after first connection failure (1 connection), got \(server.acceptedConnectionCount)"
        )
    }

    @Test("HTTP 404 and 409 refusals for individual volumes do not stop syncing remaining pending rows")
    func perVolumeRefusalsDoNotStopRemainingRows() async throws {
        let host = "refusal-\(UUID().uuidString.lowercased()).example"
        let requestedPaths = OSAllocatedUnfairLock<[String]>(initialState: [])

        OfflineStubURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let method = request.httpMethod ?? "GET"
            requestedPaths.withLock { $0.append("\(method) \(url.path)") }
            switch (method, url.path) {
            case ("GET", "/api/works/vol-1"):
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            case ("GET", "/api/works/vol-2"):
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Self.sidecarJSON(slug: "vol-2"))
            case ("GET", "/api/works/vol-2/progress"):
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            case ("PUT", "/api/works/vol-2/progress"):
                return (HTTPURLResponse(url: url, statusCode: 409, httpVersion: nil, headerFields: nil)!, Data())
            case ("GET", let path) where path.hasPrefix("/api/works/vol-") && !path.hasSuffix("/progress"):
                let slug = String(path.dropFirst("/api/works/".count))
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Self.sidecarJSON(slug: slug))
            case ("GET", let path) where path.hasSuffix("/progress"):
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            case ("PUT", let path) where path.hasSuffix("/progress"):
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        defer { OfflineStubURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (env, defaults) = try Self.makeEnvironment(session: session)
        defer { defaults.cleanup() }
        let source = Source(id: "refusal-src", kind: .taiyaku, name: "Refusal Server", baseURL: URL(string: "https://\(host)")!)
        let volumes = try Self.seedPendingVolumes(count: 5, in: env, source: source)

        await env.syncPendingProgress(for: source.id)

        // Permanent 404 on vol-1 clears needsSync while preserving local progress; malformed 409 on vol-2 stays queued;
        // vol-3..vol-5 still sync cleanly.
        let unsyncedIDs = Set(try env.progressStore.fetchUnsyncedProgress().map(\.volumeID))
        #expect(unsyncedIDs == Set([volumes[1].id]))
        #expect(try env.progressStore.fetchProgress(volumeID: volumes[0].id, editionKey: "jp") != nil)
        let paths = requestedPaths.withLock { $0 }
        #expect(paths.contains("PUT /api/works/vol-5/progress"))
    }

    @Test("One source's pending sync never delays another source's refresh")
    func deadSourcePendingSyncDoesNotDelayHealthySourceRefresh() async throws {
        let deadHost = "dead-iso-\(UUID().uuidString.lowercased()).example"
        let healthyHost = "healthy-iso-\(UUID().uuidString.lowercased()).example"

        let (deadStartedStream, deadStartedCont) = AsyncStream<Void>.makeStream()
        let allowDeadFinish = DispatchSemaphore(value: 0)
        let deadStillBlocked = OSAllocatedUnfairLock<Bool>(initialState: true)

        OfflineStubURLProtocol.register(host: deadHost) { _ in
            deadStartedCont.yield()
            _ = allowDeadFinish.wait(timeout: .now() + 5)
            deadStillBlocked.withLock { $0 = false }
            throw URLError(.timedOut)
        }
        OfflineStubURLProtocol.register(host: healthyHost) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"libraries":[],"restricted":false}"#.utf8))
            }
            if url.path == "/api/library/series" {
                let grid = Data(#"{"series":[{"id":1,"title":"Healthy Series","works":1,"editions":1,"aligned":0,"added":1,"unread":1}],"unfiled":[]}"#.utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, grid)
            }
            if url.path == "/api/me" {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer {
            allowDeadFinish.signal()
            OfflineStubURLProtocol.unregister(host: deadHost)
            OfflineStubURLProtocol.unregister(host: healthyHost)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (env, defaults) = try Self.makeEnvironment(session: session)
        defer { defaults.cleanup() }
        let deadSource = Source(id: "src-dead", kind: .taiyaku, name: "Dead", baseURL: URL(string: "https://\(deadHost)")!)
        let healthySource = Source(id: "src-healthy", kind: .taiyaku, name: "Healthy", baseURL: URL(string: "https://\(healthyHost)")!)
        _ = try Self.seedPendingVolumes(count: 3, in: env, source: deadSource)
        try env.catalogStore.upsertSources([healthySource])
        env.reloadFromStore()

        let deadSyncTask = Task { @MainActor in
            await env.syncPendingProgress(for: deadSource.id)
        }
        var iterator = deadStartedStream.makeAsyncIterator()
        _ = await iterator.next()

        // Refreshing the healthy source while deadSource's pending sync is blocked must complete before deadSource unblocks.
        let healthyRefreshTask = Task<Bool, Error> { @MainActor in
            try await env.refreshSource(healthySource)
            return deadStillBlocked.withLock { $0 }
        }

        let finishedWhileDeadBlocked: Bool = await withTaskGroup(of: Bool?.self) { group in
            group.addTask {
                switch await healthyRefreshTask.result {
                case .success(let value):
                    return value
                case .failure:
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? false
        }

        allowDeadFinish.signal()
        await deadSyncTask.value
        _ = await healthyRefreshTask.result

        #expect(
            finishedWhileDeadBlocked,
            "Healthy source refresh was blocked behind dead source's pending sync"
        )
    }

    @Test("Repeated concurrent syncPendingProgress calls coalesce instead of queueing repeated passes")
    func repeatedForegroundPendingSyncCallsCoalesce() async throws {
        let host = "coalesce-\(UUID().uuidString.lowercased()).example"
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let allowFinish = DispatchSemaphore(value: 0)
        let requestCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        OfflineStubURLProtocol.register(host: host) { _ in
            let n = requestCount.withLock { box -> Int in
                box += 1
                return box
            }
            if n == 1 {
                startedCont.yield()
                _ = allowFinish.wait(timeout: .now() + 5)
            }
            throw URLError(.timedOut)
        }
        defer {
            allowFinish.signal()
            OfflineStubURLProtocol.unregister(host: host)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (env, defaults) = try Self.makeEnvironment(session: session)
        defer { defaults.cleanup() }
        let deadSource = Source(id: "src-coalesce", kind: .taiyaku, name: "Coalesce Dead", baseURL: URL(string: "https://\(host)")!)
        _ = try Self.seedPendingVolumes(count: 3, in: env, source: deadSource)

        let first = Task { @MainActor in await env.syncPendingProgress() }
        var iterator = startedStream.makeAsyncIterator()
        _ = await iterator.next()

        // Four additional foreground activations while the first pass is still in flight.
        let waiters = (0..<4).map { _ in
            Task { @MainActor in await env.syncPendingProgress() }
        }
        try await Task.sleep(for: .milliseconds(30))

        allowFinish.signal()
        await first.value
        for waiter in waiters {
            await waiter.value
        }

        let totalRequests = requestCount.withLock { $0 }
        #expect(
            totalRequests == 1,
            "Expected 1 coalesced pass (1 request), got \(totalRequests) requests"
        )
    }

    @Test("Foreground activation refreshes healthy Taiyaku and OPDS sources while a dead source's pending sync hangs, and coalesces repeated returns")
    func foregroundActivationIsolatesDeadSourceAndCoalescesRepeatedReturns() async throws {
        let deadHost = "fg-dead-\(UUID().uuidString.lowercased()).example"
        let healthyTaiyakuHost = "fg-healthy-\(UUID().uuidString.lowercased()).example"
        let healthyOPDSHost = "fg-opds-\(UUID().uuidString.lowercased()).example"

        let (deadStartedStream, deadStartedCont) = AsyncStream<Void>.makeStream()
        let allowDeadFinish = DispatchSemaphore(value: 0)
        let deadBlocked = OSAllocatedUnfairLock<Bool>(initialState: true)
        let deadPendingRequests = OSAllocatedUnfairLock<Int>(initialState: 0)
        let opdsFeedRefreshedWhileDeadBlocked = OSAllocatedUnfairLock<Bool>(initialState: false)
        let taiyakuRefreshedWhileDeadBlocked = OSAllocatedUnfairLock<Bool>(initialState: false)

        OfflineStubURLProtocol.register(host: deadHost) { request in
            let path = request.url?.path ?? ""
            if path.hasPrefix("/api/works/") {
                let n = deadPendingRequests.withLock { box -> Int in
                    box += 1
                    return box
                }
                if n == 1 {
                    deadStartedCont.yield()
                    _ = allowDeadFinish.wait(timeout: .now() + 5)
                    deadBlocked.withLock { $0 = false }
                }
            }
            throw URLError(.timedOut)
        }
        OfflineStubURLProtocol.register(host: healthyTaiyakuHost) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"libraries":[],"restricted":false}"#.utf8))
            }
            if url.path == "/api/library/series" {
                if deadBlocked.withLock({ $0 }) {
                    taiyakuRefreshedWhileDeadBlocked.withLock { $0 = true }
                }
                let grid = Data(#"{"series":[{"id":1,"title":"Fresh Taiyaku","works":1,"editions":1,"aligned":0,"added":1,"unread":1}],"unfiled":[]}"#.utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, grid)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        OfflineStubURLProtocol.register(host: healthyOPDSHost) { request in
            let url = try #require(request.url)
            if deadBlocked.withLock({ $0 }) {
                opdsFeedRefreshedWhileDeadBlocked.withLock { $0 = true }
            }
            let feed = Data(#"{"metadata":{"title":"Healthy OPDS"},"links":[],"publications":[{"metadata":{"title":"OPDS Book","identifier":"opds-1"},"links":[{"rel":"http://opds-spec.org/acquisition","href":"/book.cbz","type":"application/vnd.comicbook+zip"}]}]}"#.utf8)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!, feed)
        }
        defer {
            allowDeadFinish.signal()
            OfflineStubURLProtocol.unregister(host: deadHost)
            OfflineStubURLProtocol.unregister(host: healthyTaiyakuHost)
            OfflineStubURLProtocol.unregister(host: healthyOPDSHost)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (env, defaults) = try Self.makeEnvironment(session: session)
        defer { defaults.cleanup() }
        let deadSource = Source(id: "fg-dead", kind: .taiyaku, name: "Dead", baseURL: URL(string: "https://\(deadHost)")!)
        let healthyTaiyaku = Source(id: "fg-healthy", kind: .taiyaku, name: "Healthy", baseURL: URL(string: "https://\(healthyTaiyakuHost)")!)
        let healthyOPDS = Source(id: "fg-opds", kind: .opds, name: "Healthy OPDS", baseURL: URL(string: "https://\(healthyOPDSHost)/opds")!)
        _ = try Self.seedPendingVolumes(count: 4, in: env, source: deadSource)
        try env.catalogStore.upsertSources([healthyTaiyaku, healthyOPDS])
        env.reloadFromStore()

        let now = Date()
        let firstActivation = Task { @MainActor in
            await env.handleForegroundActivation(now: now)
        }
        var iterator = deadStartedStream.makeAsyncIterator()
        _ = await iterator.next()

        // Repeated foreground returns while deadSource is still hanging must coalesce.
        let extraActivations = (0..<4).map { i in
            Task { @MainActor in
                await env.handleForegroundActivation(now: now.addingTimeInterval(Double(i + 1)))
            }
        }

        // Wait until both healthy sources have refreshed while deadSource is still blocked.
        for _ in 0..<150 {
            if taiyakuRefreshedWhileDeadBlocked.withLock({ $0 })
                && opdsFeedRefreshedWhileDeadBlocked.withLock({ $0 })
            {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        // Let the coalesced extra activations attach to the active foreground task before unblocking.
        for _ in 0..<10 {
            await Task.yield()
        }

        let taiyakuDoneEarly = taiyakuRefreshedWhileDeadBlocked.withLock { $0 }
        let opdsDoneEarly = opdsFeedRefreshedWhileDeadBlocked.withLock { $0 }
        allowDeadFinish.signal()
        await firstActivation.value
        for extra in extraActivations {
            await extra.value
        }

        #expect(taiyakuDoneEarly, "Healthy Taiyaku source should refresh without waiting for dead source's pending sync")
        #expect(opdsDoneEarly, "Healthy OPDS source should refresh without waiting for dead source's pending sync")
        #expect(deadPendingRequests.withLock { $0 } == 1, "Repeated foreground activations must coalesce dead source pending sync to 1 pass")
    }

    @Test("Newer page turn is never overtaken by an older pending row resend")
    func newerPageNeverOvertakenByOlderResend() async throws {
        let host = "order-\(UUID().uuidString.lowercased()).example"
        let (putStartedStream, putStartedCont) = AsyncStream<Void>.makeStream()
        let allowFirstPutFinish = DispatchSemaphore(value: 0)
        let putSlots = OSAllocatedUnfairLock<[Int]>(initialState: [])

        OfflineStubURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let method = request.httpMethod ?? "GET"
            switch (method, url.path) {
            case ("GET", "/api/works/vol-1"):
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Self.sidecarJSON(slug: "vol-1"))
            case ("GET", "/api/works/vol-1/progress"):
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            case ("PUT", "/api/works/vol-1/progress"):
                let bodyData: Data
                if let direct = request.httpBody {
                    bodyData = direct
                } else if let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var collected = Data()
                    var buffer = [UInt8](repeating: 0, count: 1024)
                    while stream.hasBytesAvailable {
                        let read = stream.read(&buffer, maxLength: buffer.count)
                        if read > 0 { collected.append(buffer, count: read) } else { break }
                    }
                    bodyData = collected
                } else {
                    bodyData = Data()
                }
                let decoded = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: bodyData)
                let isFirst = putSlots.withLock { $0.isEmpty }
                if isFirst {
                    putStartedCont.yield()
                    _ = allowFirstPutFinish.wait(timeout: .now() + 5)
                }
                putSlots.withLock { $0.append(decoded.slot) }
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        defer {
            allowFirstPutFinish.signal()
            OfflineStubURLProtocol.unregister(host: host)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (env, defaults) = try Self.makeEnvironment(session: session)
        defer { defaults.cleanup() }
        let source = Source(id: "order-src", kind: .taiyaku, name: "Order", baseURL: URL(string: "https://\(host)")!)
        let volumes = try Self.seedPendingVolumes(count: 1, in: env, source: source)
        let vol = volumes[0]

        // Start pending resend of older page (page 3).
        let resendTask = Task { @MainActor in
            await env.syncPendingProgress(for: source.id)
        }
        var iterator = putStartedStream.makeAsyncIterator()
        _ = await iterator.next()

        // While older page 3's PUT is in flight, save a newer page turn (page 12).
        env.saveProgress(
            ReadingProgress(
                volumeID: vol.id,
                editionKey: "jp",
                pageIndex: 12,
                totalPages: 20,
                isCompleted: false,
                updatedAt: Date().addingTimeInterval(1)
            ),
            sourceID: source.id,
            seriesID: vol.seriesID,
            refreshUI: false,
            debounceSync: false
        )
        try await Task.sleep(for: .milliseconds(30))

        // Newer page 12 must wait for the in-flight resend of page 3 to finish first.
        #expect(putSlots.withLock { $0 }.isEmpty)

        allowFirstPutFinish.signal()
        await resendTask.value
        await env.waitForPendingProgressSyncs()

        let recorded = putSlots.withLock { $0 }
        #expect(recorded == [3, 12], "Expected older resend (3) to land before newer turn (12), got \(recorded)")
    }

    @Test("Downloaded and cached Taiyaku books open via LocalBookOpeningRace while server hangs, hold turns, and bring offer on late answer")
    func localBookOpensPromptlyHoldsTurnsAndReceivesLateOffer() async throws {
        let host = "book-late-\(UUID().uuidString.lowercased()).example"
        let (prepStartedStream, prepStartedCont) = AsyncStream<Void>.makeStream()
        let allowServerAnswer = DispatchSemaphore(value: 0)
        let serverAnswered = OSAllocatedUnfairLock<Bool>(initialState: false)
        let putSlots = OSAllocatedUnfairLock<[Int]>(initialState: [])

        let bookSidecar = Data("""
        {
          "taiyaku": 1,
          "work": { "title": "Novel 1", "reading": "ltr", "book": true },
          "hub": "epub",
          "editions": {
            "epub": {
              "label": "EPUB",
              "book": true,
              "members": [{ "path": "novel.epub", "sha256": "bbb", "pages": 200 }],
              "spreads": []
            }
          }
        }
        """.utf8)
        let remoteLater = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let remoteProgressJSON = Data("""
        {"positions":[{"edition":"epub","slot":150,"updated":"\(remoteLater)"}]}
        """.utf8)

        OfflineStubURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let method = request.httpMethod ?? "GET"
            if method == "PUT" {
                putSlots.withLock { $0.append(1) }
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path == "/api/works/novel-1" {
                prepStartedCont.yield()
                _ = allowServerAnswer.wait(timeout: .now() + 5)
                serverAnswered.withLock { $0 = true }
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, bookSidecar)
            }
            if url.path == "/api/works/novel-1/progress" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, remoteProgressJSON)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer {
            allowServerAnswer.signal()
            OfflineStubURLProtocol.unregister(host: host)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (env, defaults) = try Self.makeEnvironment(session: session)
        defer { defaults.cleanup() }
        let source = Source(id: "book-src", kind: .taiyaku, name: "Books", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "novel-1")
        let seriesID = "\(source.id):series:1"
        let epubEdition = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: "novel-1", key: "epub"),
            key: "epub",
            label: "EPUB",
            pageCount: 200,
            isDefault: true,
            mediaKind: .epub,
            downloadState: .remote,
            volumeID: volID
        )
        let volume = Volume(
            id: volID,
            sourceID: source.id,
            seriesID: seriesID,
            title: "Novel 1",
            mediaKind: .epub,
            editions: [epubEdition]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: seriesID, sourceID: source.id, title: "Novel 1", volumeCount: 1, itemKind: .book, standaloneVolumeID: volID)],
            volumes: [volume],
            editions: [epubEdition],
            pruneMissing: false
        )
        let storedLocator = BookLocator(chapterIndex: 1, chapterProgress: 0.25, bookProgress: 0.20)
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: volID,
                editionKey: "epub",
                pageIndex: 40,
                totalPages: 200,
                isCompleted: false,
                updatedAt: Date(),
                bookLocator: storedLocator
            ),
            needsSync: false
        )
        env.reloadFromStore()

        // 1. Grace window expires before slow server answers: book opens at stored place while prep keeps running.
        let readerSession = env.makeReaderSession(volume: volume)
        #expect(readerSession.initialBookLocator == storedLocator)
        let progressSession = ReaderProgressSession(environment: env, session: readerSession)
        progressSession.open()

        let outcome = await LocalBookOpeningRace.awaitInitialOutcome(gracePeriod: .milliseconds(80)) {
            try await env.prepareTaiyakuReader(
                for: volume,
                currentEditions: readerSession.editions,
                preferredMediaKind: .epub
            )
        }
        var iterator = prepStartedStream.makeAsyncIterator()
        _ = await iterator.next()

        guard case .timedOut(let pending) = outcome else {
            Issue.record("Expected local book opening grace period to expire before hanging server answered")
            return
        }
        #expect(
            !serverAnswered.withLock { $0 },
            "Local book must open before the hanging server responds"
        )
        // Book opens locally at stored place; showOpeningPlace records it without releasing the hold.
        progressSession.show(
            ReadingProgress(
                volumeID: volID,
                editionKey: "epub",
                pageIndex: 40,
                totalPages: 200,
                bookLocator: storedLocator
            )
        )

        // Turning a page while the server has not answered must stay unsent (held).
        let turnedLocator = BookLocator(chapterIndex: 1, chapterProgress: 0.50, bookProgress: 0.25)
        progressSession.readerMoved(
            to: ReadingProgress(
                volumeID: volID,
                editionKey: "epub",
                pageIndex: 50,
                totalPages: 200,
                bookLocator: turnedLocator
            ),
            began: ProcessInfo.processInfo.systemUptime
        )
        await env.waitForPendingProgressSyncs()
        #expect(putSlots.withLock { $0 }.isEmpty, "Turns must wait until the server's position is known")

        // Late answer arrives from pending task and brings the offer instead of overwriting or jumping.
        allowServerAnswer.signal()
        let latePrep = try await pending.value
        progressSession.opened(with: latePrep, followsServer: false)

        #expect(progressSession.offer?.pageIndex == 150)
        #expect(putSlots.withLock { $0 }.isEmpty, "Late conflicting answer must keep turns held until user decides")

        // Accepting the offer settles without sending the local turn over the server's newer place.
        let accepted = progressSession.acceptOffer()
        #expect(accepted?.pageIndex == 150)
        await env.waitForPendingProgressSyncs()
        #expect(putSlots.withLock { $0 }.isEmpty)
    }

    @Test("Unmoved local book opened past grace still receives an offer when a late server answer is newer")
    func unmovedLocalBookReceivesOfferOnLateAnswer() async throws {
        let host = "book-unmoved-late-\(UUID().uuidString.lowercased()).example"
        let bookSidecar = Data("""
        {
          "taiyaku": 1,
          "work": { "title": "Novel 2", "reading": "ltr", "book": true },
          "hub": "epub",
          "editions": {
            "epub": {
              "label": "EPUB",
              "book": true,
              "members": [{ "path": "novel2.epub", "sha256": "ccc", "pages": 200 }],
              "spreads": []
            }
          }
        }
        """.utf8)
        let remoteLater = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        let remoteProgressJSON = Data("""
        {"positions":[{"edition":"epub","slot":160,"updated":"\(remoteLater)"}]}
        """.utf8)

        OfflineStubURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/works/novel-2" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, bookSidecar)
            }
            if url.path == "/api/works/novel-2/progress" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, remoteProgressJSON)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { OfflineStubURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (env, defaults) = try Self.makeEnvironment(session: session)
        defer { defaults.cleanup() }
        let source = Source(id: "book-src-2", kind: .taiyaku, name: "Books 2", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "novel-2")
        let seriesID = "\(source.id):series:1"
        let epubEdition = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: "novel-2", key: "epub"),
            key: "epub",
            label: "EPUB",
            pageCount: 200,
            isDefault: true,
            mediaKind: .epub,
            downloadState: .remote,
            volumeID: volID
        )
        let volume = Volume(
            id: volID,
            sourceID: source.id,
            seriesID: seriesID,
            title: "Novel 2",
            mediaKind: .epub,
            editions: [epubEdition]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: seriesID, sourceID: source.id, title: "Novel 2", volumeCount: 1, itemKind: .book, standaloneVolumeID: volID)],
            volumes: [volume],
            editions: [epubEdition],
            pruneMissing: false
        )
        let storedLocator = BookLocator(chapterIndex: 1, chapterProgress: 0.1, bookProgress: 0.10)
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: volID,
                editionKey: "epub",
                pageIndex: 20,
                totalPages: 200,
                isCompleted: false,
                updatedAt: Date(),
                bookLocator: storedLocator
            ),
            needsSync: false
        )
        env.reloadFromStore()

        let readerSession = env.makeReaderSession(volume: volume)
        let progressSession = ReaderProgressSession(environment: env, session: readerSession)
        progressSession.open()
        progressSession.show(
            ReadingProgress(
                volumeID: volID,
                editionKey: "epub",
                pageIndex: 20,
                totalPages: 200,
                bookLocator: storedLocator
            )
        )

        let prep = try await env.prepareTaiyakuReader(for: volume, currentEditions: readerSession.editions, preferredMediaKind: .epub)
        progressSession.opened(with: prep, followsServer: false)

        #expect(progressSession.offer?.pageIndex == 160, "Late answer on an already-open local book must bring the offer")
    }

    @Test("LocalBookOpeningRace times out cleanly against a real hanging TCP server while BackgroundURLSessionTransport keeps 60s request timeout", .needsLoopback)
    func localBookRaceAgainstBlackholeAndDownloadTimeout() async throws {
        let server = try LocalBlackholeServer()
        defer { server.stop() }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.0
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (env, defaults) = try Self.makeEnvironment(session: session)
        defer { defaults.cleanup() }
        let source = Source(id: "bh-book", kind: .taiyaku, name: "Hanging Book Server", baseURL: server.baseURL)
        try env.catalogStore.upsertSources([source])
        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "novel-bh")
        let epubEdition = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: "novel-bh", key: "epub"),
            key: "epub",
            label: "EPUB",
            pageCount: 100,
            isDefault: true,
            mediaKind: .epub,
            downloadState: .remote,
            volumeID: volID
        )
        let volume = Volume(id: volID, sourceID: source.id, seriesID: "\(source.id):series:1", title: "Novel BH", mediaKind: .epub, editions: [epubEdition])
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: volume.seriesID, sourceID: source.id, title: "Novel BH", volumeCount: 1, itemKind: .book, standaloneVolumeID: volID)],
            volumes: [volume],
            editions: [epubEdition],
            pruneMissing: false
        )
        env.reloadFromStore()

        let outcome = await LocalBookOpeningRace.awaitInitialOutcome(gracePeriod: .milliseconds(80)) {
            try await env.prepareTaiyakuReader(for: volume, currentEditions: [epubEdition], preferredMediaKind: .epub)
        }
        guard case .timedOut(let pending) = outcome else {
            Issue.record("Expected LocalBookOpeningRace to return .timedOut before blackhole server timed out")
            return
        }
        pending.cancel()

        let dlReq = BackgroundURLSessionTransport.makeURLRequest(
            for: DownloadRequest(
                id: "dl-1",
                remoteURL: server.baseURL.appendingPathComponent("/api/works/novel-bh/epub/download"),
                authHeader: nil,
                resumeData: nil
            )
        )
        #expect(dlReq.timeoutInterval == 60)
    }

    @Test("Cancelling LocalBookOpeningRace.run after grace timeout cancels pending preparation immediately")
    func cancellingLocalBookRaceCancelsPendingPreparation() async throws {
        let state = OSAllocatedUnfairLock(initialState: (
            localOpened: false,
            prepareCancelled: false,
            lateCallbackRan: false
        ))

        let raceTask = Task { @MainActor in
            await LocalBookOpeningRace.run(
                gracePeriod: .milliseconds(30),
                prepare: {
                    do {
                        try await Task.sleep(for: .seconds(5))
                    } catch is CancellationError {
                        state.withLock { $0.prepareCancelled = true }
                        throw CancellationError()
                    }
                    return TaiyakuReaderPreparation(
                        detail: nil,
                        comicEditions: [],
                        bookEditions: [],
                        resolvedEditionKey: nil,
                        resolvedPageIndex: 0,
                        adoptedProgress: [:],
                        conflictingProgress: [:],
                        didReadServerPositions: false,
                        unmappedEditionKeys: []
                    )
                },
                onPrepared: { _ in },
                openLocal: {
                    state.withLock { $0.localOpened = true }
                    return true
                },
                onLatePrepared: { _ in
                    state.withLock { $0.lateCallbackRan = true }
                },
                onOpenedWithoutAnswer: {
                    state.withLock { $0.lateCallbackRan = true }
                }
            )
        }

        let openedDeadline = ContinuousClock.now + .seconds(2)
        while !state.withLock({ $0.localOpened }), ContinuousClock.now < openedDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.withLock { $0.localOpened })

        // Give run() time to suspend on pending.value, then cancel as when the reader closes.
        try await Task.sleep(for: .milliseconds(30))
        raceTask.cancel()

        let cancelDeadline = ContinuousClock.now + .milliseconds(400)
        while !state.withLock({ $0.prepareCancelled }), ContinuousClock.now < cancelDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let snapshot = state.withLock { $0 }
        #expect(snapshot.prepareCancelled, "Pending prepareTaiyakuReader must cancel immediately when reader closes")
        #expect(!snapshot.lateCallbackRan)
    }

    @Test("Non-cooldown foreground activation still syncs Taiyaku pending progress while an interrupted OPDS refresh is done again")
    func nonCooldownForegroundActivationSyncsPendingDuringInterruptedOPDSRefresh() async throws {
        let opdsHost = "opds-int-\(UUID().uuidString.lowercased()).local"
        let tykHost = "tyk-int-\(UUID().uuidString.lowercased()).local"

        let opdsFirstStarted = AsyncStream<Void>.makeStream()
        let opdsReleaseFirstRequest = DispatchSemaphore(value: 0)
        let opdsSecondStarted = AsyncStream<Void>.makeStream()
        let opdsReleaseSecondRequest = DispatchSemaphore(value: 0)
        let opdsState = OSAllocatedUnfairLock(initialState: (
            phase: 1,
            signaledFirst: false,
            signaledSecond: false
        ))
        let tykProgressPutCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let minimalOPDSFeed = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <id>urn:opds-int-test</id>
          <title>OPDS Test</title>
          <updated>2026-01-01T00:00:00Z</updated>
          <entry>
            <title>Book</title>
            <id>urn:opds-int-book</id>
            <link rel="http://opds-spec.org/acquisition" type="application/x-cbz" href="/book.cbz"/>
          </entry>
        </feed>
        """.utf8)

        OfflineStubURLProtocol.register(host: opdsHost) { request in
            let action: Int = opdsState.withLock { box in
                if box.phase == 1, !box.signaledFirst {
                    box.signaledFirst = true
                    return 1
                }
                if box.phase == 2 {
                    if !box.signaledSecond {
                        box.signaledSecond = true
                        return 2
                    }
                }
                return 3
            }
            if action == 1 {
                opdsFirstStarted.continuation.yield()
                opdsFirstStarted.continuation.finish()
                _ = opdsReleaseFirstRequest.wait(timeout: .now() + 5)
            }
            if action == 2 {
                opdsSecondStarted.continuation.yield()
                opdsSecondStarted.continuation.finish()
                _ = opdsReleaseSecondRequest.wait(timeout: .now() + 5)
            }
            return (
                HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/atom+xml"]
                )!,
                minimalOPDSFeed
            )
        }
        defer { OfflineStubURLProtocol.unregister(host: opdsHost) }

        OfflineStubURLProtocol.register(host: tykHost) { request in
            let url = request.url!
            switch (request.httpMethod ?? "GET", url.path) {
            case ("GET", "/api/library/status"):
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"libraries":[],"restricted":false}"#.utf8))
            case ("GET", "/api/library/series"):
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"series":[],"unfiled":[]}"#.utf8))
            case ("GET", let path) where path.hasPrefix("/api/works/") && !path.hasSuffix("/progress"):
                let slug = String(path.dropFirst("/api/works/".count))
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Self.sidecarJSON(slug: slug))
            case ("GET", let path) where path.hasSuffix("/progress"):
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            case ("PUT", let path) where path.hasSuffix("/progress"):
                tykProgressPutCount.withLock { $0 += 1 }
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        defer { OfflineStubURLProtocol.unregister(host: tykHost) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (env, defaults) = try Self.makeEnvironment(session: session)
        defer { defaults.cleanup() }
        env.opdsCrawlPatience = .withoutPauses
        let opdsSource = Source(id: "opds-src", kind: .opds, name: "OPDS", baseURL: URL(string: "https://\(opdsHost)/opds")!)
        let tykSource = Source(id: "tyk-src", kind: .taiyaku, name: "Taiyaku", baseURL: URL(string: "https://\(tykHost)")!)
        try env.catalogStore.upsertSources([opdsSource, tykSource])
        env.reloadFromStore()

        // 1. Trigger a full foreground refresh, background mid-OPDS crawl and let its save fail so opds-src is recorded
        // as interrupted, while tyk-src succeeds and sets lastAutoRefreshDate = t0.
        try await env.database.dbQueue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail BEFORE INSERT ON volumes WHEN NEW.sourceID = 'opds-src'
                BEGIN SELECT RAISE(ABORT, 'no'); END
                """)
        }
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let initialRefresh = RefreshUnderWay { await env.refreshOnForegroundIfNeeded(now: t0) }
        for await _ in opdsFirstStarted.stream { break }
        env.didEnterBackground()
        opdsReleaseFirstRequest.signal()
        try await initialRefresh.end().get()
        try await env.database.dbQueue.write { try $0.execute(sql: "DROP TRIGGER fail") }

        // 2. Return during cooldown: does the interrupted OPDS refresh again, in activeRefreshAll.
        opdsState.withLock { $0.phase = 2 }
        let t1 = t0.addingTimeInterval(10)
        let interruptedRetry = Task { @MainActor in
            await env.refreshOnForegroundIfNeeded(now: t1)
        }
        for await _ in opdsSecondStarted.stream { break }

        // 3. Record unsynced progress on Taiyaku, advance past cooldown, and activate foreground
        // while that OPDS refresh is still occupying activeRefreshAll.
        _ = try Self.seedPendingVolumes(count: 1, in: env, source: tykSource, slugPrefix: "manga")
        let t2 = t0.addingTimeInterval(env.autoRefreshCooldown + 60)
        let activation = Task { @MainActor in
            await env.handleForegroundActivation(now: t2)
        }
        try await Task.sleep(for: .milliseconds(50))
        opdsReleaseSecondRequest.signal()
        await activation.value
        await interruptedRetry.value

        #expect(tykProgressPutCount.withLock { $0 } >= 1, "Taiyaku pending progress must sync even while an interrupted OPDS refresh is done again")
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A return sends pending progress while an OPDS refresh that waited for the app is still under way")
    func returnSyncsPendingDuringAnOPDSRefreshThatWaited() async throws {
        let library = try await OPDSLibrary()
        let env = library.environment
        let (source, taiyaku) = try await library.addTaiyakuSource()
        taiyaku.listTaiyakuSeries("Manga")
        taiyaku["/api/works/vol-1"] = .feed(String(decoding: Self.sidecarJSON(slug: "vol-1"), as: UTF8.self))
        taiyaku["/api/works/vol-1/progress"] = .status(204)
        library.serveSeries(["a"])
        library.server.dropRequests(for: "/series/a", count: 1)
        let gate = library.server.hold("/series/a")
        let start = Date()
        let first = RefreshUnderWay { await env.handleForegroundActivation(now: start) }
        await gate.reached()
        // By then the first activation has looked for progress to send.
        try await eventually("The directions are not synced") { taiyaku.requestCount(for: "/api/me") == 1 }
        env.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()

        _ = try Self.seedPendingVolumes(count: 1, in: env, source: source)
        let secondGate = library.server.hold("/series/a")
        let onReturn = RefreshUnderWay { await env.handleForegroundActivation(now: start.addingTimeInterval(30)) }
        try await eventually("No progress is sent") { taiyaku.requests.contains { $0.httpMethod == "PUT" } }
        #expect(first.result == nil)
        secondGate.open()
        for activation in [first, onReturn] { try await activation.end().get() }
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }
}
