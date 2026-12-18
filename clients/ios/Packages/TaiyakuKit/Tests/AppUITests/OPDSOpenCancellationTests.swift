@testable import AppUI
import CoreModels
import DownloadEngine
import Foundation
import OPDSClient
import os
import Storage
import Testing
import ZIPFoundation

/// URLProtocol that pauses matching requests until the test explicitly releases them, allowing
/// deterministic interleaving of slow OPDS manifest fetches with cancellation and newer opens.
private final class DeferredManifestURLProtocol: URLProtocol, @unchecked Sendable {
    final class PendingRequest: @unchecked Sendable {
        private let state = OSAllocatedUnfairLock<(proto: DeferredManifestURLProtocol?, finished: Bool)>(
            initialState: (nil, false)
        )
        let url: URL

        init(proto: DeferredManifestURLProtocol, url: URL) {
            self.url = url
            state.withLock { $0.proto = proto }
        }

        func deliver(statusCode: Int = 200, headers: [String: String] = ["Content-Type": "application/divina+json"], body: Data) {
            let proto: DeferredManifestURLProtocol? = state.withLock { s in
                guard !s.finished, let p = s.proto else { return nil }
                s.finished = true
                s.proto = nil
                return p
            }
            guard let proto, let client = proto.client else { return }
            let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: nil,
                headerFields: headers
            )!
            client.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocol(proto, didLoad: body)
            client.urlProtocolDidFinishLoading(proto)
        }

        func markStopped() {
            state.withLock { s in
                s.finished = true
                s.proto = nil
            }
        }
    }

    static let handlers = OSAllocatedUnfairLock<[String: @Sendable (PendingRequest) -> Void]>(initialState: [:])
    private var pending: PendingRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        guard let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let req = PendingRequest(proto: self, url: url)
        self.pending = req
        handler(req)
    }

    override func stopLoading() {
        pending?.markStopped()
        pending = nil
    }
}

@Suite("OPDS Open Cancellation and Generation Guard Tests", .serialized)
@MainActor
struct OPDSOpenCancellationTests {
    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DeferredManifestURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeEnvironment(session: URLSession) async throws -> (env: AppEnvironment, cleanup: () -> Void) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opds-open-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let db = try DatabaseManager.inMemory()
        let dlStore = DownloadStore(database: db)
        let dlManager = DownloadManager(
            downloadStore: dlStore,
            downloadsDirectory: tempDir.appendingPathComponent("dl", isDirectory: true)
        )
        let cache = CoverImageCache(diskDirectory: tempDir.appendingPathComponent("covers", isDirectory: true))
        let env = AppEnvironment(
            database: db,
            downloadManager: dlManager,
            coverCache: cache,
            localStorageDirectory: tempDir.appendingPathComponent("local", isDirectory: true),
            epubCacheDirectory: tempDir.appendingPathComponent("epub", isDirectory: true),
            userDefaults: defaults,
            urlSession: session
        )
        await env.storedPathRewrite?.value
        return (env, {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        })
    }

    private func manifestJSON(id: String, title: String) -> Data {
        Data("""
        {
          "metadata": { "title": "\(title)", "identifier": "\(id)", "numberOfPages": 2 },
          "readingOrder": [
            { "href": "/p/0.png", "type": "image/png" },
            { "href": "/p/1.png", "type": "image/png" }
          ]
        }
        """.utf8)
    }

    private func manifestPublication(id: String, title: String, host: String, path: String = "/manifest.json") -> OPDSPublication {
        OPDSPublication(
            id: id,
            title: title,
            links: [
                OPDSLink(
                    href: URL(string: "https://\(host)\(path)")!,
                    type: "application/divina+json",
                    rels: ["self"]
                ),
            ]
        )
    }

    private func directStreamPublication(id: String, title: String, host: String) -> OPDSPublication {
        OPDSPublication(
            id: id,
            title: title,
            pageCount: 5,
            links: [
                OPDSLink(
                    href: URL(string: "https://\(host)/pse/%7BpageNumber%7D")!,
                    hrefTemplate: "https://\(host)/pse/{pageNumber}",
                    type: "image/jpeg",
                    rels: ["http://vaemendis.net/opds-pse/stream"],
                    templated: true,
                    pageCount: 5
                ),
            ]
        )
    }

    private func awaitPendingRequest(
        box: OSAllocatedUnfairLock<DeferredManifestURLProtocol.PendingRequest?>
    ) async throws -> DeferredManifestURLProtocol.PendingRequest {
        for _ in 0..<200 {
            if let req = box.withLock({ $0 }) {
                return req
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for manifest request")
        throw CancellationError()
    }

    @Test("Cancelled slow openOPDSPublication does not assign activeReaderSession")
    func testCancelledSlowOpenOPDSPublicationDoesNotOpenReader() async throws {
        let host = "opds-cancel-\(UUID().uuidString.lowercased()).local"
        let captured = OSAllocatedUnfairLock<DeferredManifestURLProtocol.PendingRequest?>(initialState: nil)
        DeferredManifestURLProtocol.handlers.withLock { $0[host] = { req in captured.withLock { $0 = req } } }
        defer { DeferredManifestURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: host) } }

        let (env, cleanup) = try await makeEnvironment(session: makeSession())
        defer { cleanup() }

        let source = Source(id: "opds-1", kind: .opds, name: "OPDS", baseURL: URL(string: "https://\(host)/opds")!)
        try env.catalogStore.upsertSources([source])

        let slowPub = manifestPublication(id: "slow-a", title: "Slow A", host: host)
        let openTask = Task { @MainActor in
            try? await env.openOPDSPublication(slowPub, source: source)
        }

        let pending = try await awaitPendingRequest(box: captured)
        // Cancel and deliver immediately to exercise both URLSession cancellation and the post-await guard.
        openTask.cancel()
        pending.deliver(body: manifestJSON(id: "slow-a", title: "Slow A"))
        await openTask.value

        #expect(env.activeReaderSession == nil)

        // A pre-cancelled open must not assign activeReaderSession or cancel another in-flight open.
        captured.withLock { $0 = nil }
        let liveTask = Task { @MainActor in
            try await env.openOPDSPublication(slowPub, source: source)
        }
        let livePending = try await awaitPendingRequest(box: captured)

        let directPub = directStreamPublication(id: "direct-cancel", title: "Direct Cancel", host: host)
        let preCancelledTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await env.openOPDSPublication(directPub, source: source)
        }
        try await preCancelledTask.value
        #expect(env.activeReaderSession == nil)

        livePending.deliver(body: manifestJSON(id: "slow-a", title: "Slow A"))
        try await liveTask.value
        #expect(env.activeReaderSession?.volume.title == "Slow A")
    }

    @Test("Slow openOPDSPublication superseded by openReader does not hijack active or closed reader")
    func testSlowOpenOPDSPublicationSupersededByOpenReader() async throws {
        let host = "opds-superseded-reader-\(UUID().uuidString.lowercased()).local"
        let captured = OSAllocatedUnfairLock<DeferredManifestURLProtocol.PendingRequest?>(initialState: nil)
        DeferredManifestURLProtocol.handlers.withLock { $0[host] = { req in captured.withLock { $0 = req } } }
        defer { DeferredManifestURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: host) } }

        let (env, cleanup) = try await makeEnvironment(session: makeSession())
        defer { cleanup() }

        let source = Source(id: "opds-1", kind: .opds, name: "OPDS", baseURL: URL(string: "https://\(host)/opds")!)
        try env.catalogStore.upsertSources([source])

        let slowPub = manifestPublication(id: "slow-a", title: "Slow A", host: host)
        let slowTask = Task { @MainActor in
            try await env.openOPDSPublication(slowPub, source: source)
        }

        let pending = try await awaitPendingRequest(box: captured)

        let otherEdition = Edition(id: "other:default", key: "default", label: "CBZ", pageCount: 10, isDefault: true, volumeID: "other-vol")
        let otherVolume = Volume(id: "other-vol", sourceID: source.id, seriesID: "other-ser", title: "Other Book", editions: [otherEdition])
        env.openReader(volume: otherVolume)
        #expect(env.activeReaderSession?.volume.id == "other-vol")

        // Now let the slow OPDS manifest complete; it must not replace the active reader.
        pending.deliver(body: manifestJSON(id: "slow-a", title: "Slow A"))
        try await slowTask.value
        #expect(env.activeReaderSession?.volume.id == "other-vol")

        // Repeat when the superseding reader is also closed before the slow manifest resolves.
        captured.withLock { $0 = nil }
        let slowTask2 = Task { @MainActor in
            try await env.openOPDSPublication(slowPub, source: source)
        }
        let pending2 = try await awaitPendingRequest(box: captured)
        env.openReader(volume: otherVolume)
        env.finishReaderSession(seriesID: otherVolume.seriesID)
        #expect(env.activeReaderSession == nil)

        pending2.deliver(body: manifestJSON(id: "slow-a", title: "Slow A"))
        try await slowTask2.value
        #expect(env.activeReaderSession == nil)
    }

    @Test("Slow openOPDSPublication superseded by openDownloadedRecord does not hijack reader")
    func testSlowOpenOPDSPublicationSupersededByOpenDownloadedRecord() async throws {
        let host = "opds-superseded-dl-\(UUID().uuidString.lowercased()).local"
        let captured = OSAllocatedUnfairLock<DeferredManifestURLProtocol.PendingRequest?>(initialState: nil)
        DeferredManifestURLProtocol.handlers.withLock { $0[host] = { req in captured.withLock { $0 = req } } }
        defer { DeferredManifestURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: host) } }

        let (env, cleanup) = try await makeEnvironment(session: makeSession())
        defer { cleanup() }

        let cbzDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opds-dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cbzDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cbzDir) }

        let source = Source(id: "opds-1", kind: .opds, name: "OPDS", baseURL: URL(string: "https://\(host)/opds")!)
        try env.catalogStore.upsertSources([source])

        // Create a valid empty CBZ archive on disk for openDownloadedRecord(catalogVolume: nil).
        let cbzURL = cbzDir.appendingPathComponent("offline.cbz")
        let archive = try Archive(url: cbzURL, accessMode: .create)
        let imgData = Data([0xFF, 0xD8, 0xFF, 0xD9])
        try archive.addEntry(with: "001.jpg", type: .file, uncompressedSize: Int64(imgData.count)) { pos, size in
            imgData.subdata(in: Int(pos)..<(Int(pos) + size))
        }
        let record = DownloadRecord(
            sourceID: source.id,
            volumeID: "offline-vol",
            editionKey: "default",
            remoteURL: URL(string: "https://\(host)/dl/offline.cbz")!,
            state: .completed(localPath: cbzURL.path, byteSize: 64)
        )

        let slowPub = manifestPublication(id: "slow-a", title: "Slow A", host: host)
        let slowTask = Task { @MainActor in
            try await env.openOPDSPublication(slowPub, source: source)
        }

        let pending = try await awaitPendingRequest(box: captured)
        env.openDownloadedRecord(record, catalogVolume: nil)
        #expect(env.activeReaderSession?.volume.id == "offline-vol")

        pending.deliver(body: manifestJSON(id: "slow-a", title: "Slow A"))
        try await slowTask.value
        #expect(env.activeReaderSession?.volume.id == "offline-vol")
    }

    @Test("Slow openOPDSPublication superseded by another openOPDSPublication does not hijack reader")
    func testSlowOpenOPDSPublicationSupersededByNewerOPDSPublication() async throws {
        let host = "opds-superseded-opds-\(UUID().uuidString.lowercased()).local"
        let captured = OSAllocatedUnfairLock<DeferredManifestURLProtocol.PendingRequest?>(initialState: nil)
        DeferredManifestURLProtocol.handlers.withLock { $0[host] = { req in captured.withLock { $0 = req } } }
        defer { DeferredManifestURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: host) } }

        let (env, cleanup) = try await makeEnvironment(session: makeSession())
        defer { cleanup() }

        let source = Source(id: "opds-1", kind: .opds, name: "OPDS", baseURL: URL(string: "https://\(host)/opds")!)
        try env.catalogStore.upsertSources([source])

        let slowPub = manifestPublication(id: "slow-a", title: "Slow A", host: host)
        let fastPub = directStreamPublication(id: "fast-b", title: "Fast B", host: host)

        let slowTask = Task { @MainActor in
            try await env.openOPDSPublication(slowPub, source: source)
        }

        let pending = try await awaitPendingRequest(box: captured)
        try await env.openOPDSPublication(fastPub, source: source)
        #expect(env.activeReaderSession?.volume.title == "Fast B")

        pending.deliver(body: manifestJSON(id: "slow-a", title: "Slow A"))
        try await slowTask.value
        #expect(env.activeReaderSession?.volume.title == "Fast B")
    }

    @Test("Incoming Connect deep link prevents an in-flight OPDS open from hijacking the sheet")
    func testIncomingConnectURLSupersedesInFlightOPDSOpen() async throws {
        let host = "opds-superseded-connect-\(UUID().uuidString.lowercased()).local"
        let captured = OSAllocatedUnfairLock<DeferredManifestURLProtocol.PendingRequest?>(initialState: nil)
        DeferredManifestURLProtocol.handlers.withLock { $0[host] = { req in captured.withLock { $0 = req } } }
        defer { DeferredManifestURLProtocol.handlers.withLock { _ = $0.removeValue(forKey: host) } }

        let (env, cleanup) = try await makeEnvironment(session: makeSession())
        defer { cleanup() }

        let source = Source(id: "opds-1", kind: .opds, name: "OPDS", baseURL: URL(string: "https://\(host)/opds")!)
        try env.catalogStore.upsertSources([source])

        let slowPub = manifestPublication(id: "slow-a", title: "Slow A", host: host)
        let slowTask = Task { @MainActor in
            try await env.openOPDSPublication(slowPub, source: source)
        }

        let pending = try await awaitPendingRequest(box: captured)
        let connectURL = try #require(URL(string: "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_secret123"))
        #expect(env.handleIncomingURL(connectURL) == true)
        #expect(env.pendingConnectRequest != nil)

        pending.deliver(body: manifestJSON(id: "slow-a", title: "Slow A"))
        try await slowTask.value
        #expect(env.activeReaderSession == nil)
        #expect(env.pendingConnectRequest != nil)
    }
}
