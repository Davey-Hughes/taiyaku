import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import ZIPFoundation
@testable import ArchiveReader
@testable import CoreModels
@testable import DownloadEngine
import OPDSClient
@testable import Storage
import TestSupport

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        self.current = start
    }

    var now: Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock {
            current = current.addingTimeInterval(seconds)
        }
    }
}

private final class MockDownloadTransport: DownloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var eventHandler: (@Sendable (DownloadTransportEvent) -> Void)?
    private var _startedRequests: [DownloadRequest] = []
    private var _activeIDs: Set<String> = []
    private var _activeAttemptsByID: [String: UInt64] = [:]
    private var _pausedIDs: [String] = []
    private var _cancelledIDs: [String] = []
    private var _peakConcurrentCount: Int = 0
    private var _pauseResumeDataByID: [String: Data] = [:]
    private var _heldPauses: [@Sendable () -> Void]?
    private var _reconnectedOSActiveIDs: [String] = []
    private var _reconnectCallCount: Int = 0

    var startedRequests: [DownloadRequest] {
        lock.withLock { _startedRequests }
    }

    var activeIDs: Set<String> {
        lock.withLock { _activeIDs }
    }

    var pausedIDs: [String] {
        lock.withLock { _pausedIDs }
    }

    var cancelledIDs: [String] {
        lock.withLock { _cancelledIDs }
    }

    var peakConcurrentCount: Int {
        lock.withLock { _peakConcurrentCount }
    }

    var reconnectCallCount: Int {
        lock.withLock { _reconnectCallCount }
    }

    func setPauseResumeData(_ data: Data, for id: String) {
        lock.withLock { _pauseResumeDataByID[id] = data }
    }

    /// From now on a paused transfer goes on until `endPausedTransfers()`.
    func holdPauses() {
        lock.withLock { _heldPauses = [] }
    }

    func endPausedTransfers() {
        let held = lock.withLock {
            defer { _heldPauses = [] }
            return _heldPauses ?? []
        }
        for end in held { end() }
    }

    func setReconnectedOSActiveIDs(_ ids: [String]) {
        lock.withLock {
            _reconnectedOSActiveIDs = ids
            for id in ids {
                _activeIDs.insert(id)
                _activeAttemptsByID[id] = 0
            }
            _peakConcurrentCount = max(_peakConcurrentCount, _activeIDs.count)
        }
    }

    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {
        lock.withLock { eventHandler = handler }
    }

    func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {
        let active: [String] = lock.withLock {
            _reconnectCallCount += 1
            return _reconnectedOSActiveIDs
        }
        completion(active)
    }

    func startDownload(_ request: DownloadRequest) {
        lock.withLock {
            _startedRequests.append(request)
            _activeIDs.insert(request.id)
            _activeAttemptsByID[request.id] = request.attempt
            _peakConcurrentCount = max(_peakConcurrentCount, _activeIDs.count)
        }
    }

    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {
        let resumeData: Data?? = lock.withLock {
            _activeIDs.remove(id)
            _activeAttemptsByID.removeValue(forKey: id)
            _pausedIDs.append(id)
            let resumeData = _pauseResumeDataByID[id]
            guard _heldPauses != nil else { return .some(resumeData) }
            _heldPauses?.append { completion(resumeData) }
            return nil
        }
        if let resumeData { completion(resumeData) }
    }

    func cancelDownload(id: String) {
        lock.withLock {
            _activeIDs.remove(id)
            _activeAttemptsByID.removeValue(forKey: id)
            _cancelledIDs.append(id)
        }
    }

    func emitProgress(id: String, attempt: UInt64? = nil, bytesReceived: Int64, totalBytes: Int64?) {
        let (handler, resolvedAttempt): ((@Sendable (DownloadTransportEvent) -> Void)?, UInt64) = lock.withLock {
            (eventHandler, attempt ?? _activeAttemptsByID[id] ?? 0)
        }
        handler?(.progress(id: id, attempt: resolvedAttempt, bytesReceived: bytesReceived, totalBytes: totalBytes))
    }

    func emitFinished(
        id: String,
        attempt: UInt64? = nil,
        temporaryFileURL: URL,
        statusCode: Int? = 200,
        mimeType: String? = nil
    ) {
        let (handler, resolvedAttempt): ((@Sendable (DownloadTransportEvent) -> Void)?, UInt64) = lock.withLock {
            let activeAttempt = _activeAttemptsByID[id]
            let resolved = attempt ?? activeAttempt ?? 0
            if attempt == nil || attempt == activeAttempt {
                _activeIDs.remove(id)
                _activeAttemptsByID.removeValue(forKey: id)
            }
            return (eventHandler, resolved)
        }
        handler?(
            .finished(
                id: id,
                attempt: resolvedAttempt,
                temporaryFileURL: temporaryFileURL,
                statusCode: statusCode,
                mimeType: mimeType
            )
        )
    }

    func emitSuspended(id: String, attempt: UInt64? = nil, resumeData: Data?) {
        let (handler, resolvedAttempt): ((@Sendable (DownloadTransportEvent) -> Void)?, UInt64) = lock.withLock {
            let activeAttempt = _activeAttemptsByID[id]
            let resolved = attempt ?? activeAttempt ?? 0
            if attempt == nil || attempt == activeAttempt {
                _activeIDs.remove(id)
                _activeAttemptsByID.removeValue(forKey: id)
            }
            return (eventHandler, resolved)
        }
        handler?(.suspended(id: id, attempt: resolvedAttempt, resumeData: resumeData))
    }

    func emitFailed(id: String, attempt: UInt64? = nil, reason: String, resumeData: Data? = nil) {
        let (handler, resolvedAttempt): ((@Sendable (DownloadTransportEvent) -> Void)?, UInt64) = lock.withLock {
            let activeAttempt = _activeAttemptsByID[id]
            let resolved = attempt ?? activeAttempt ?? 0
            if attempt == nil || attempt == activeAttempt {
                _activeIDs.remove(id)
                _activeAttemptsByID.removeValue(forKey: id)
            }
            return (eventHandler, resolved)
        }
        handler?(.failed(id: id, attempt: resolvedAttempt, reason: reason, resumeData: resumeData))
    }
}

/// Answers `stub://failed` with an error, `stub://never` with nothing, and any other host with a few bytes.
private final class StubbedTransferProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == "stub" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host != "never" else { return }
        if url.host == "failed" {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let response = URLResponse(url: url, mimeType: nil, expectedContentLength: 2, textEncodingName: nil)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("PK".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

struct DownloadEngineTests {
    private func authorization(_ headerValue: String) -> SourceAuthorization? {
        SourceAuthorization(headerValue: headerValue, sourceURL: URL(string: "https://example.com"))
    }

    // MARK: - Test 1: Multi-edition download planner policies

    @Test func testMultiEditionDownloadPlannerPolicies() {
        let rawEdition = Edition(
            id: "ed-raw",
            key: "raw",
            label: "Japanese Edition",
            pageCount: 192,
            isDefault: true,
            mediaKind: .comic,
            volumeID: "vol-1",
            remoteURL: URL(string: "https://example.com/vol-1/raw.cbz")
        )
        let enEdition = Edition(
            id: "ed-en",
            key: "en",
            label: "English",
            pageCount: 190,
            isDefault: false,
            mediaKind: .comic,
            volumeID: "vol-1",
            remoteURL: URL(string: "https://example.com/vol-1/en.cbz")
        )
        let epubEdition = Edition(
            id: "ed-epub",
            key: "novel",
            label: "Light Novel EPUB",
            pageCount: 0,
            isDefault: false,
            mediaKind: .epub,
            volumeID: "vol-1",
            remoteURL: URL(string: "https://example.com/vol-1/novel.epub")
        )
        let multiVolume = Volume(
            id: "vol-1",
            sourceID: "src-1",
            seriesID: "ser-1",
            title: "Volume 1",
            editions: [rawEdition, enEdition, epubEdition]
        )

        // `.prompt` asks user when >1 edition exists (including `.epub`).
        let promptMulti = EditionDownloadPlanner.resolveEditions(
            for: multiVolume,
            editions: multiVolume.editions,
            activeEditionKey: "raw",
            policy: .prompt
        )
        #expect(promptMulti == .needsUserSelection([rawEdition, enEdition, epubEdition]))

        // `.prompt` enqueues directly when only a single edition exists.
        let singleComicVolume = Volume(
            id: "vol-2a",
            sourceID: "src-1",
            seriesID: "ser-1",
            title: "Volume 2a",
            editions: [rawEdition]
        )
        let promptSingleComic = EditionDownloadPlanner.resolveEditions(
            for: singleComicVolume,
            editions: singleComicVolume.editions,
            activeEditionKey: nil,
            policy: .prompt
        )
        #expect(promptSingleComic == .enqueue([rawEdition]))

        // `.prompt` asks user when a comic and an `.epub` edition coexist.
        let mixedTwoVolume = Volume(
            id: "vol-2",
            sourceID: "src-1",
            seriesID: "ser-1",
            title: "Volume 2",
            editions: [rawEdition, epubEdition]
        )
        let promptMixedTwo = EditionDownloadPlanner.resolveEditions(
            for: mixedTwoVolume,
            editions: mixedTwoVolume.editions,
            activeEditionKey: nil,
            policy: .prompt
        )
        #expect(promptMixedTwo == .needsUserSelection([rawEdition, epubEdition]))

        // `.defaultOnly` prefers activeEditionKey when it matches any edition (comic or `.epub`).
        let defaultWithActive = EditionDownloadPlanner.resolveEditions(
            for: multiVolume,
            editions: multiVolume.editions,
            activeEditionKey: "en",
            policy: .defaultOnly
        )
        #expect(defaultWithActive == .enqueue([enEdition]))

        // `.defaultOnly` falls back to `isDefault == true` when activeEditionKey is nil.
        let defaultWithoutActive = EditionDownloadPlanner.resolveEditions(
            for: multiVolume,
            editions: multiVolume.editions,
            activeEditionKey: nil,
            policy: .defaultOnly
        )
        #expect(defaultWithoutActive == .enqueue([rawEdition]))

        let defaultWithEPUBActive = EditionDownloadPlanner.resolveEditions(
            for: multiVolume,
            editions: multiVolume.editions,
            activeEditionKey: "novel",
            policy: .defaultOnly
        )
        #expect(defaultWithEPUBActive == .enqueue([epubEdition]))

        // `.allEditions` picks every edition including `.epub`.
        let allEditions = EditionDownloadPlanner.resolveEditions(
            for: multiVolume,
            editions: multiVolume.editions,
            activeEditionKey: nil,
            policy: .allEditions
        )
        #expect(allEditions == .enqueue([rawEdition, enEdition, epubEdition]))

        // EPUB-only single-edition volume enqueues its `.epub` edition under all policies.
        let epubOnlyVolume = Volume(
            id: "vol-3",
            sourceID: "src-1",
            seriesID: "ser-1",
            title: "Novel",
            mediaKind: .epub,
            editions: [epubEdition]
        )
        for policy in MultiEditionDownloadPolicy.allCases {
            let decision = EditionDownloadPlanner.resolveEditions(
                for: epubOnlyVolume,
                editions: epubOnlyVolume.editions,
                activeEditionKey: "novel",
                policy: policy
            )
            #expect(decision == .enqueue([epubEdition]))
        }

        // Multi-EPUB volume respects `.prompt`, `.defaultOnly`, and `.allEditions`.
        let altEPUBEdition = Edition(
            id: "ed-epub-en",
            key: "novel-en",
            label: "Light Novel EPUB (EN)",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "vol-4",
            remoteURL: URL(string: "https://example.com/vol-4/novel-en.epub")
        )
        let multiEPUBVolume = Volume(
            id: "vol-4",
            sourceID: "src-1",
            seriesID: "ser-1",
            title: "Multi-EPUB Novel",
            mediaKind: .epub,
            editions: [epubEdition, altEPUBEdition]
        )
        #expect(
            EditionDownloadPlanner.resolveEditions(
                for: multiEPUBVolume,
                editions: multiEPUBVolume.editions,
                activeEditionKey: nil,
                policy: .prompt
            ) == .needsUserSelection([epubEdition, altEPUBEdition])
        )
        #expect(
            EditionDownloadPlanner.resolveEditions(
                for: multiEPUBVolume,
                editions: multiEPUBVolume.editions,
                activeEditionKey: nil,
                policy: .defaultOnly
            ) == .enqueue([altEPUBEdition])
        )
        #expect(
            EditionDownloadPlanner.resolveEditions(
                for: multiEPUBVolume,
                editions: multiEPUBVolume.editions,
                activeEditionKey: nil,
                policy: .allEditions
            ) == .enqueue([epubEdition, altEPUBEdition])
        )

        // Empty edition list yields empty enqueue.
        #expect(
            EditionDownloadPlanner.resolveEditions(
                for: epubOnlyVolume,
                editions: [],
                activeEditionKey: nil,
                policy: .allEditions
            ) == .enqueue([])
        )
    }

    // MARK: - Test 2: Concurrency cap enforces two active downloads

    @Test @MainActor func testConcurrencyCapEnforcesTwoActiveDownloads() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2
        )

        let id1 = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-1",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/1.cbz")!,
            authHeader: authorization("Bearer tok-1")
        )
        let id2 = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-2",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/2.cbz")!,
            authHeader: authorization("Bearer tok-1")
        )
        let id3 = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-3",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/3.cbz")!,
            authHeader: authorization("Bearer tok-1")
        )
        let id4 = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-4",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/4.cbz")!,
            authHeader: authorization("Bearer tok-1")
        )

        #expect(transport.startedRequests.map(\.id) == [id1, id2])
        #expect(transport.startedRequests[0].authHeader == authorization("Bearer tok-1"))
        #expect(transport.activeIDs == Set([id1, id2]))
        #expect(transport.peakConcurrentCount == 2)

        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .downloading(bytesReceived: 0, totalBytes: nil))
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw") == .downloading(bytesReceived: 0, totalBytes: nil))
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw") == .queued)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-4", editionKey: "raw") == .queued)
        #expect(try downloadStore.fetchDownload(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw")?.state == .queued)

        // Emit progress on download 1.
        transport.emitProgress(id: id1, bytesReceived: 512, totalBytes: 2048)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .downloading(bytesReceived: 512, totalBytes: 2048))

        // Finish download 1 -> download 3 should immediately start.
        let zip1 = stagingDir.appendingPathComponent("1.tmp")
        try makeValidZIP(at: zip1, entries: [("001.png", Data("page-1".utf8))])
        transport.emitFinished(id: id1, temporaryFileURL: zip1, statusCode: 200)
        await manager.waitForPendingCommits()

        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw").isCompleted)
        #expect(transport.startedRequests.map(\.id) == [id1, id2, id3])
        #expect(transport.activeIDs == Set([id2, id3]))
        #expect(transport.peakConcurrentCount == 2)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-4", editionKey: "raw") == .queued)

        // Finish download 2 -> download 4 should immediately start.
        let zip2 = stagingDir.appendingPathComponent("2.tmp")
        try makeValidZIP(at: zip2, entries: [("001.png", Data("page-2".utf8))])
        transport.emitFinished(id: id2, temporaryFileURL: zip2, statusCode: 200)
        await manager.waitForPendingCommits()

        #expect(transport.startedRequests.map(\.id) == [id1, id2, id3, id4])
        #expect(transport.activeIDs == Set([id3, id4]))
        #expect(transport.peakConcurrentCount == 2)

        // Finish downloads 3 and 4.
        let zip3 = stagingDir.appendingPathComponent("3.tmp")
        try makeValidZIP(at: zip3, entries: [("001.png", Data("page-3".utf8))])
        transport.emitFinished(id: id3, temporaryFileURL: zip3, statusCode: 200)

        let zip4 = stagingDir.appendingPathComponent("4.tmp")
        try makeValidZIP(at: zip4, entries: [("001.png", Data("page-4".utf8))])
        transport.emitFinished(id: id4, temporaryFileURL: zip4, statusCode: 200)
        await manager.waitForPendingCommits()

        #expect(transport.activeIDs.isEmpty)
        #expect(transport.peakConcurrentCount == 2)

        for index in 1...4 {
            let volID = "vol-\(index)"
            let expectedURL = downloadsDir
                .appendingPathComponent("src-1", isDirectory: true)
                .appendingPathComponent(volID, isDirectory: true)
                .appendingPathComponent("raw.cbz")
            #expect(FileManager.default.fileExists(atPath: expectedURL.path))
            #expect(ZIPVerifier.isValidZIPHeader(at: expectedURL))
            let stored = try downloadStore.fetchDownload(sourceID: "src-1", volumeID: volID, editionKey: "raw")
            #expect(stored?.state.localPath == "src-1/\(volID)/raw.cbz")
            #expect(manager.state(sourceID: "src-1", volumeID: volID, editionKey: "raw").localPath == expectedURL.path)
        }
    }

    // MARK: - Test 3: Corrupt download rejected before commit

    @Test @MainActor func testCorruptDownloadRejectedBeforeCommit() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2
        )

        // Case A: Fresh download receives HTTP 200 with HTML body (e.g. auth login page).
        let freshID = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-fresh",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/fresh.cbz")!
        )
        let htmlTemp1 = stagingDir.appendingPathComponent("fresh-html.tmp")
        try Data("<html><body>401 Unauthorized</body></html>".utf8).write(to: htmlTemp1)
        transport.emitFinished(id: freshID, temporaryFileURL: htmlTemp1, statusCode: 200)
        await manager.waitForPendingCommits()

        let freshState = manager.state(sourceID: "src-1", volumeID: "vol-fresh", editionKey: "raw")
        if case .failed = freshState {
            // expected
        } else {
            Issue.record("Expected .failed state for HTML body, got \(freshState)")
        }
        let freshDest = manager.destinationURL(sourceID: "src-1", volumeID: "vol-fresh", editionKey: "raw")
        #expect(!FileManager.default.fileExists(atPath: freshDest.path))
        #expect(!FileManager.default.fileExists(atPath: htmlTemp1.path))
        if case .failed = try downloadStore.fetchDownload(sourceID: "src-1", volumeID: "vol-fresh", editionKey: "raw")?.state {
            // expected
        } else {
            Issue.record("Expected DownloadStore state to be .failed")
        }

        // Case B: Existing good CBZ file is preserved when a re-download returns HTTP 200 HTML.
        let existingDest = manager.destinationURL(sourceID: "src-1", volumeID: "vol-existing", editionKey: "raw")
        try FileManager.default.createDirectory(
            at: existingDest.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try makeValidZIP(at: existingDest, entries: [("001.png", Data("good-original-cbz".utf8))])
        let originalBytes = try Data(contentsOf: existingDest)

        let redownloadID = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-existing",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/existing.cbz")!
        )
        let htmlTemp2 = stagingDir.appendingPathComponent("existing-html.tmp")
        try Data("<!DOCTYPE html><html>Login required</html>".utf8).write(to: htmlTemp2)
        transport.emitFinished(id: redownloadID, temporaryFileURL: htmlTemp2, statusCode: 200)
        await manager.waitForPendingCommits()

        let redownloadState = manager.state(sourceID: "src-1", volumeID: "vol-existing", editionKey: "raw")
        if case .failed = redownloadState {
            // expected
        } else {
            Issue.record("Expected .failed state for corrupt re-download, got \(redownloadState)")
        }
        #expect(!FileManager.default.fileExists(atPath: htmlTemp2.path))
        #expect(FileManager.default.fileExists(atPath: existingDest.path))
        #expect(try Data(contentsOf: existingDest) == originalBytes)
        #expect(ZIPVerifier.isValidZIPHeader(at: existingDest))

        // Retrying with a valid new ZIP atomically replaces the existing file.
        try manager.retry(id: redownloadID)
        let replacementTemp = stagingDir.appendingPathComponent("existing-valid-v2.tmp")
        try makeValidZIP(at: replacementTemp, entries: [("001.png", Data("good-replacement-cbz-v2".utf8))])
        let replacementBytes = try Data(contentsOf: replacementTemp)
        transport.emitFinished(id: redownloadID, temporaryFileURL: replacementTemp, statusCode: 200)
        await manager.waitForPendingCommits()

        #expect(manager.state(sourceID: "src-1", volumeID: "vol-existing", editionKey: "raw").isCompleted)
        #expect(try Data(contentsOf: existingDest) == replacementBytes)
        #expect(replacementBytes != originalBytes)

        // Case C: Non-2xx HTTP status (e.g. 500) is rejected even if temp file is a valid ZIP.
        let serverErrorID = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-500",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/500.cbz")!
        )
        let validZipTemp = stagingDir.appendingPathComponent("500.tmp")
        try makeValidZIP(at: validZipTemp, entries: [("001.png", Data("zip".utf8))])
        transport.emitFinished(id: serverErrorID, temporaryFileURL: validZipTemp, statusCode: 500)

        let errorDest = manager.destinationURL(sourceID: "src-1", volumeID: "vol-500", editionKey: "raw")
        #expect(!FileManager.default.fileExists(atPath: errorDest.path))
        #expect(!FileManager.default.fileExists(atPath: validZipTemp.path))
        if case .failed = manager.state(sourceID: "src-1", volumeID: "vol-500", editionKey: "raw") {
            // expected
        } else {
            Issue.record("Expected .failed state for HTTP 500")
        }
    }

    // MARK: - Test 4: Delete download removes disk file and keeps progress

    @Test @MainActor func testDeleteDownloadRemovesDiskFileAndKeepsProgress() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let downloadStore = DownloadStore(database: db)
        let progressStore = ProgressStore(database: db)
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2
        )

        let source = Source(id: "src-1", kind: .taiyaku, name: "Home Server")
        try catalog.upsertSources([source])
        let series = Series(id: "ser-1", sourceID: source.id, title: "Yotsuba&!")
        let volume = Volume(id: "vol-1", sourceID: source.id, seriesID: series.id, title: "Volume 1")
        let edition = Edition(
            id: "ed-1",
            key: "raw",
            label: "Japanese Edition",
            pageCount: 192,
            isDefault: true,
            mediaKind: .comic,
            volumeID: volume.id,
            remoteURL: URL(string: "https://example.com/vol-1/raw.cbz")
        )
        try catalog.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: [edition]
        )

        let progress = ReadingProgress(
            volumeID: volume.id,
            editionKey: edition.key,
            pageIndex: 42,
            totalPages: 192,
            isCompleted: false,
            updatedAt: Date(timeIntervalSince1970: 5_000)
        )
        try progressStore.saveProgress(progress, needsSync: true)

        let id = try manager.enqueue(
            sourceID: source.id,
            volumeID: volume.id,
            editionKey: edition.key,
            remoteURL: edition.remoteURL!
        )
        let zipTemp = stagingDir.appendingPathComponent("vol-1.tmp")
        try makeValidZIP(at: zipTemp, entries: [("001.png", Data("manga-page".utf8))])
        transport.emitFinished(id: id, temporaryFileURL: zipTemp, statusCode: 200)
        await manager.waitForPendingCommits()

        let fileURL = manager.destinationURL(sourceID: source.id, volumeID: volume.id, editionKey: edition.key)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(manager.state(sourceID: source.id, volumeID: volume.id, editionKey: edition.key).isCompleted)

        // Delete the download: disk file disappears, DownloadStore resets to .remote, ProgressStore is untouched.
        try manager.deleteDownload(sourceID: source.id, volumeID: volume.id, editionKey: edition.key)

        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(manager.state(sourceID: source.id, volumeID: volume.id, editionKey: edition.key) == .remote)
        #expect(try downloadStore.fetchDownload(sourceID: source.id, volumeID: volume.id, editionKey: edition.key)?.state == .remote)
        #expect(try catalog.fetchEditions(volumeID: volume.id).first?.downloadState == .remote)

        let preserved = try progressStore.fetchProgress(volumeID: volume.id, editionKey: edition.key)
        #expect(preserved?.pageIndex == 42)
        #expect(preserved?.totalPages == 192)
    }

    // MARK: - Test 5: Pause, resume, cancel, and retry lifecycle

    @Test @MainActor func testPauseResumeCancelAndRetryLifecycle() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2
        )

        let id1 = try manager.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: URL(string: "https://example.com/1.cbz")!)
        let id2 = try manager.enqueue(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", remoteURL: URL(string: "https://example.com/2.cbz")!)
        let id3 = try manager.enqueue(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw", remoteURL: URL(string: "https://example.com/3.cbz")!)

        // Pause active download 1 -> frees a slot so queued download 3 starts immediately.
        let savedResumeData = Data("resume-token-1".utf8)
        transport.setPauseResumeData(savedResumeData, for: id1)
        try manager.pause(id: id1)

        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .paused)
        #expect(transport.pausedIDs == [id1])
        #expect(transport.activeIDs == Set([id2, id3]))

        // Cancel active download 2 -> resets to .remote.
        try manager.cancel(id: id2)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw") == .remote)
        #expect(transport.cancelledIDs == [id2])
        #expect(transport.activeIDs == Set([id3]))

        // Resume download 1 -> restarts with saved resume data.
        try manager.resume(id: id1)
        #expect(transport.activeIDs == Set([id1, id3]))
        let resumedRequest = transport.startedRequests.last(where: { $0.id == id1 })
        #expect(resumedRequest?.resumeData == savedResumeData)

        // Fail download 3 -> transitions to .failed, then retry re-starts and completes it.
        transport.emitFailed(id: id3, reason: "Network lost")
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw") == .failed(reason: "Network lost"))

        try manager.retry(id: id3)
        #expect(transport.activeIDs.contains(id3))

        let zip3 = stagingDir.appendingPathComponent("3-retry.tmp")
        try makeValidZIP(at: zip3, entries: [("001.png", Data("ok".utf8))])
        transport.emitFinished(id: id3, temporaryFileURL: zip3, statusCode: 200)
        await manager.waitForPendingCommits()
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw").isCompleted)
    }

    // MARK: - Test 6: Path sanitization and background session configuration

    @Test @MainActor func testPathSanitizationAndBackgroundSessionIdentifier() throws {
        #expect(BackgroundURLSessionTransport.defaultSessionIdentifier == "dev.taiyaku.downloads")
        let bgTransport = BackgroundURLSessionTransport()
        let config = bgTransport.makeSessionConfiguration()
        #expect(config.identifier == "dev.taiyaku.downloads")
        #expect(config.isDiscretionary == false)
        #expect(config.httpShouldSetCookies == false)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.httpCookieStorage == nil)

        let authedDownloadRequest = BackgroundURLSessionTransport.makeURLRequest(
            for: DownloadRequest(
                id: "dl-authed",
                remoteURL: URL(string: "https://komga.example/books/1/file")!,
                authHeader: SourceAuthorization(
                    headerValue: "Basic dXNlcjpwYXNz",
                    sourceURL: URL(string: "https://komga.example/opds")
                ),
                resumeData: nil,
                attempt: 1
            )
        )
        #expect(authedDownloadRequest.httpShouldHandleCookies == false)
        #expect(authedDownloadRequest.value(forHTTPHeaderField: "Authorization") == "Basic dXNlcjpwYXNz")

        let unauthedDownloadRequest = BackgroundURLSessionTransport.makeURLRequest(
            for: DownloadRequest(
                id: "dl-unauthed",
                remoteURL: URL(string: "https://komga.example/books/1/file")!,
                authHeader: nil,
                resumeData: nil,
                attempt: 1
            )
        )
        #expect(unauthedDownloadRequest.httpShouldHandleCookies == false)
        #expect(unauthedDownloadRequest.value(forHTTPHeaderField: "Authorization") == nil)

        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)

        let db = try DatabaseManager.inMemory()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: MockDownloadTransport(),
            downloadsDirectory: downloadsDir
        )

        let sanitized = manager.destinationURL(
            sourceID: "../evil/src",
            volumeID: "vol:1/../../escape",
            editionKey: "../raw"
        ).standardizedFileURL
        let rootPath = downloadsDir.standardizedFileURL.path
        #expect(sanitized.path.hasPrefix(rootPath + "/"))
        #expect(sanitized.pathExtension == "cbz")
    }

    // MARK: - Test 7: Throttled SQLite persistence for progress updates

    @Test @MainActor func testProgressPersistenceIsThrottled() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = MockDownloadTransport()
        let clock = MutableClock(Date(timeIntervalSince1970: 1_000))
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2,
            progressPersistInterval: 0.75,
            now: { clock.now }
        )

        let id = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-1",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/1.cbz")!
        )
        #expect(try downloadStore.fetchDownload(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")?.state == .downloading(bytesReceived: 0, totalBytes: nil))

        // Rapid progress updates within 0.75s update in-memory state immediately, but do NOT write to SQLite.
        clock.advance(by: 0.10)
        transport.emitProgress(id: id, bytesReceived: 512, totalBytes: 4096)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .downloading(bytesReceived: 512, totalBytes: 4096))
        #expect(try downloadStore.fetchDownload(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")?.state == .downloading(bytesReceived: 0, totalBytes: nil))

        clock.advance(by: 0.40) // total elapsed: 0.50s < 0.75s
        transport.emitProgress(id: id, bytesReceived: 1024, totalBytes: 4096)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .downloading(bytesReceived: 1024, totalBytes: 4096))
        #expect(try downloadStore.fetchDownload(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")?.state == .downloading(bytesReceived: 0, totalBytes: nil))

        // Once 0.75s has elapsed since the last persisted write, SQLite updates.
        clock.advance(by: 0.30) // total elapsed: 0.80s >= 0.75s
        transport.emitProgress(id: id, bytesReceived: 2048, totalBytes: 4096)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .downloading(bytesReceived: 2048, totalBytes: 4096))
        #expect(try downloadStore.fetchDownload(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")?.state == .downloading(bytesReceived: 2048, totalBytes: 4096))

        // Lifecycle transitions (completion) persist immediately regardless of throttle interval.
        clock.advance(by: 0.05)
        let zipTemp = stagingDir.appendingPathComponent("throttled.tmp")
        try makeValidZIP(at: zipTemp, entries: [("001.png", Data("page".utf8))])
        transport.emitFinished(id: id, temporaryFileURL: zipTemp, statusCode: 200)
        await manager.waitForPendingCommits()
        #expect(try downloadStore.fetchDownload(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")?.state.isCompleted == true)
    }

    // MARK: - Test 8: Stale transport events are fenced by attempt token

    @Test @MainActor func testStaleTransportEventsAreFencedByAttempt() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2
        )

        // Case A: Active download is retried -> old attempt is cancelled and stale callbacks are ignored.
        let id1 = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-1",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/1.cbz")!
        )
        let attempt1 = try #require(transport.startedRequests.last(where: { $0.id == id1 })?.attempt)
        #expect(attempt1 > 0)

        try manager.retry(id: id1)
        #expect(transport.cancelledIDs.contains(id1))
        let attempt2 = try #require(transport.startedRequests.last(where: { $0.id == id1 })?.attempt)
        #expect(attempt2 > attempt1)

        // Stale progress, failure, and completion from attempt1 must NOT affect attempt2.
        transport.emitProgress(id: id1, attempt: attempt1, bytesReceived: 999, totalBytes: 1000)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .downloading(bytesReceived: 0, totalBytes: nil))

        transport.emitFailed(id: id1, attempt: attempt1, reason: "Stale timeout")
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .downloading(bytesReceived: 0, totalBytes: nil))

        let staleZip = stagingDir.appendingPathComponent("stale-1.tmp")
        try makeValidZIP(at: staleZip, entries: [("001.png", Data("stale".utf8))])
        transport.emitFinished(id: id1, attempt: attempt1, temporaryFileURL: staleZip, statusCode: 200)
        await manager.waitForPendingCommits()
        #expect(!FileManager.default.fileExists(atPath: staleZip.path))
        #expect(!FileManager.default.fileExists(atPath: manager.destinationURL(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw").path))
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .downloading(bytesReceived: 0, totalBytes: nil))

        // Valid completion for attempt2 commits normally.
        let freshZip = stagingDir.appendingPathComponent("fresh-2.tmp")
        try makeValidZIP(at: freshZip, entries: [("001.png", Data("fresh-v2".utf8))])
        let freshBytes = try Data(contentsOf: freshZip)
        transport.emitFinished(id: id1, attempt: attempt2, temporaryFileURL: freshZip, statusCode: 200)
        await manager.waitForPendingCommits()

        let dest1 = manager.destinationURL(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw").isCompleted)
        #expect(try Data(contentsOf: dest1) == freshBytes)

        // Case B: Cancel and immediately re-enqueue -> stale callbacks from prior attempt are fenced.
        let id2 = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-2",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/2.cbz")!
        )
        let firstAttempt = try #require(transport.startedRequests.last(where: { $0.id == id2 })?.attempt)
        try manager.cancel(id: id2)
        _ = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-2",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/2.cbz")!
        )
        let secondAttempt = try #require(transport.startedRequests.last(where: { $0.id == id2 })?.attempt)
        #expect(secondAttempt > firstAttempt)

        transport.emitFailed(id: id2, attempt: firstAttempt, reason: "Late cancel error")
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw") == .downloading(bytesReceived: 0, totalBytes: nil))

        let validZip2 = stagingDir.appendingPathComponent("vol-2-ok.tmp")
        try makeValidZIP(at: validZip2, entries: [("001.png", Data("v2".utf8))])
        transport.emitFinished(id: id2, attempt: secondAttempt, temporaryFileURL: validZip2, statusCode: 200)
        await manager.waitForPendingCommits()
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw").isCompleted)
    }

    // MARK: - Test 9: Relaunch reconciliation, FIFO queue resumption & main-queue ordering

    @Test @MainActor func testRelaunchReconcilesActiveDownloadsAndResumesQueuedFIFO() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)

        let id1 = DownloadManager.downloadID(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")
        let id2 = DownloadManager.downloadID(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw")
        let id3 = DownloadManager.downloadID(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw")
        let id4 = DownloadManager.downloadID(sourceID: "src-1", volumeID: "vol-4", editionKey: "raw")

        // Persist pre-crash state: vol-1 & vol-2 downloading, vol-3 & vol-4 queued (vol-3 older than vol-4).
        try downloadStore.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: URL(string: "https://example.com/1.cbz")!)
        try downloadStore.updateState(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", state: .downloading(bytesReceived: 500, totalBytes: 2000))
        try downloadStore.enqueue(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", remoteURL: URL(string: "https://example.com/2.cbz")!)
        try downloadStore.updateState(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", state: .downloading(bytesReceived: 100, totalBytes: 2000))
        try downloadStore.enqueue(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw", remoteURL: URL(string: "https://example.com/3.cbz")!)
        try downloadStore.enqueue(sourceID: "src-1", volumeID: "vol-4", editionKey: "raw", remoteURL: URL(string: "https://example.com/4.cbz")!)

        // Simulate OS background session reporting ONLY vol-1 still running; vol-2 was orphaned.
        let transport = MockDownloadTransport()
        transport.setReconnectedOSActiveIDs([id1])

        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2
        )

        #expect(transport.reconnectCallCount == 1)
        // vol-1 occupies slot 1 (reconnected, not re-started); orphaned vol-2 starts in slot 2.
        #expect(manager.activeIDs == [id1, id2])
        #expect(transport.startedRequests.map(\.id) == [id2])
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw") == .queued)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-4", editionKey: "raw") == .queued)

        // Pausing reconnected vol-1 forwards pause to transport and promotes vol-3 in FIFO order.
        try manager.pause(id: id1)
        #expect(transport.pausedIDs == [id1])
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .paused)
        #expect(transport.startedRequests.map(\.id) == [id2, id3])
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-4", editionKey: "raw") == .queued)

        // Completing vol-2 promotes vol-4 next.
        let zip2 = stagingDir.appendingPathComponent("relaunch-2.tmp")
        try makeValidZIP(at: zip2, entries: [("001.png", Data("two".utf8))])
        transport.emitFinished(id: id2, temporaryFileURL: zip2, statusCode: 200)
        await manager.waitForPendingCommits()
        #expect(transport.startedRequests.map(\.id) == [id2, id3, id4])

        // Verify background-thread `.finished` commits before `waitForPendingCommits()` returns.
        let zip3 = stagingDir.appendingPathComponent("relaunch-3.tmp")
        try makeValidZIP(at: zip3, entries: [("001.png", Data("three".utf8))])
        let attempt3 = try #require(transport.startedRequests.last(where: { $0.id == id3 })?.attempt)

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                transport.emitFinished(id: id3, attempt: attempt3, temporaryFileURL: zip3, statusCode: 200)
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
        }
        await manager.waitForPendingCommits()
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw").isCompleted)
        #expect(FileManager.default.fileExists(
            atPath: manager.destinationURL(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw").path
        ))
    }

    // MARK: - Test 10: Relaunch authHeaderProvider & deferred reconnection concurrency cap

    @Test @MainActor func testRelaunchAuthProviderAndDeferredReconnectConcurrencyCap() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)

        let id1 = DownloadManager.downloadID(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")
        let id2 = DownloadManager.downloadID(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw")
        let id3 = DownloadManager.downloadID(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw")

        // vol-1 & vol-2 were downloading (vol-1 still active in OS, vol-2 orphaned), vol-3 is queued.
        try downloadStore.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: URL(string: "https://example.com/1.cbz")!)
        try downloadStore.updateState(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", state: .downloading(bytesReceived: 100, totalBytes: 1000))
        try downloadStore.enqueue(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", remoteURL: URL(string: "https://example.com/2.cbz")!)
        try downloadStore.updateState(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", state: .downloading(bytesReceived: 200, totalBytes: 1000))
        try downloadStore.enqueue(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw", remoteURL: URL(string: "https://example.com/3.cbz")!)

        final class DeferredReconnectTransport: DownloadTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var reconnectCompletion: (@Sendable ([String]) -> Void)?
            private var _startedRequests: [DownloadRequest] = []

            var startedRequests: [DownloadRequest] { lock.withLock { _startedRequests } }

            func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {}
            func startDownload(_ request: DownloadRequest) { lock.withLock { _startedRequests.append(request) } }
            func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) { completion(nil) }
            func cancelDownload(id: String) {}
            func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {
                lock.withLock { reconnectCompletion = completion }
            }
            func completeReconnect(activeIDs: [String]) {
                let comp = lock.withLock {
                    let c = reconnectCompletion
                    reconnectCompletion = nil
                    return c
                }
                comp?(activeIDs)
            }
        }

        let transport = DeferredReconnectTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2,
            authHeaderProvider: { sourceID in
                sourceID == "src-1"
                    ? SourceAuthorization(
                        headerValue: "Basic ZnJlc2g6c2VjcmV0",
                        sourceURL: URL(string: "https://example.com")
                    )
                    : nil
            }
        )

        // Launch-time drainQueue() BEFORE reconnect finishes must NOT start vol-3 (2 pending reconnections already hit cap).
        manager.drainQueue()
        #expect(transport.startedRequests.isEmpty)

        // Complete reconnect reporting vol-1 active; vol-2 is orphaned and starts with fresh authHeader, vol-3 stays queued!
        transport.completeReconnect(activeIDs: [id1])
        await Task.yield()

        #expect(transport.startedRequests.map(\.id) == [id2])
        #expect(transport.startedRequests[0].authHeader == authorization("Basic ZnJlc2g6c2VjcmV0"))
        #expect(manager.activeIDs == [id1, id2])
        #expect(manager.queuedIDs == [id3])
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw") == .queued)
    }

    // MARK: - Test 11: Non-ASCII path sanitization avoids collisions

    @Test @MainActor func testNonASCIIAndPunctuationPathSanitizationAvoidsCollisions() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let db = try DatabaseManager.inMemory()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: MockDownloadTransport(),
            downloadsDirectory: tempDir
        )

        // Clean safe ASCII stays verbatim.
        #expect(DownloadManager.sanitizePathComponent("src-1") == "src-1")
        #expect(DownloadManager.sanitizePathComponent("raw_2.0") == "raw_2.0")

        // Distinct non-ASCII and punctuation names get distinct deterministic SHA-256 suffixes.
        let url1 = manager.destinationURL(sourceID: "src-1", volumeID: "第1巻", editionKey: "raw")
        let url2 = manager.destinationURL(sourceID: "src-1", volumeID: "第1話", editionKey: "raw")
        #expect(url1 != url2)
        #expect(url1 == manager.destinationURL(sourceID: "src-1", volumeID: "第1巻", editionKey: "raw"))

        let urlColon = manager.destinationURL(sourceID: "src-1", volumeID: "a:b", editionKey: "raw")
        let urlSlash = manager.destinationURL(sourceID: "src-1", volumeID: "a/b", editionKey: "raw")
        #expect(urlColon != urlSlash)
    }

    // MARK: - Test 12: BackgroundURLSessionTransport waits for pending commits & cancels fence stale commit

    @Test @MainActor func testBackgroundFinishEventsWaitsForPendingCommitsAndCancelFencesCommit() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        // Verify BackgroundURLSessionTransport.urlSessionDidFinishEvents waits for backgroundCommitWaiter.
        let bgTransport = BackgroundURLSessionTransport(
            sessionIdentifier: "dev.taiyaku.test.\(UUID().uuidString)",
            stagingDirectory: stagingDir
        )
        defer { bgTransport.invalidateAndCancel() }

        let waiterStarted = TestLockedBox(false)
        let waiterFinished = TestLockedBox(false)
        let completionCalled = TestLockedBox(false)
        bgTransport.setBackgroundCommitWaiter {
            waiterStarted.set(true)
            try? await Task.sleep(for: .milliseconds(50))
            waiterFinished.set(true)
        }
        let dummySession = URLSession(configuration: .ephemeral)
        defer { dummySession.invalidateAndCancel() }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bgTransport.handleEventsForBackgroundURLSession {
                completionCalled.set(true)
                continuation.resume()
            }
            bgTransport.urlSessionDidFinishEvents(forBackgroundURLSession: dummySession)
        }
        #expect(waiterStarted.get())
        #expect(waiterFinished.get())
        #expect(completionCalled.get())

        // Verify cancelling mid-commit fences the stale background verification task.
        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let mockTransport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: mockTransport,
            downloadsDirectory: downloadsDir
        )
        let id = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-cancel",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/cancel.cbz")!
        )
        let zip = stagingDir.appendingPathComponent("cancel.tmp")
        try makeValidZIP(at: zip, entries: [("001.png", Data("data".utf8))])
        mockTransport.emitFinished(id: id, temporaryFileURL: zip, statusCode: 200)
        // Cancel immediately before background commit task finishes.
        try manager.cancel(id: id)
        await manager.waitForPendingCommits()

        #expect(manager.state(sourceID: "src-1", volumeID: "vol-cancel", editionKey: "raw") == .remote)
        #expect(!FileManager.default.fileExists(
            atPath: manager.destinationURL(sourceID: "src-1", volumeID: "vol-cancel", editionKey: "raw").path
        ))
    }

    // MARK: - Test 13: Cold background-launch race where finish events arrive before app delegate handler

    @Test @MainActor func testBackgroundFinishEventsBeforeHandleEventsStillWaitsAndCompletes() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let bgTransport = BackgroundURLSessionTransport(
            sessionIdentifier: "dev.taiyaku.test.coldrace.\(UUID().uuidString)",
            stagingDirectory: stagingDir
        )
        defer { bgTransport.invalidateAndCancel() }

        let waiterStarted = TestLockedBox(false)
        let waiterFinished = TestLockedBox(false)
        let waiterFinishedAtCompletion = TestLockedBox(false)
        let completionCalled = TestLockedBox(false)
        bgTransport.setBackgroundCommitWaiter {
            waiterStarted.set(true)
            try? await Task.sleep(for: .milliseconds(50))
            waiterFinished.set(true)
        }
        let dummySession = URLSession(configuration: .ephemeral)
        defer { dummySession.invalidateAndCancel() }

        // Simulate cold launch: reconnect instantiated URLSession and OS delivered finish events
        // BEFORE UIApplicationDelegate called handleEventsForBackgroundURLSession.
        bgTransport.urlSessionDidFinishEvents(forBackgroundURLSession: dummySession)

        // Now UIApplicationDelegate registers the completion handler late.
        bgTransport.handleEventsForBackgroundURLSession {
            waiterFinishedAtCompletion.set(waiterFinished.get())
            completionCalled.set(true)
        }

        // Generous, because the other tests of this suite keep the main actor busy at the same time.
        let deadline = Date().addingTimeInterval(30)
        while !completionCalled.get() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(waiterStarted.get())
        #expect(waiterFinished.get())
        #expect(waiterFinishedAtCompletion.get())
        #expect(completionCalled.get())

        // Verify the pending-finish flag was consumed: a subsequent wakeup waits for its own finish event.
        let secondCompletionCalled = TestLockedBox(false)
        bgTransport.handleEventsForBackgroundURLSession {
            secondCompletionCalled.set(true)
        }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(!secondCompletionCalled.get())

        bgTransport.urlSessionDidFinishEvents(forBackgroundURLSession: dummySession)
        let secondDeadline = Date().addingTimeInterval(30)
        while !secondCompletionCalled.get() && Date() < secondDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(secondCompletionCalled.get())

        // Simulate foreground launch where finish events fire without UIKit registering a handler:
        // clearing the pending flag on foreground activation prevents a future background wakeup's
        // handler from firing prematurely before its real finish events arrive.
        bgTransport.urlSessionDidFinishEvents(forBackgroundURLSession: dummySession)
        bgTransport.clearPendingBackgroundFinishIfNeeded()

        let thirdCompletionCalled = TestLockedBox(false)
        bgTransport.handleEventsForBackgroundURLSession {
            thirdCompletionCalled.set(true)
        }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(!thirdCompletionCalled.get())

        bgTransport.urlSessionDidFinishEvents(forBackgroundURLSession: dummySession)
        let thirdDeadline = Date().addingTimeInterval(30)
        while !thirdCompletionCalled.get() && Date() < thirdDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(thirdCompletionCalled.get())
    }

    // MARK: - Test 14: In-memory progress publishing is throttled

    @Test @MainActor func testInMemoryProgressPublishingIsThrottled() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = MockDownloadTransport()
        let clock = MutableClock(Date(timeIntervalSince1970: 2_000))
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2,
            progressPersistInterval: 0.75,
            progressPublishInterval: 0.25,
            now: { clock.now }
        )

        #expect(DownloadManager.defaultProgressPublishInterval == 0.25)
        #expect(manager.progressPublishInterval == 0.25)

        let id = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-throttle",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/throttle.cbz")!
        )

        // First progress event publishes immediately even right after start.
        clock.advance(by: 0.0625)
        transport.emitProgress(id: id, bytesReceived: 100, totalBytes: 1000)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-throttle", editionKey: "raw") == .downloading(bytesReceived: 100, totalBytes: 1000))
        let firstPublishTimestamp = manager.record(for: id)?.updatedAt

        // Rapid progress events within progressPublishInterval (< 0.25s) must NOT churn in-memory state.
        clock.advance(by: 0.0625) // 0.0625s since last publish
        transport.emitProgress(id: id, bytesReceived: 200, totalBytes: 1000)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-throttle", editionKey: "raw") == .downloading(bytesReceived: 100, totalBytes: 1000))
        #expect(manager.record(for: id)?.updatedAt == firstPublishTimestamp)

        clock.advance(by: 0.125) // 0.1875s since last publish (< 0.25s)
        transport.emitProgress(id: id, bytesReceived: 400, totalBytes: 1000)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-throttle", editionKey: "raw") == .downloading(bytesReceived: 100, totalBytes: 1000))
        #expect(manager.record(for: id)?.updatedAt == firstPublishTimestamp)

        // Reaching >= progressPublishInterval publishes immediately.
        clock.advance(by: 0.0625) // exact 0.25s since last publish
        transport.emitProgress(id: id, bytesReceived: 600, totalBytes: 1000)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-throttle", editionKey: "raw") == .downloading(bytesReceived: 600, totalBytes: 1000))
        #expect(manager.record(for: id)?.updatedAt == clock.now)

        // 100% completion flushes immediately even within < 0.25s of last publish.
        clock.advance(by: 0.03)
        transport.emitProgress(id: id, bytesReceived: 1000, totalBytes: 1000)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-throttle", editionKey: "raw") == .downloading(bytesReceived: 1000, totalBytes: 1000))

        // Pause + resume clears throttle timestamp so first progress after resume publishes immediately.
        try manager.pause(id: id)
        try manager.resume(id: id)
        clock.advance(by: 0.01)
        transport.emitProgress(id: id, bytesReceived: 50, totalBytes: 1000)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-throttle", editionKey: "raw") == .downloading(bytesReceived: 50, totalBytes: 1000))

        // If persistence fires before progressPublishInterval elapses, in-memory state also updates.
        let transport2 = MockDownloadTransport()
        let store2 = DownloadStore(database: try DatabaseManager.inMemory())
        let manager2 = DownloadManager(
            downloadStore: store2,
            transport: transport2,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2,
            progressPersistInterval: 0.20,
            progressPublishInterval: 0.60,
            now: { clock.now }
        )
        let id2 = try manager2.enqueue(
            sourceID: "src-1",
            volumeID: "vol-persist-sync",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/persist-sync.cbz")!
        )
        clock.advance(by: 0.01)
        transport2.emitProgress(id: id2, bytesReceived: 100, totalBytes: 1000)
        #expect(manager2.state(sourceID: "src-1", volumeID: "vol-persist-sync", editionKey: "raw") == .downloading(bytesReceived: 100, totalBytes: 1000))

        clock.advance(by: 0.25) // >= 0.20s persist interval, < 0.60s publish interval
        transport2.emitProgress(id: id2, bytesReceived: 350, totalBytes: 1000)
        #expect(manager2.state(sourceID: "src-1", volumeID: "vol-persist-sync", editionKey: "raw") == .downloading(bytesReceived: 350, totalBytes: 1000))
        #expect(try store2.fetchDownload(sourceID: "src-1", volumeID: "vol-persist-sync", editionKey: "raw")?.state == .downloading(bytesReceived: 350, totalBytes: 1000))
    }

    // MARK: - Test 15: Cover thumbnail generation and cleanup on delete

    @Test @MainActor func testCoverThumbnailGenerationAndCleanupOnDelete() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2
        )

        // Verify static sibling thumbnail URL helper (including edition keys containing dots).
        let sampleArchive = downloadsDir.appendingPathComponent("src-1/vol-1/raw_2.0.cbz")
        let expectedSampleThumb = downloadsDir.appendingPathComponent("src-1/vol-1/raw_2.0.thumb.jpg")
        #expect(DownloadManager.thumbnailURL(forArchiveURL: sampleArchive) == expectedSampleThumb)

        // Download 1: valid CBZ with a real 1200x800 PNG page 0 -> produces resized JPEG thumbnail <= 600px.
        let idRaw = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-cover",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/vol-cover/raw.cbz")!
        )
        let pngData = try makePNGData(width: 1200, height: 800)
        let zipRaw = stagingDir.appendingPathComponent("vol-cover-raw.tmp")
        try makeValidZIP(at: zipRaw, entries: [("001.png", pngData)])
        transport.emitFinished(id: idRaw, temporaryFileURL: zipRaw, statusCode: 200)
        await manager.waitForPendingCommits()

        let destRaw = manager.destinationURL(sourceID: "src-1", volumeID: "vol-cover", editionKey: "raw")
        let expectedThumbRaw = DownloadManager.thumbnailURL(forArchiveURL: destRaw)
        #expect(FileManager.default.fileExists(atPath: destRaw.path))
        #expect(FileManager.default.fileExists(atPath: expectedThumbRaw.path))

        let resolvedThumbRaw = try #require(
            manager.thumbnailURL(sourceID: "src-1", volumeID: "vol-cover", editionKey: "raw")
        )
        #expect(resolvedThumbRaw.isFileURL)
        #expect(resolvedThumbRaw.standardizedFileURL == expectedThumbRaw.standardizedFileURL)

        // Verify the generated file is a valid JPEG resized to <= 600px on the long edge.
        let thumbSource = try #require(CGImageSourceCreateWithURL(resolvedThumbRaw as CFURL, nil))
        #expect(CGImageSourceGetType(thumbSource) as String? == UTType.jpeg.identifier)
        let thumbProps = try #require(CGImageSourceCopyPropertiesAtIndex(thumbSource, 0, nil) as? [CFString: Any])
        let thumbWidth = try #require((thumbProps[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue)
        let thumbHeight = try #require((thumbProps[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue)
        #expect(max(thumbWidth, thumbHeight) == 600)
        #expect(min(thumbWidth, thumbHeight) == 400)

        // Download 2: second edition for the same volume with a real 1x1 PNG -> localThumbnailURL preference works.
        let idEn = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-cover",
            editionKey: "en",
            remoteURL: URL(string: "https://example.com/vol-cover/en.cbz")!
        )
        let tinyPNG = try makePNGData(width: 1, height: 1)
        let zipEn = stagingDir.appendingPathComponent("vol-cover-en.tmp")
        try makeValidZIP(at: zipEn, entries: [("001.png", tinyPNG)])
        transport.emitFinished(id: idEn, temporaryFileURL: zipEn, statusCode: 200)
        await manager.waitForPendingCommits()

        let resolvedThumbEn = try #require(
            manager.thumbnailURL(sourceID: "src-1", volumeID: "vol-cover", editionKey: "en")
        )
        #expect(
            manager.localThumbnailURL(forVolumeID: "vol-cover", preferredEditionKey: "en")?.standardizedFileURL
                == resolvedThumbEn.standardizedFileURL
        )
        #expect(
            manager.localThumbnailURL(forVolumeID: "vol-cover", preferredEditionKey: "raw")?.standardizedFileURL
                == resolvedThumbRaw.standardizedFileURL
        )
        #expect(manager.localThumbnailURL(forVolumeID: "vol-cover", preferredEditionKey: "missing") != nil)

        // Download 3: valid ZIP whose page 0 is undecodable bytes -> download STILL completes (best-effort thumbnail).
        let idBadImg = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-bad-img",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/vol-bad-img/raw.cbz")!
        )
        let zipBadImg = stagingDir.appendingPathComponent("vol-bad-img.tmp")
        try makeValidZIP(at: zipBadImg, entries: [("001.png", Data("not-a-valid-png".utf8))])
        transport.emitFinished(id: idBadImg, temporaryFileURL: zipBadImg, statusCode: 200)
        await manager.waitForPendingCommits()

        #expect(manager.state(sourceID: "src-1", volumeID: "vol-bad-img", editionKey: "raw").isCompleted)
        #expect(manager.thumbnailURL(sourceID: "src-1", volumeID: "vol-bad-img", editionKey: "raw") == nil)
        #expect(manager.localThumbnailURL(forVolumeID: "vol-bad-img") == nil)

        // Deleting `raw` removes both `.cbz` and `.thumb.jpg`; `localThumbnailURL` falls back to `en`.
        try manager.deleteDownload(sourceID: "src-1", volumeID: "vol-cover", editionKey: "raw")
        #expect(!FileManager.default.fileExists(atPath: destRaw.path))
        #expect(!FileManager.default.fileExists(atPath: expectedThumbRaw.path))
        #expect(manager.thumbnailURL(sourceID: "src-1", volumeID: "vol-cover", editionKey: "raw") == nil)
        #expect(
            manager.localThumbnailURL(forVolumeID: "vol-cover", preferredEditionKey: "raw")?.standardizedFileURL
                == resolvedThumbEn.standardizedFileURL
        )
    }

    /// A download does not know its source's kind: the cover is the server's first page, or the
    /// device's when the server would list none or its first does not load.
    @Test @MainActor func testCoverThumbnailDrawsTheServersFirstPageElseTheDevices() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: try DatabaseManager.inMemory()),
            transport: transport,
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true)
        )
        let wide = try makePNGData(width: 40, height: 20)
        let tall = try makePNGData(width: 20, height: 40)

        for (volumeID, directories, entries, size) in [
            ("vol-mixed", [], [("001.heic", wide), ("002.png", tall)], [20, 40]),
            ("vol-heic", [], [("001.heic", wide), ("002.heic", tall)], [40, 20]),
            ("vol-no-first", ["000.png"], [("001.png", wide), ("002.png", tall)], [40, 20]),
        ] {
            let id = try manager.enqueue(
                sourceID: "src-1",
                volumeID: volumeID,
                editionKey: "raw",
                remoteURL: URL(string: "https://example.com/\(volumeID).cbz")!
            )
            let staged = tempDir.appendingPathComponent("\(volumeID).tmp")
            try makeValidZIP(at: staged, directories: directories, entries: entries)
            transport.emitFinished(id: id, temporaryFileURL: staged, statusCode: 200)
            await manager.waitForPendingCommits()

            let thumbnail = try #require(manager.thumbnailURL(sourceID: "src-1", volumeID: volumeID, editionKey: "raw"))
            let source = try #require(CGImageSourceCreateWithURL(thumbnail as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect([image.width, image.height] == size, "\(volumeID)")
        }
    }

    // MARK: - Test 16: Batch deleteDownloads removes CBZ + thumbnail and skips missing IDs

    @Test @MainActor func testBatchDeleteDownloadsRemovesArchivesThumbnailsAndSkipsMissingIDs() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 3
        )

        let pngData = try makePNGData(width: 1, height: 1)

        let id1 = try manager.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: URL(string: "https://example.com/1.cbz")!)
        let id2 = try manager.enqueue(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", remoteURL: URL(string: "https://example.com/2.cbz")!)
        let id3 = try manager.enqueue(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw", remoteURL: URL(string: "https://example.com/3.cbz")!)

        for (index, id) in [id1, id2, id3].enumerated() {
            let zipURL = stagingDir.appendingPathComponent("batch-\(index).tmp")
            try makeValidZIP(at: zipURL, entries: [("001.png", pngData)])
            transport.emitFinished(id: id, temporaryFileURL: zipURL, statusCode: 200)
        }
        await manager.waitForPendingCommits()

        let dest1 = manager.destinationURL(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")
        let dest2 = manager.destinationURL(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw")
        let dest3 = manager.destinationURL(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw")
        let thumb1 = DownloadManager.thumbnailURL(forArchiveURL: dest1)
        let thumb2 = DownloadManager.thumbnailURL(forArchiveURL: dest2)
        let thumb3 = DownloadManager.thumbnailURL(forArchiveURL: dest3)

        #expect(FileManager.default.fileExists(atPath: thumb1.path))
        #expect(FileManager.default.fileExists(atPath: thumb2.path))
        #expect(FileManager.default.fileExists(atPath: thumb3.path))

        // Batch-delete id1 and id2 along with a missing ID and a duplicate ID.
        try manager.deleteDownloads(ids: [id1, "src-1:does-not-exist:raw", id2, id1])

        #expect(!FileManager.default.fileExists(atPath: dest1.path))
        #expect(!FileManager.default.fileExists(atPath: thumb1.path))
        #expect(!FileManager.default.fileExists(atPath: dest2.path))
        #expect(!FileManager.default.fileExists(atPath: thumb2.path))
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == .remote)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw") == .remote)
        #expect(try downloadStore.fetchDownload(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")?.state == .remote)
        #expect(try downloadStore.fetchDownload(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw")?.state == .remote)

        // Untargeted download 3 remains intact.
        #expect(FileManager.default.fileExists(atPath: dest3.path))
        #expect(FileManager.default.fileExists(atPath: thumb3.path))
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw").isCompleted)
        #expect(manager.thumbnailURL(sourceID: "src-1", volumeID: "vol-3", editionKey: "raw") != nil)
    }

    // MARK: - Test 17: EPUB download passes ZIP verification and generates OPF cover thumbnail

    @Test @MainActor func testEPUBDownloadPassesZIPVerificationAndGeneratesOPFCoverThumbnail() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let stagingDir = tempDir.appendingPathComponent("Staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2
        )

        // Verify backward-compatible default (.cbz) and explicit .epub destination + thumbnail URLs.
        let defaultDest = manager.destinationURL(sourceID: "src-1", volumeID: "vol-1", editionKey: "novel_2.0")
        #expect(defaultDest.pathExtension == "cbz")
        let epubDestCheck = manager.destinationURL(
            sourceID: "src-1",
            volumeID: "vol-1",
            editionKey: "novel_2.0",
            mediaKind: .epub
        )
        #expect(epubDestCheck.lastPathComponent == "novel_2.0.epub")
        #expect(
            DownloadManager.thumbnailURL(forArchiveURL: epubDestCheck).lastPathComponent
                == "novel_2.0.thumb.jpg"
        )

        // 1. Download an EPUB with explicit mediaKind: .epub and an extensionless Taiyaku download URL.
        let idWithKind = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-novel",
            editionKey: "epub",
            remoteURL: URL(string: "https://example.com/api/works/vol-novel/epub/download")!,
            mediaKind: .epub
        )
        let coverPNG = try makePNGData(width: 1200, height: 800)
        let epubTemp1 = stagingDir.appendingPathComponent("novel-1.tmp")
        try makeValidEPUB(at: epubTemp1, coverImageData: coverPNG)
        transport.emitFinished(id: idWithKind, temporaryFileURL: epubTemp1, statusCode: 200)
        await manager.waitForPendingCommits()

        let expectedEPUBDest = manager.destinationURL(
            sourceID: "src-1",
            volumeID: "vol-novel",
            editionKey: "epub",
            mediaKind: .epub
        )
        #expect(expectedEPUBDest.pathExtension == "epub")
        #expect(FileManager.default.fileExists(atPath: expectedEPUBDest.path))
        #expect(ZIPVerifier.isValidZIPHeader(at: expectedEPUBDest))
        #expect(EPUBArchive.isEPUBArchive(at: expectedEPUBDest))

        let completedState = manager.state(sourceID: "src-1", volumeID: "vol-novel", editionKey: "epub")
        #expect(completedState.isCompleted)
        #expect(completedState.localPath == expectedEPUBDest.path)
        let storedRecord = try downloadStore.fetchDownload(sourceID: "src-1", volumeID: "vol-novel", editionKey: "epub")
        #expect(storedRecord?.state.localPath == "src-1/vol-novel/epub.epub")

        let thumbURL = try #require(
            manager.thumbnailURL(sourceID: "src-1", volumeID: "vol-novel", editionKey: "epub")
        )
        #expect(thumbURL.lastPathComponent == "epub.thumb.jpg")
        #expect(FileManager.default.fileExists(atPath: thumbURL.path))
        #expect(
            manager.localThumbnailURL(forVolumeID: "vol-novel", preferredEditionKey: "epub")?.standardizedFileURL
                == thumbURL.standardizedFileURL
        )

        // Verify generated thumbnail is a valid JPEG resized to <= 600px on the long edge.
        let thumbSource = try #require(CGImageSourceCreateWithURL(thumbURL as CFURL, nil))
        #expect(CGImageSourceGetType(thumbSource) as String? == UTType.jpeg.identifier)
        let thumbProps = try #require(CGImageSourceCopyPropertiesAtIndex(thumbSource, 0, nil) as? [CFString: Any])
        let thumbWidth = try #require((thumbProps[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue)
        let thumbHeight = try #require((thumbProps[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue)
        #expect(max(thumbWidth, thumbHeight) == 600)
        #expect(min(thumbWidth, thumbHeight) == 400)

        // 2. Download an EPUB WITHOUT explicit mediaKind and WITHOUT .epub URL suffix (e.g. relaunch/retry path).
        let idInferred = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-novel-inferred",
            editionKey: "book",
            remoteURL: URL(string: "https://example.com/api/works/vol-novel-inferred/book/download")!
        )
        let epubTemp2 = stagingDir.appendingPathComponent("novel-2.tmp")
        try makeValidEPUB(at: epubTemp2, coverImageData: coverPNG)
        transport.emitFinished(id: idInferred, temporaryFileURL: epubTemp2, statusCode: 200)
        await manager.waitForPendingCommits()

        let inferredDest = manager.destinationURL(
            sourceID: "src-1",
            volumeID: "vol-novel-inferred",
            editionKey: "book",
            mediaKind: .epub
        )
        #expect(FileManager.default.fileExists(atPath: inferredDest.path))
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-novel-inferred", editionKey: "book").localPath == inferredDest.path)
        #expect(manager.thumbnailURL(sourceID: "src-1", volumeID: "vol-novel-inferred", editionKey: "book") != nil)

        // 3. EPUB without a declared cover image still completes cleanly without thumbnail.
        let idNoCover = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-novel-nocover",
            editionKey: "epub",
            remoteURL: URL(string: "https://example.com/books/no-cover.epub")!,
            mediaKind: .epub
        )
        let epubTemp3 = stagingDir.appendingPathComponent("novel-3.tmp")
        try makeValidEPUB(at: epubTemp3, coverImageData: nil)
        transport.emitFinished(id: idNoCover, temporaryFileURL: epubTemp3, statusCode: 200)
        await manager.waitForPendingCommits()

        #expect(manager.state(sourceID: "src-1", volumeID: "vol-novel-nocover", editionKey: "epub").isCompleted)
        #expect(manager.thumbnailURL(sourceID: "src-1", volumeID: "vol-novel-nocover", editionKey: "epub") == nil)

        // 4. Delete removes both `.epub` file and sibling `.thumb.jpg`.
        try manager.deleteDownload(sourceID: "src-1", volumeID: "vol-novel", editionKey: "epub")
        #expect(!FileManager.default.fileExists(atPath: expectedEPUBDest.path))
        #expect(!FileManager.default.fileExists(atPath: thumbURL.path))
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-novel", editionKey: "epub") == .remote)
    }

    // MARK: - Finished downloads the database does not know about

    @Test func testReconnectionKeepsTransfersThatFinishedWhileTheAppWasAway() async throws {
        let transport = BackgroundURLSessionTransport(sessionIdentifier: "dev.taiyaku.test.\(UUID().uuidString)")
        let session = makeStubbedSession()
        defer { session.invalidateAndCancel() }
        let waiting = session.downloadTask(with: URL(string: "stub://suspended")!)
        waiting.taskDescription = "suspended"
        let running = session.downloadTask(with: URL(string: "stub://never")!)
        running.taskDescription = "running"
        running.resume()
        let finished = try await endedTask("finished", in: session)
        let failed = try await endedTask("failed", in: session)
        let dismissed = try await endedTask("dismissed", in: session)
        let delivered = try await endedTask("delivered", in: session)
        #expect(failed.error != nil)

        // Cancelling a transfer that has already finished leaves it listed without an error.
        #expect(transport.reconnect(to: [dismissed]) == ["dismissed"])
        transport.cancelDownload(id: "dismissed")
        #expect(dismissed.error == nil)
        transport.urlSession(session, downloadTask: delivered, didFinishDownloadingTo: URL(fileURLWithPath: "/nowhere/\(UUID().uuidString)"))

        let ids = transport.reconnect(to: [waiting, running, finished, failed, dismissed, delivered])
        #expect(ids == ["suspended", "running", "finished"])
    }

    @Test func testTransferWhoseFileWentToAnEarlierLaunchIsReportedAsInterrupted() async throws {
        let transport = BackgroundURLSessionTransport(sessionIdentifier: "dev.taiyaku.test.\(UUID().uuidString)")
        let outcomes = TestLockedBox<[String]>([])
        transport.setEventHandler { event in
            switch event {
            case let .failed(id, _, reason, _): outcomes.set(outcomes.get() + ["\(id): \(reason)"])
            case let .finished(id, _, _, _, _): outcomes.set(outcomes.get() + ["\(id): finished"])
            case .progress, .suspended: break
            }
        }
        let session = makeStubbedSession()
        defer { session.invalidateAndCancel() }
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }

        let lost = try await endedTask("lost", in: session)
        transport.urlSession(session, task: lost, didCompleteWithError: nil)
        #expect(outcomes.get() == ["lost: Download interrupted before completion"])

        outcomes.set([])
        let file = temp.appendingPathComponent("file.tmp")
        try Data("PK".utf8).write(to: file)
        let delivered = try await endedTask("delivered", in: session)
        transport.urlSession(session, downloadTask: delivered, didFinishDownloadingTo: file)
        transport.urlSession(session, task: delivered, didCompleteWithError: nil)
        #expect(outcomes.get() == ["delivered: finished"])

        outcomes.set([])
        let dismissed = try await endedTask("dismissed", in: session)
        #expect(transport.reconnect(to: [dismissed]) == ["dismissed"])
        transport.cancelDownload(id: "dismissed")
        transport.urlSession(session, task: dismissed, didCompleteWithError: nil)
        #expect(outcomes.get().isEmpty)
    }

    @Test(arguments: ["finished", "rejected", "failed"])
    @MainActor
    func testEndedDownloadLeavesTheQueueWhenItsRowCannotBeWritten(outcome: String) async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let db = try DatabaseManager.inMemory()
        let store = DownloadStore(database: db)
        let transport = MockDownloadTransport()
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let manager = DownloadManager(downloadStore: store, transport: transport, downloadsDirectory: downloadsDir, maxConcurrentDownloads: 1)
        let id = try manager.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: URL(string: "https://example.com/1.cbz")!)
        let nextID = try manager.enqueue(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", remoteURL: URL(string: "https://example.com/2.cbz")!)
        try setDownloadRowsWritable(false, in: db)

        let staged = tempDir.appendingPathComponent("1.tmp")
        try makeValidZIP(at: staged, entries: [("001.png", makePNGData(width: 8, height: 8))])
        switch outcome {
        case "finished": transport.emitFinished(id: id, temporaryFileURL: staged)
        case "rejected": transport.emitFinished(id: id, temporaryFileURL: staged, statusCode: 500)
        default: transport.emitFailed(id: id, reason: "offline")
        }
        await manager.waitForPendingCommits()

        let state = manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")
        switch outcome {
        case "finished": #expect(state.isCompleted)
        case "rejected": #expect(state == .failed(reason: "HTTP error 500"))
        default: #expect(state == .failed(reason: "offline"))
        }
        #expect(manager.activeIDs == [nextID])

        guard outcome == "finished" else { return }
        // The next launch finds the row still downloading and the archive already in place.
        try setDownloadRowsWritable(true, in: db)
        let relaunchTransport = MockDownloadTransport()
        let relaunched = DownloadManager(downloadStore: store, transport: relaunchTransport, downloadsDirectory: downloadsDir)
        #expect(relaunched.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw") == state)
        #expect(relaunchTransport.startedRequests.map(\.id) == [nextID])
        #expect(relaunched.activeIDs == [nextID])
        #expect(try store.fetchDownload(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")?.state.isCompleted == true)
    }

    @Test @MainActor func testInterruptedDownloadDoesNotAdoptAnOlderOrBrokenArchive() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let db = try DatabaseManager.inMemory()
        let store = DownloadStore(database: db)
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        for volumeID in ["older", "broken"] {
            let directory = downloadsDir.appendingPathComponent("src-1/\(volumeID)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try store.enqueue(sourceID: "src-1", volumeID: volumeID, editionKey: "raw", remoteURL: URL(string: "https://example.com/\(volumeID).cbz")!)
            try store.updateState(sourceID: "src-1", volumeID: volumeID, editionKey: "raw", state: .downloading(bytesReceived: 5, totalBytes: 10))
        }
        try makeValidZIP(at: downloadsDir.appendingPathComponent("src-1/older/raw.cbz"), entries: [("001.png", Data("old".utf8))])
        try Data("PK".utf8).write(to: downloadsDir.appendingPathComponent("src-1/broken/raw.cbz"))
        // A transfer that began after the archive was put there is fetching a replacement for it.
        try db.dbQueue.write { try $0.execute(sql: "UPDATE downloads SET updatedAt = updatedAt + 60 WHERE volumeID = 'older'") }

        let transport = MockDownloadTransport()
        _ = DownloadManager(downloadStore: store, transport: transport, downloadsDirectory: downloadsDir)

        #expect(Set(transport.startedRequests.map(\.id)) == ["src-1:older:raw", "src-1:broken:raw"])
    }

    @Test func testSweepRemovesStagedFilesAndNothingElse() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let volumeDir = downloadsDir.appendingPathComponent("src-1/vol-1", isDirectory: true)
        try FileManager.default.createDirectory(at: volumeDir, withIntermediateDirectories: true)
        let staged = [".\(UUID().uuidString).staging.tmp", ".\(UUID().uuidString).thumb.tmp"]
            .map { volumeDir.appendingPathComponent($0) }
        let kept = ["raw.cbz", "raw.thumb.jpg", "raw.staging.tmp", ".staging.tmp", ".not-a-uuid.thumb.tmp", ".\(UUID().uuidString).tmp"]
            .map { volumeDir.appendingPathComponent($0) }
        for file in staged + kept {
            try Data("bytes".utf8).write(to: file)
        }
        // A directory is left alone whatever its name.
        let directory = downloadsDir.appendingPathComponent("src-1/.\(UUID().uuidString).staging.tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        DownloadManager.removeStagedFiles(leftIn: downloadsDir)

        for file in staged {
            #expect(!FileManager.default.fileExists(atPath: file.path), "\(file.path)")
        }
        for file in kept + [directory] {
            #expect(FileManager.default.fileExists(atPath: file.path), "\(file.path)")
        }
    }

    /// A sweep that lists nothing before it is let go, so that a file staged meanwhile would be among those it removes.
    @Test @MainActor func testDownloadThatEndsDuringTheSweepIsStagedAfterIt() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let volumeDir = downloadsDir.appendingPathComponent("src-1/vol-1", isDirectory: true)
        try FileManager.default.createDirectory(at: volumeDir, withIntermediateDirectories: true)
        let left = volumeDir.appendingPathComponent(".\(UUID().uuidString).staging.tmp")
        try Data("left".utf8).write(to: left)
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: try DatabaseManager.inMemory()),
            transport: transport,
            downloadsDirectory: downloadsDir
        )
        let id = try manager.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: URL(string: "https://example.com/1.cbz")!)
        let archive = tempDir.appendingPathComponent("taiyaku-dl-1.tmp")
        try makeValidZIP(at: archive, entries: [("001.png", try makePNGData(width: 8, height: 8))])

        let (gate, opener) = AsyncStream<Void>.makeStream()
        manager.removeStaleStagedFiles { directory in
            for await _ in gate {}
            DownloadManager.removeStagedFiles(leftIn: directory)
        }
        transport.emitFinished(id: id, temporaryFileURL: archive)
        // Time enough for the commit to be over if it did not wait.
        try await Task.sleep(for: .milliseconds(300))
        #expect(try FileManager.default.contentsOfDirectory(atPath: volumeDir.path) == [left.lastPathComponent])
        #expect(FileManager.default.fileExists(atPath: archive.path))

        opener.finish()
        await manager.waitForPendingCommits()
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw").isCompleted)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: volumeDir.path)) == ["raw.cbz", "raw.thumb.jpg"])
    }

    @Test @MainActor func testCoverOfADownloadAdoptedDuringTheSweepIsDrawnAfterIt() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = DownloadStore(database: try DatabaseManager.inMemory())
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let archiveURL = try makeUnrecordedDownload("vol-1", in: downloadsDir, store: store, page: makePNGData(width: 8, height: 8))
        let transport = MockDownloadTransport()
        transport.setReconnectedOSActiveIDs(["src-1:vol-1:raw"])
        let manager = DownloadManager(downloadStore: store, transport: transport, downloadsDirectory: downloadsDir)

        let (gate, opener) = AsyncStream<Void>.makeStream()
        manager.removeStaleStagedFiles { _ in for await _ in gate {} }
        transport.emitFailed(id: "src-1:vol-1:raw", reason: "interrupted")
        try await Task.sleep(for: .milliseconds(300))
        let coverURL = DownloadManager.thumbnailURL(forArchiveURL: archiveURL)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw").isCompleted)
        #expect(!FileManager.default.fileExists(atPath: coverURL.path))

        opener.finish()
        await manager.waitForPendingCommits()
        #expect(FileManager.default.fileExists(atPath: coverURL.path))
    }

    /// The archive in place is completed as the manager is made, which leaves its cover to be drawn.
    @Test @MainActor func testNoSweepBeginsWhileACoverIsPending() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = DownloadStore(database: try DatabaseManager.inMemory())
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let archiveURL = try makeUnrecordedDownload("vol-1", in: downloadsDir, store: store, page: makePNGData(width: 8, height: 8))
        let left = archiveURL.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).staging.tmp")
        try Data("left".utf8).write(to: left)
        let manager = DownloadManager(downloadStore: store, transport: MockDownloadTransport(), downloadsDirectory: downloadsDir)

        let (sweeps, sweep) = AsyncStream<Void>.makeStream()
        manager.removeStaleStagedFiles { _ in
            sweep.yield()
            sweep.finish()
        }
        await manager.waitForPendingCommits()
        manager.removeStaleStagedFiles { _ in sweep.finish() }
        var begun = 0
        for await _ in sweeps { begun += 1 }

        #expect(begun == 0)
        #expect(FileManager.default.fileExists(atPath: DownloadManager.thumbnailURL(forArchiveURL: archiveURL).path))
    }

    @Test(arguments: [false, true])
    @MainActor
    func testCoverOfAnAdoptedDownloadIsWaitedForAndGoesWithIt(deleted: Bool) async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = DownloadStore(database: try DatabaseManager.inMemory())
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let page = try await Task.detached { try makePNGData(width: 4000, height: 4000) }.value
        let archiveURL = try makeUnrecordedDownload("vol-1", in: downloadsDir, store: store, page: page)

        let manager = DownloadManager(downloadStore: store, transport: MockDownloadTransport(), downloadsDirectory: downloadsDir)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw").isCompleted)
        if deleted {
            // Long enough for the page to be read, too short for it to be drawn.
            try await Task.sleep(for: .milliseconds(30))
            try manager.deleteDownload(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")
        }
        await manager.waitForPendingCommits()

        let coverURL = DownloadManager.thumbnailURL(forArchiveURL: archiveURL)
        #expect(FileManager.default.fileExists(atPath: coverURL.path) == !deleted)
        #expect(FileManager.default.fileExists(atPath: archiveURL.path) == !deleted)
    }

    @Test(arguments: [true, false])
    @MainActor
    func testReconnectedTransferThatFailsIsCompletedOnlyByAnArchiveInPlace(inPlace: Bool) async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = DownloadStore(database: try DatabaseManager.inMemory())
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let archiveURL = try makeUnrecordedDownload("vol-1", in: downloadsDir, store: store, page: makePNGData(width: 8, height: 8))
        if !inPlace {
            try FileManager.default.removeItem(at: archiveURL)
        }
        let transport = MockDownloadTransport()
        transport.setReconnectedOSActiveIDs(["src-1:vol-1:raw"])
        let manager = DownloadManager(downloadStore: store, transport: transport, downloadsDirectory: downloadsDir)
        #expect(manager.activeIDs == ["src-1:vol-1:raw"])

        transport.emitFailed(id: "src-1:vol-1:raw", reason: "interrupted")
        await manager.waitForPendingCommits()

        let state = manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")
        #expect(inPlace ? state.localPath == archiveURL.path : state == .failed(reason: "interrupted"))
        #expect(manager.activeIDs.isEmpty)
        #expect(transport.startedRequests.isEmpty)
    }

    // MARK: - Stored paths

    @Test(arguments: ["../victim.cbz", "src-1/../../victim.cbz", "/outside/victim.cbz", "src-1/vol-2/raw.cbz", "src-1", "."])
    @MainActor
    func testStoredPathIsFollowedOnlyToTheDownloadsOwnArchive(storedPath: String) throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let db = try DatabaseManager.inMemory()
        let store = DownloadStore(database: db)
        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let archives = ["vol-1", "vol-2"].map { downloadsDir.appendingPathComponent("src-1/\($0)/raw.cbz") }
        let victims = ["victim.cbz", "outside/victim.cbz"].map { tempDir.appendingPathComponent($0) }
        for file in archives + victims {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try makeValidZIP(at: file, entries: [("001.png", Data("page".utf8))])
        }
        for (volumeID, archive) in zip(["vol-1", "vol-2"], archives) {
            try store.updateState(sourceID: "src-1", volumeID: volumeID, editionKey: "raw", state: .completed(localPath: archive.path, byteSize: 1))
        }
        let stored = storedPath.hasPrefix("/") ? tempDir.path + storedPath : storedPath
        try db.dbQueue.write { try $0.execute(sql: "UPDATE downloads SET localPath = ? WHERE volumeID = 'vol-1'", arguments: [stored]) }

        let manager = DownloadManager(downloadStore: store, transport: MockDownloadTransport(), downloadsDirectory: downloadsDir)
        #expect(manager.state(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw").localPath == archives[0].path)
        #expect(try store.fetchDownload(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")?.state.localPath == stored)

        try manager.deleteDownload(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")
        #expect(!FileManager.default.fileExists(atPath: archives[0].path))
        for file in victims + [archives[1]] {
            #expect(FileManager.default.fileExists(atPath: file.path), "\(file.path)")
        }
    }

    // MARK: - Changing a source

    private static let oldRequest = URL(string: "https://example.com/1.cbz")!

    @Test("A change of a source is saved once every transfer of it has stopped, also one started meanwhile")
    @MainActor func testChangeIsSavedAfterTheTransfersHaveStopped() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: try DatabaseManager.inMemory()),
            transport: transport,
            downloadsDirectory: tempDir,
            maxConcurrentDownloads: 3
        )
        let first = try manager.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: Self.oldRequest)
        let other = try manager.enqueue(sourceID: "src-2", volumeID: "vol-1", editionKey: "raw", remoteURL: Self.oldRequest)
        transport.setPauseResumeData(Data("half".utf8), for: first)
        transport.holdPauses()

        var isSaved = false
        let change = Task { try await manager.changeSource("src-1", movesAddress: false) { isSaved = true } }
        try await waitUntil { transport.pausedIDs == [first] }
        let second = try manager.enqueue(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", remoteURL: Self.oldRequest)
        #expect(transport.activeIDs == [other, second])
        transport.endPausedTransfers()
        try await waitUntil { transport.pausedIDs == [first, second] }
        #expect(!isSaved)
        transport.endPausedTransfers()
        try await change.value

        #expect(isSaved)
        #expect(transport.pausedIDs == [first, second])
        #expect(transport.activeIDs == [first, other, second])
        #expect(transport.startedRequests.last { $0.id == first }?.resumeData == Data("half".utf8))
        #expect(transport.startedRequests.filter { $0.id == other }.count == 1)
    }

    @Test("A download that is paused or deleted while its source changes stays so", arguments: [true, false])
    @MainActor func testChangeLeavesWhatThePersonDidMeanwhile(movesAddress: Bool) async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: try DatabaseManager.inMemory()),
            transport: transport,
            downloadsDirectory: tempDir
        )
        let paused = try manager.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: Self.oldRequest)
        let deleted = try manager.enqueue(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", remoteURL: Self.oldRequest)
        transport.holdPauses()
        let change = Task { try await manager.changeSource("src-1", movesAddress: movesAddress) {} }
        try await waitUntil { Set(transport.pausedIDs) == [paused, deleted] }
        try manager.pause(id: paused)
        try manager.deleteDownload(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw")
        transport.endPausedTransfers()
        try await change.value

        #expect(manager.record(for: paused)?.state == .paused)
        #expect(manager.record(for: deleted)?.state == .remote)
        #expect(transport.startedRequests.count == 2)
    }

    @Test("When a source moves, its waiting downloads are paused too, and those of other sources go on")
    @MainActor func testMovePausesWaitingDownloads() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: try DatabaseManager.inMemory()),
            transport: transport,
            downloadsDirectory: tempDir,
            maxConcurrentDownloads: 1
        )
        let running = try manager.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: Self.oldRequest)
        let waiting = try manager.enqueue(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", remoteURL: Self.oldRequest)
        let other = try manager.enqueue(sourceID: "src-2", volumeID: "vol-1", editionKey: "raw", remoteURL: Self.oldRequest)
        try await manager.changeSource("src-1", movesAddress: true) {}

        #expect(manager.record(for: running)?.state == .paused)
        #expect(manager.record(for: waiting)?.state == .paused)
        #expect(manager.queuedIDs.isEmpty)
        #expect(transport.startedRequests.map(\.id) == [running, other])
    }

    @Test("A change finds the transfers that an earlier launch left running", arguments: [true, false])
    @MainActor func testChangeStopsTransfersFromAnEarlierLaunch(movesAddress: Bool) async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = DownloadStore(database: try DatabaseManager.inMemory())
        for (volumeID, state) in [("vol-1", DownloadState.downloading(bytesReceived: 5, totalBytes: 10)), ("vol-2", .paused)] {
            try store.enqueue(sourceID: "src-1", volumeID: volumeID, editionKey: "raw", remoteURL: Self.oldRequest)
            try store.updateState(sourceID: "src-1", volumeID: volumeID, editionKey: "raw", state: state)
        }
        let running = DownloadManager.downloadID(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw")
        let paused = DownloadManager.downloadID(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw")
        let transport = MockDownloadTransport()
        // Paused before the app had taken it up, so the system never heard of it.
        transport.setReconnectedOSActiveIDs([running, paused])
        let manager = DownloadManager(downloadStore: store, transport: transport, downloadsDirectory: tempDir)

        try await manager.changeSource("src-1", movesAddress: movesAddress) {
            #expect(transport.activeIDs.isEmpty)
        }

        #expect(Set(transport.pausedIDs) == [running, paused])
        #expect(manager.record(for: paused)?.state == .paused)
        #expect(transport.startedRequests.map(\.id) == (movesAddress ? [] : [running]))
        #expect((manager.record(for: running)?.state == .paused) == movesAddress)
    }

    @Test("A file that has arrived is kept when its source changes", arguments: [true, false])
    @MainActor func testChangeKeepsAFileThatHasArrived(movesAddress: Bool) async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: try DatabaseManager.inMemory()),
            transport: transport,
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true)
        )
        let id = try manager.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: Self.oldRequest)
        let file = tempDir.appendingPathComponent("arrived.tmp")
        try makeValidZIP(at: file, entries: [("001.png", try makePNGData(width: 1, height: 1))])
        transport.emitFinished(id: id, temporaryFileURL: file)
        try await manager.changeSource("src-1", movesAddress: movesAddress) {}
        await manager.waitForPendingCommits()

        #expect(manager.record(for: id)?.state.isCompleted == true)
        #expect(transport.startedRequests.count == 1)
    }

    @Test("A download asked for at another address does not go on from the file at the one before")
    @MainActor func testNewAddressDropsResumeData() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: try DatabaseManager.inMemory()),
            transport: transport,
            downloadsDirectory: tempDir,
            maxConcurrentDownloads: 1
        )
        let id = try manager.enqueue(sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: Self.oldRequest)
        transport.setPauseResumeData(Data("half".utf8), for: id)
        try manager.pause(id: id)
        let other = try manager.enqueue(sourceID: "src-1", volumeID: "vol-2", editionKey: "raw", remoteURL: Self.oldRequest)
        try manager.resume(id: id)
        let moved = URL(string: "https://example.com/moved/1.cbz")!
        let series = DirectionContext(target: .series(5), libraries: [.library(1)])
        _ = try manager.enqueue(
            sourceID: "src-1", volumeID: "vol-1", editionKey: "raw", remoteURL: moved, directionContext: series
        )
        try manager.pause(id: other)

        #expect(transport.startedRequests.last?.remoteURL == moved)
        #expect(transport.startedRequests.last?.resumeData == nil)
        #expect(manager.record(for: id)?.directionContext == series)
    }

    @Test("A download still knows its series when its source has changed", arguments: [true, false])
    @MainActor func testChangeKeepsTheSeriesOfADownload(movesAddress: Bool) async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = DownloadStore(database: try DatabaseManager.inMemory())
        let manager = DownloadManager(
            downloadStore: store,
            transport: MockDownloadTransport(),
            downloadsDirectory: tempDir,
            maxConcurrentDownloads: 1
        )
        let contexts = [5, 6].map { DirectionContext(target: .series($0), libraries: [.library(1)]) }
        let ids = try zip(["running", "waiting"], contexts).map { volumeID, context in
            try manager.enqueue(
                sourceID: "src-1", volumeID: volumeID, editionKey: "raw", remoteURL: Self.oldRequest, directionContext: context
            )
        }
        try await manager.changeSource("src-1", movesAddress: movesAddress) {}

        #expect(ids.map { manager.record(for: $0)?.directionContext } == contexts)
        let stored = try store.fetchAll()
        #expect(ids.map { id in stored.first { $0.id == id }?.directionContext } == contexts)
    }

    // MARK: - Helpers

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1500 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition())
    }

    private func setDownloadRowsWritable(_ writable: Bool, in db: DatabaseManager) throws {
        try db.dbQueue.write { db in
            try db.execute(sql: writable
                ? "DROP TRIGGER disk_full"
                : "CREATE TRIGGER disk_full BEFORE UPDATE ON downloads BEGIN SELECT RAISE(ABORT, 'disk full'); END")
        }
    }

    /// An archive that was put in place by a transfer whose row was never updated.
    private func makeUnrecordedDownload(_ volumeID: String, in downloadsDir: URL, store: DownloadStore, page: Data) throws -> URL {
        let archiveURL = downloadsDir.appendingPathComponent("src-1/\(volumeID)/raw.cbz")
        try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try store.enqueue(sourceID: "src-1", volumeID: volumeID, editionKey: "raw", remoteURL: URL(string: "https://example.com/\(volumeID).cbz")!)
        try store.updateState(sourceID: "src-1", volumeID: volumeID, editionKey: "raw", state: .downloading(bytesReceived: 5, totalBytes: 10))
        try makeValidZIP(at: archiveURL, entries: [("001.png", page)])
        return archiveURL
    }

    private func makeStubbedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubbedTransferProtocol.self]
        return URLSession(configuration: configuration)
    }

    /// A download task that has ended, as a background session lists one whose end it has yet to report.
    private func endedTask(_ id: String, in session: URLSession) async throws -> URLSessionDownloadTask {
        let box = TestLockedBox<URLSessionDownloadTask?>(nil)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let task = session.downloadTask(with: URL(string: "stub://\(id)")!) { _, _, _ in continuation.resume() }
            task.taskDescription = id
            box.set(task)
            task.resume()
        }
        let task = try #require(box.get())
        while task.state != .completed {
            try await Task.sleep(for: .milliseconds(5))
        }
        return task
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-download-engine-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePNGData(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            throw NSError(domain: "DownloadEngineTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGContext"])
        }
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = context.makeImage() else {
            throw NSError(domain: "DownloadEngineTests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGImage"])
        }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "DownloadEngineTests", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "DownloadEngineTests", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
        }
        return mutableData as Data
    }

    private func makeValidZIP(at url: URL, directories: [String] = [], entries: [(String, Data)]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for path in directories {
            try archive.addEntry(with: path, type: .directory, uncompressedSize: Int64(0), provider: { _, _ in Data() })
        }
        for (path, data) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                provider: { position, size in
                    let start = Int(position)
                    let end = start + size
                    return data.subdata(in: start..<end)
                }
            )
        }
    }

    private func makeValidEPUB(at url: URL, coverImageData: Data?) throws {
        let coverManifest = coverImageData == nil
            ? ""
            : #"<item id="cover-img" href="Images/cover.png" media-type="image/png" properties="cover-image"/>"#
        var entries: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """.utf8)),
            ("OEBPS/content.opf", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>Test Light Novel</dc:title>
                <dc:language>ja</dc:language>
                <dc:identifier id="uid">urn:uuid:novel-1</dc:identifier>
              </metadata>
              <manifest>
                \(coverManifest)
                <item id="ch1" href="Text/chapter1.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine>
                <itemref idref="ch1"/>
              </spine>
            </package>
            """.utf8)),
            ("OEBPS/Text/chapter1.xhtml", Data("<html><body><p>Chapter 1</p></body></html>".utf8)),
        ]
        if let coverImageData {
            entries.append(("OEBPS/Images/cover.png", coverImageData))
        }
        try makeValidZIP(at: url, entries: entries)
    }

    // MARK: - O921: HTML error classification, background wakeup chaining, and cookie-download expiration resume

    @Test("HTML sign-in pages surface as web-page errors while non-HTML corruption stays ZIP failure and mislabelled ZIP succeeds")
    @MainActor
    func testHTMLSignInPageSurfacesAsWebPageInsteadOfZIPVerificationError() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try DatabaseManager.inMemory()
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: transport,
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true),
            maxConcurrentDownloads: 4
        )

        // 1. text/html MIME type with non-ZIP body -> web page error.
        let htmlByMime = tempDir.appendingPathComponent("signin-mime.tmp")
        try Data("Sign in required".utf8).write(to: htmlByMime)
        let id1 = try manager.enqueue(
            sourceID: "src", volumeID: "v1", editionKey: "raw",
            remoteURL: URL(string: "https://example.com/v1.cbz")!
        )
        transport.emitFinished(id: id1, temporaryFileURL: htmlByMime, statusCode: 200, mimeType: "text/html")

        // 2. HTML body sniffed even when MIME type is application/octet-stream -> web page error.
        let htmlByBody = tempDir.appendingPathComponent("signin-body.tmp")
        try Data("  \n<!DOCTYPE html><html><body>Login</body></html>".utf8).write(to: htmlByBody)
        let id2 = try manager.enqueue(
            sourceID: "src", volumeID: "v2", editionKey: "raw",
            remoteURL: URL(string: "https://example.com/v2.cbz")!
        )
        transport.emitFinished(id: id2, temporaryFileURL: htmlByBody, statusCode: 200, mimeType: "application/octet-stream")

        // 3. Non-HTML corrupt bytes -> ZIP verification failure.
        let corrupt = tempDir.appendingPathComponent("corrupt.tmp")
        try Data("not-a-zip-or-html".utf8).write(to: corrupt)
        let id3 = try manager.enqueue(
            sourceID: "src", volumeID: "v3", editionKey: "raw",
            remoteURL: URL(string: "https://example.com/v3.cbz")!
        )
        transport.emitFinished(id: id3, temporaryFileURL: corrupt, statusCode: 200, mimeType: "application/octet-stream")

        // 4. Mislabelled valid ZIP served as text/html -> succeeds.
        let validZIP = tempDir.appendingPathComponent("mislabelled.tmp")
        try makeValidZIP(at: validZIP, entries: [("001.png", Data("page".utf8))])
        let id4 = try manager.enqueue(
            sourceID: "src", volumeID: "v4", editionKey: "raw",
            remoteURL: URL(string: "https://example.com/v4.cbz")!
        )
        transport.emitFinished(id: id4, temporaryFileURL: validZIP, statusCode: 200, mimeType: "text/html")

        await manager.waitForPendingCommits()

        #expect(manager.downloads[id1]?.state == .failed(reason: DownloadManager.webPageInsteadOfFileReason))
        #expect(manager.downloads[id2]?.state == .failed(reason: DownloadManager.webPageInsteadOfFileReason))
        #expect(manager.downloads[id3]?.state == .failed(reason: "Downloaded file failed ZIP archive verification"))
        #expect(manager.downloads[id4]?.state.isCompleted == true)
    }

    @Test("Background wakeup starts the next queued background download before backgroundCompletionHandler fires")
    @MainActor
    func testBackgroundWakeupStartsNextQueuedDownloadBeforeCompletionHandlerFires() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bgConfig = URLSessionConfiguration.ephemeral
        bgConfig.protocolClasses = [StubbedTransferProtocol.self]

        let id1 = DownloadManager.downloadID(sourceID: "src", volumeID: "v1", editionKey: "raw")
        let id2 = DownloadManager.downloadID(sourceID: "src", volumeID: "v2", editionKey: "raw")

        let db = try DatabaseManager.inMemory()
        let dlStore = DownloadStore(database: db)
        try dlStore.enqueue(
            sourceID: "src", volumeID: "v1", editionKey: "raw",
            remoteURL: URL(string: "stub://never/v1.cbz")!
        )
        try dlStore.updateState(
            sourceID: "src", volumeID: "v1", editionKey: "raw",
            state: .downloading(bytesReceived: 10, totalBytes: 100)
        )
        try dlStore.enqueue(
            sourceID: "src", volumeID: "v2", editionKey: "raw",
            remoteURL: URL(string: "stub://never/v2.cbz")!
        )

        let bgTransport = BackgroundURLSessionTransport(
            sessionIdentifier: "dev.taiyaku.test.wakeup.\(UUID().uuidString)",
            stagingDirectory: tempDir.appendingPathComponent("StageWakeup", isDirectory: true),
            configurationOverride: bgConfig
        )
        defer { bgTransport.invalidateAndCancel() }

        let manager = DownloadManager(
            downloadStore: dlStore,
            transport: bgTransport,
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true),
            maxConcurrentDownloads: 1
        )

        let zip1 = tempDir.appendingPathComponent("v1-finished.cbz")
        try makeValidZIP(at: zip1, entries: [("001.png", Data("page-1".utf8))])

        let session = makeStubbedSession()
        defer { session.invalidateAndCancel() }
        let task1 = session.downloadTask(with: URL(string: "stub://never/v1.cbz")!)
        task1.taskDescription = id1

        let wakeupSnapshot = TestLockedBox<(id1Completed: Bool, id2Started: Bool)?>(nil)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            bgTransport.handleEventsForBackgroundURLSession {
                Task { @MainActor in
                    let isOneDone = manager.downloads[id1]?.state.isCompleted == true
                    let isTwoStarted: Bool
                    if case .downloading? = manager.downloads[id2]?.state {
                        isTwoStarted = manager.activeIDs == [id2]
                    } else {
                        isTwoStarted = false
                    }
                    wakeupSnapshot.set((isOneDone, isTwoStarted))
                    continuation.resume()
                }
            }
            bgTransport.urlSession(session, downloadTask: task1, didFinishDownloadingTo: zip1)
            bgTransport.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        }

        let observed = try #require(wakeupSnapshot.get())
        #expect(observed.id1Completed == true)
        #expect(observed.id2Started == true)
    }

    @Test("Suspended foreground cookie download preserves resumeData, stays queued in background, and auto-resumes on foreground")
    @MainActor
    func testSuspendedForegroundDownloadPreservesResumeDataAndAutoResumesOnForeground() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try DatabaseManager.inMemory()
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: transport,
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true),
            maxConcurrentDownloads: 1
        )

        let id = try manager.enqueue(
            sourceID: "src",
            volumeID: "v1",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/v1.cbz")!,
            authHeader: SourceAuthorization(headerValue: nil, sourceURL: URL(string: "https://example.com")!, keepsCookies: true)
        )
        #expect(transport.startedRequests.count == 1)
        #expect(transport.startedRequests[0].resumeData == nil)

        let savedResumeData = Data("opaque-resume-token".utf8)
        transport.emitSuspended(id: id, resumeData: savedResumeData)

        // Must stay queued (not failed) and must NOT restart while still backgrounded.
        #expect(manager.downloads[id]?.state == .queued)
        #expect(manager.activeIDs.isEmpty)
        manager.drainQueue()
        #expect(transport.startedRequests.count == 1)

        // Returning to foreground resumes automatically with the preserved resumeData.
        manager.handleWillEnterForeground()
        #expect(transport.startedRequests.count == 2)
        #expect(transport.startedRequests[1].resumeData == savedResumeData)
        if case .downloading? = manager.downloads[id]?.state {
            // Expected.
        } else {
            Issue.record("Expected downloading state after foreground resume, got \(String(describing: manager.downloads[id]?.state))")
        }
    }

    @Test("Cookie-gated foreground download acquires background task, yields resumeData on expiration, and resumes with Range and cookie", .needsLoopback)
    @MainActor
    func testCookieGatedForegroundDownloadExpirationProducesResumeDataAndResumesWithRangeAndCookie() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let zipURL = tempDir.appendingPathComponent("source.cbz")
        try makeValidZIP(at: zipURL, entries: [("001.png", Data(repeating: 0x41, count: 65_536))])
        let fullArchive = try Data(contentsOf: zipURL)
        let splitPoint = fullArchive.count / 2

        let server = try ResumableCookieGateServer(archive: fullArchive, pauseAtByte: splitPoint)
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let bookURL = baseURL.appendingPathComponent("book.cbz")
        let auth = try #require(SourceAuthorization(headerValue: nil, sourceURL: baseURL, keepsCookies: true))

        // Warm the in-memory session pool with the gate cookie so the download routes to the foreground session.
        let pool = AuthenticatedSessionPool()
        let (_, warmResponse) = try await pool.data(
            for: URLRequest(url: baseURL.appendingPathComponent("ping"), authorization: auth),
            authHeader: auth
        )
        #expect((warmResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(pool.hasCookies(for: bookURL, authHeader: auth))

        let bgController = FakeBackgroundTaskController()
        let transport = BackgroundURLSessionTransport(
            sessionIdentifier: "dev.taiyaku.test.cookie-expire.\(UUID().uuidString)",
            stagingDirectory: tempDir.appendingPathComponent("Stage", isDirectory: true),
            configurationOverride: .ephemeral,
            sessions: pool,
            backgroundTaskController: bgController
        )
        defer { transport.invalidateAndCancel() }

        let db = try DatabaseManager.inMemory()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: transport,
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true),
            maxConcurrentDownloads: 1
        )

        let id = try manager.enqueue(
            sourceID: "src",
            volumeID: "v1",
            editionKey: "raw",
            remoteURL: bookURL,
            authHeader: auth
        )

        // Wait until the first half of the file has been written to the client and the server is holding mid-stream.
        for _ in 0..<250 {
            if server.isHoldingFirstTransfer && manager.liveProgress(for: id).bytesReceived > 0 {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(bgController.beganNames == ["taiyaku.cookie-download"])
        #expect(bgController.endedTokens.isEmpty)

        // Simulate iOS reclaiming background execution time.
        bgController.fireLatestExpiration()
        server.releaseHold()

        for _ in 0..<250 where manager.downloads[id]?.state != .queued || bgController.endedTokens.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.downloads[id]?.state == .queued)
        #expect(bgController.endedTokens.count == 1)

        // Return to foreground: download auto-resumes with Range + Cookie and completes.
        server.sendFullResponses = true
        manager.handleWillEnterForeground()

        for _ in 0..<250 where manager.downloads[id]?.state.isCompleted != true {
            if case .failed(let reason)? = manager.downloads[id]?.state {
                Issue.record("Unexpected download failure: \(reason)")
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.downloads[id]?.state.isCompleted == true)
        #expect(bgController.endedTokens.count == 2)

        let bookRequests = server.requests.filter { $0.path == "/book.cbz" }
        #expect(bookRequests.count == 2)
        #expect(bookRequests.allSatisfy { $0.cookie?.contains("GATE=open") == true })
        #expect(bookRequests.last?.rangeHeader?.hasPrefix("bytes=") == true)
        let savedPath = try #require(manager.downloads[id]?.state.localPath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: savedPath)) == fullArchive)
    }

    @Test("Stale background-task expiration is ignored after a newer foreground download acquires a token, and immediate expiration ends its token", .needsLoopback)
    @MainActor
    func testStaleBackgroundTaskExpirationIgnoredAfterNewerTaskAcquires() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let zipURL = tempDir.appendingPathComponent("source.cbz")
        try makeValidZIP(at: zipURL, entries: [("001.png", Data(repeating: 0x42, count: 32_768))])
        let fullArchive = try Data(contentsOf: zipURL)

        let server = try ResumableCookieGateServer(archive: fullArchive, pauseAtByte: fullArchive.count / 2)
        defer { server.stop() }
        server.sendFullResponses = true

        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let auth = try #require(SourceAuthorization(headerValue: nil, sourceURL: baseURL, keepsCookies: true))
        let pool = AuthenticatedSessionPool()
        _ = try await pool.data(for: URLRequest(url: baseURL.appendingPathComponent("ping"), authorization: auth), authHeader: auth)

        let bgController = FakeBackgroundTaskController()
        let transport = BackgroundURLSessionTransport(
            sessionIdentifier: "dev.taiyaku.test.stale-exp.\(UUID().uuidString)",
            stagingDirectory: tempDir.appendingPathComponent("Stage", isDirectory: true),
            configurationOverride: .ephemeral,
            sessions: pool,
            backgroundTaskController: bgController
        )
        defer { transport.invalidateAndCancel() }

        let db = try DatabaseManager.inMemory()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: transport,
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true),
            maxConcurrentDownloads: 1
        )

        // Download 1 completes and releases token 1 (expiration handler index 0).
        let id1 = try manager.enqueue(
            sourceID: "src", volumeID: "v1", editionKey: "raw",
            remoteURL: baseURL.appendingPathComponent("book1.cbz"),
            authHeader: auth
        )
        for _ in 0..<250 where manager.downloads[id1]?.state.isCompleted != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.downloads[id1]?.state.isCompleted == true)
        #expect(bgController.endedTokens.count == 1)

        // Download 2 pauses mid-stream holding token 2.
        server.sendFullResponses = false
        let id2 = try manager.enqueue(
            sourceID: "src", volumeID: "v2", editionKey: "raw",
            remoteURL: baseURL.appendingPathComponent("book2.cbz"),
            authHeader: auth
        )
        for _ in 0..<250 where !server.isHoldingFirstTransfer || bgController.beganNames.count < 2 {
            try await Task.sleep(for: .milliseconds(20))
        }

        // Firing stale expiration handler from token 1 must NOT suspend download 2 or end token 2.
        bgController.fireExpiration(at: 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(bgController.endedTokens.count == 1)
        if case .downloading? = manager.downloads[id2]?.state {
            // Expected: still downloading.
        } else {
            Issue.record("Stale expiration disrupted active download 2: \(String(describing: manager.downloads[id2]?.state))")
        }

        server.releaseHold()
        for _ in 0..<250 where manager.downloads[id2]?.state.isCompleted != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.downloads[id2]?.state.isCompleted == true)
        #expect(bgController.endedTokens.count == 2)

        // Part B: synchronous expiration firing inside beginBackgroundTask immediately ends token and suspends task.
        server.sendFullResponses = false
        bgController.expireSynchronouslyOnNextBegin = true
        let id3 = try manager.enqueue(
            sourceID: "src", volumeID: "v3", editionKey: "raw",
            remoteURL: baseURL.appendingPathComponent("book3.cbz"),
            authHeader: auth
        )
        for _ in 0..<250 where manager.downloads[id3]?.state != .queued || bgController.endedTokens.count < 3 {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(manager.downloads[id3]?.state == .queued)
        #expect(bgController.endedTokens.count == 3)
        server.releaseHold()
    }

    @Test("Benign Set-Cookie with mid-stream network drop fails on background path without triggering foreground cookie fallback", .needsLoopback)
    @MainActor
    func testBenignSetCookieWithMidStreamNetworkDropDoesNotTriggerForegroundFallback() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = try MidStreamDropWithCookieServer()
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let bookURL = baseURL.appendingPathComponent("book.cbz")
        let auth = try #require(SourceAuthorization(headerValue: nil, sourceURL: baseURL, keepsCookies: true))
        let pool = AuthenticatedSessionPool()
        let bgController = FakeBackgroundTaskController()

        let transport = BackgroundURLSessionTransport(
            sessionIdentifier: "dev.taiyaku.test.midstream-drop.\(UUID().uuidString)",
            stagingDirectory: tempDir.appendingPathComponent("Stage", isDirectory: true),
            configurationOverride: .ephemeral,
            sessions: pool,
            backgroundTaskController: bgController
        )
        defer { transport.invalidateAndCancel() }

        let db = try DatabaseManager.inMemory()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: transport,
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true),
            maxConcurrentDownloads: 1
        )

        let id = try manager.enqueue(
            sourceID: "src", volumeID: "v1", editionKey: "raw",
            remoteURL: bookURL,
            authHeader: auth
        )

        for _ in 0..<250 {
            if case .failed? = manager.downloads[id]?.state { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .failed? = manager.downloads[id]?.state else {
            Issue.record("Expected download to fail after mid-stream drop, got \(String(describing: manager.downloads[id]?.state))")
            return
        }
        #expect(server.requestCount == 1)
        #expect(!pool.hasCookies(for: bookURL, authHeader: auth))
        #expect(bgController.beganNames.isEmpty)
    }

    @Test("continuedTask rejects cookie-flag mismatch and leavePaused drops stale resumeData on source address move", .needsLoopback)
    @MainActor
    func testContinuedTaskRejectsCookieFlagMismatchAndLeavePausedDropsResumeData() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Part A: produce real resumeData from a cookie-enabled request and verify continuedTask rejects cookie-less request.
        let zipURL = tempDir.appendingPathComponent("source.cbz")
        try makeValidZIP(at: zipURL, entries: [("001.png", Data(repeating: 0x43, count: 65_536))])
        let fullArchive = try Data(contentsOf: zipURL)
        let server = try ResumableCookieGateServer(archive: fullArchive, pauseAtByte: fullArchive.count / 2)
        defer { server.stop() }

        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let bookURL = baseURL.appendingPathComponent("book.cbz")
        let auth = try #require(SourceAuthorization(headerValue: nil, sourceURL: baseURL, keepsCookies: true))
        let pool = AuthenticatedSessionPool()
        _ = try await pool.data(for: URLRequest(url: baseURL.appendingPathComponent("ping"), authorization: auth), authHeader: auth)

        let session = pool.session(for: auth)
        let cookieRequest = URLRequest(url: bookURL, authorization: auth)
        #expect(cookieRequest.httpShouldHandleCookies == true)
        let task = session.downloadTask(with: cookieRequest)
        task.resume()
        for _ in 0..<250 where !server.isHoldingFirstTransfer || task.countOfBytesReceived == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        let resumeData: Data? = await withCheckedContinuation { continuation in
            task.cancel(byProducingResumeData: { continuation.resume(returning: $0) })
        }
        server.releaseHold()
        let realResumeData = try #require(resumeData)

        let dlRequest = DownloadRequest(id: "src:v1:raw", remoteURL: bookURL, authHeader: auth, resumeData: realResumeData)
        var cookieLessRequest = cookieRequest
        cookieLessRequest.httpShouldHandleCookies = false
        let mismatched = BackgroundURLSessionTransport.continuedTask(for: dlRequest, sending: cookieLessRequest, in: session)
        #expect(mismatched == nil)

        let matched = BackgroundURLSessionTransport.continuedTask(for: dlRequest, sending: cookieRequest, in: session)
        #expect(matched != nil)
        matched?.cancel()

        // Part B: changeSource(movesAddress: true) calls leavePaused and drops stale resumeData before a later resume.
        let db = try DatabaseManager.inMemory()
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: transport,
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true),
            maxConcurrentDownloads: 1
        )
        let id = try manager.enqueue(
            sourceID: "src", volumeID: "v1", editionKey: "raw",
            remoteURL: URL(string: "https://old.example/book.cbz")!
        )
        transport.emitSuspended(id: id, resumeData: Data("stale-resume".utf8))
        #expect(manager.downloads[id]?.state == .queued)

        _ = try await manager.changeSource("src", movesAddress: true) {}
        #expect(manager.downloads[id]?.state == .paused)

        try manager.resume(id: id)
        #expect(transport.startedRequests.count == 2)
        #expect(transport.startedRequests[1].resumeData == nil)
    }

    @Test("Late .suspended arriving after handleWillEnterForeground auto-resumes immediately, while a later background cycle parks again")
    @MainActor
    func testLateSuspendedEventAfterWillEnterForegroundAutoResumesImmediately() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try DatabaseManager.inMemory()
        let transport = MockDownloadTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: transport,
            downloadsDirectory: tempDir.appendingPathComponent("Downloads", isDirectory: true),
            maxConcurrentDownloads: 1
        )

        let id = try manager.enqueue(
            sourceID: "src", volumeID: "v1", editionKey: "raw",
            remoteURL: URL(string: "https://example.com/v1.cbz")!
        )
        #expect(transport.startedRequests.count == 1)

        // Foreground returns BEFORE async cancel(byProducingResumeData:) delivers `.suspended`.
        manager.handleWillEnterForeground()
        let lateResumeData = Data("late-resume-data".utf8)
        transport.emitSuspended(id: id, resumeData: lateResumeData)

        // Must immediately restart with preserved resumeData instead of remaining stranded in `.queued`.
        #expect(transport.startedRequests.count == 2)
        #expect(transport.startedRequests[1].resumeData == lateResumeData)
        if case .downloading? = manager.downloads[id]?.state {
            // Expected.
        } else {
            Issue.record("Expected immediate resume to .downloading, got \(String(describing: manager.downloads[id]?.state))")
        }

        // Entering background clears the pending-resume marker so a subsequent expiration parks until foreground.
        manager.handleWillEnterForeground()
        manager.handleDidEnterBackground()
        let laterResumeData = Data("later-resume-data".utf8)
        transport.emitSuspended(id: id, resumeData: laterResumeData)
        #expect(manager.downloads[id]?.state == .queued)
        #expect(transport.startedRequests.count == 2)

        manager.handleWillEnterForeground()
        #expect(transport.startedRequests.count == 3)
        #expect(transport.startedRequests[2].resumeData == laterResumeData)
    }
}

private final class FakeBackgroundTaskController: BackgroundTaskControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var nextRawValue: UInt64 = 1
    private var _beganNames: [String] = []
    private var _endedTokens: [BackgroundTaskToken] = []
    private var expirations: [@Sendable () -> Void] = []
    private var _expireSynchronouslyOnNextBegin = false

    var beganNames: [String] { lock.withLock { _beganNames } }
    var endedTokens: [BackgroundTaskToken] { lock.withLock { _endedTokens } }
    var expireSynchronouslyOnNextBegin: Bool {
        get { lock.withLock { _expireSynchronouslyOnNextBegin } }
        set { lock.withLock { _expireSynchronouslyOnNextBegin = newValue } }
    }

    func beginBackgroundTask(
        named name: String,
        expirationHandler: @escaping @Sendable () -> Void
    ) -> BackgroundTaskToken? {
        let (token, shouldExpireNow): (BackgroundTaskToken, Bool) = lock.withLock {
            let token = BackgroundTaskToken(rawValue: nextRawValue)
            nextRawValue &+= 1
            _beganNames.append(name)
            expirations.append(expirationHandler)
            let expireNow = _expireSynchronouslyOnNextBegin
            _expireSynchronouslyOnNextBegin = false
            return (token, expireNow)
        }
        if shouldExpireNow {
            expirationHandler()
        }
        return token
    }

    func endBackgroundTask(_ token: BackgroundTaskToken) {
        lock.withLock {
            _endedTokens.append(token)
        }
    }

    func fireLatestExpiration() {
        let handler = lock.withLock { expirations.last }
        handler?()
    }

    func fireExpiration(at index: Int) {
        let handler = lock.withLock { index < expirations.count ? expirations[index] : nil }
        handler?()
    }
}

/// Loopback HTTP server that sends a `200 OK` with a benign `Set-Cookie` and abruptly drops the
/// connection mid-stream (producing `NSURLErrorNetworkConnectionLost`).
private final class MidStreamDropWithCookieServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var _requestCount = 0

    var requestCount: Int { lock.withLock { _requestCount } }

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var reuse: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len) == 0 && Darwin.listen(fd, 16) == 0 && Darwin.getsockname(fd, $0, &len) == 0
            }
        }
        guard ok else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        self.listener = fd
        self.port = UInt16(bigEndian: addr.sin_port)

        Thread.detachNewThread { [weak self] in
            while true {
                let client = Darwin.accept(fd, nil, nil)
                if client < 0 { return }
                var noSigPipe: Int32 = 1
                Darwin.setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { [weak self] in
                    self?.handle(client: client)
                    Darwin.close(client)
                }
            }
        }
    }

    func stop() {
        Darwin.shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
    }

    private func handle(client: Int32) {
        var raw = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let sep = Data("\r\n\r\n".utf8)
        while raw.range(of: sep) == nil {
            let n = Darwin.read(client, &buffer, buffer.count)
            if n <= 0 { return }
            raw.append(buffer, count: n)
        }
        lock.withLock { _requestCount += 1 }
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/zip\r\n"
            + "Set-Cookie: SESSION=benign; Path=/\r\n"
            + "Content-Length: 65536\r\n"
            + "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(Data(repeating: 0x50, count: 1024))
        payload.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            _ = Darwin.write(client, base, payload.count)
        }
    }
}

/// Loopback HTTP server behind a cookie gate that pauses the first transfer mid-stream and honors
/// `Range` requests on resume so `URLSessionDownloadTask.cancel(byProducingResumeData:)` can be tested end-to-end.
private final class ResumableCookieGateServer: @unchecked Sendable {
    struct Request: Sendable {
        let path: String
        let cookie: String?
        let rangeHeader: String?
    }

    let port: UInt16
    private let listener: Int32
    private let archive: Data
    private let pauseAtByte: Int
    private let lock = NSLock()
    private let holdSemaphore = DispatchSemaphore(value: 0)
    private var _requests: [Request] = []
    private var _holding = false
    private var _sendFull = false

    var requests: [Request] { lock.withLock { _requests } }
    var isHoldingFirstTransfer: Bool { lock.withLock { _holding } }
    var sendFullResponses: Bool {
        get { lock.withLock { _sendFull } }
        set { lock.withLock { _sendFull = newValue } }
    }

    init(archive: Data, pauseAtByte: Int) throws {
        self.archive = archive
        self.pauseAtByte = pauseAtByte
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var reuse: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len) == 0 && Darwin.listen(fd, 16) == 0 && Darwin.getsockname(fd, $0, &len) == 0
            }
        }
        guard ok else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        self.listener = fd
        self.port = UInt16(bigEndian: addr.sin_port)

        Thread.detachNewThread { [weak self] in
            while true {
                let client = Darwin.accept(fd, nil, nil)
                if client < 0 { return }
                var noSigPipe: Int32 = 1
                Darwin.setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                Thread.detachNewThread { [weak self] in
                    self?.handle(client: client)
                    Darwin.close(client)
                }
            }
        }
    }

    func releaseHold() {
        holdSemaphore.signal()
    }

    func stop() {
        holdSemaphore.signal()
        Darwin.shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
    }

    private func handle(client: Int32) {
        var raw = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let sep = Data("\r\n\r\n".utf8)
        while raw.range(of: sep) == nil {
            let n = Darwin.read(client, &buffer, buffer.count)
            if n <= 0 { return }
            raw.append(buffer, count: n)
        }
        guard let head = String(data: raw, encoding: .utf8) else { return }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return }
        let path = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let cookie = headers["cookie"]
        let rangeHeader = headers["range"]
        lock.withLock {
            _requests.append(Request(path: path, cookie: cookie, rangeHeader: rangeHeader))
        }

        guard cookie?.contains("GATE=open") == true else {
            let reply = "HTTP/1.1 302 Found\r\nLocation: \(path)\r\nSet-Cookie: GATE=open; Path=/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            Self.writeAll(Data(reply.utf8), to: client)
            return
        }

        if path == "/ping" {
            let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
            Self.writeAll(Data(reply.utf8), to: client)
            return
        }

        if let rangeHeader, rangeHeader.hasPrefix("bytes="),
           let startText = rangeHeader.dropFirst(6).split(separator: "-").first,
           let start = Int(startText), start >= 0, start < archive.count
        {
            let slice = archive.subdata(in: start..<archive.count)
            let reply = "HTTP/1.1 206 Partial Content\r\n"
                + "Content-Type: application/zip\r\n"
                + "Accept-Ranges: bytes\r\n"
                + "ETag: \"book-v1\"\r\n"
                + "Content-Range: bytes \(start)-\(archive.count - 1)/\(archive.count)\r\n"
                + "Content-Length: \(slice.count)\r\n"
                + "Connection: close\r\n\r\n"
            Self.writeAll(Data(reply.utf8), to: client)
            Self.writeAll(slice, to: client)
            return
        }

        let replyHead = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/zip\r\n"
            + "Accept-Ranges: bytes\r\n"
            + "ETag: \"book-v1\"\r\n"
            + "Content-Length: \(archive.count)\r\n"
            + "Connection: close\r\n\r\n"
        Self.writeAll(Data(replyHead.utf8), to: client)

        if sendFullResponses {
            Self.writeAll(archive, to: client)
            return
        }

        Self.writeAll(archive.subdata(in: 0..<pauseAtByte), to: client)
        lock.withLock { _holding = true }
        _ = holdSemaphore.wait(timeout: .now() + 10)
        lock.withLock { _holding = false }
        Self.writeAll(archive.subdata(in: pauseAtByte..<archive.count), to: client)
    }

    private static func writeAll(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 { return }
                sent += n
            }
        }
    }
}

private final class TestLockedBox<Value>: @unchecked Sendable {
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
