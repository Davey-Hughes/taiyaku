import Foundation
import Testing
import ZIPFoundation
@testable import ArchiveReader
@testable import CoreModels
@testable import DownloadEngine
@testable import Storage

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
        let resumeData: Data? = lock.withLock {
            _activeIDs.remove(id)
            _activeAttemptsByID.removeValue(forKey: id)
            _pausedIDs.append(id)
            return _pauseResumeDataByID[id]
        }
        completion(resumeData)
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

    func emitFinished(id: String, attempt: UInt64? = nil, temporaryFileURL: URL, statusCode: Int? = 200) {
        let (handler, resolvedAttempt): ((@Sendable (DownloadTransportEvent) -> Void)?, UInt64) = lock.withLock {
            let activeAttempt = _activeAttemptsByID[id]
            let resolved = attempt ?? activeAttempt ?? 0
            if attempt == nil || attempt == activeAttempt {
                _activeIDs.remove(id)
                _activeAttemptsByID.removeValue(forKey: id)
            }
            return (eventHandler, resolved)
        }
        handler?(.finished(id: id, attempt: resolvedAttempt, temporaryFileURL: temporaryFileURL, statusCode: statusCode))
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

struct DownloadEngineTests {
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

        // `.prompt` asks user when >1 comic edition exists (filtering out `.epub`).
        let promptMulti = EditionDownloadPlanner.resolveEditions(
            for: multiVolume,
            editions: multiVolume.editions,
            activeEditionKey: "raw",
            policy: .prompt
        )
        #expect(promptMulti == .needsUserSelection([rawEdition, enEdition]))

        // `.prompt` enqueues directly for single comic edition (even if an `.epub` sibling exists).
        let singleVolume = Volume(
            id: "vol-2",
            sourceID: "src-1",
            seriesID: "ser-1",
            title: "Volume 2",
            editions: [rawEdition, epubEdition]
        )
        let promptSingle = EditionDownloadPlanner.resolveEditions(
            for: singleVolume,
            editions: singleVolume.editions,
            activeEditionKey: nil,
            policy: .prompt
        )
        #expect(promptSingle == .enqueue([rawEdition]))

        // `.defaultOnly` prefers activeEditionKey when it matches a comic edition.
        let defaultWithActive = EditionDownloadPlanner.resolveEditions(
            for: multiVolume,
            editions: multiVolume.editions,
            activeEditionKey: "en",
            policy: .defaultOnly
        )
        #expect(defaultWithActive == .enqueue([enEdition]))

        // `.defaultOnly` falls back to `isDefault == true` when activeEditionKey is nil or non-comic.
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
        #expect(defaultWithEPUBActive == .enqueue([rawEdition]))

        // `.allEditions` picks every `.comic` edition and skips `.epub`.
        let allEditions = EditionDownloadPlanner.resolveEditions(
            for: multiVolume,
            editions: multiVolume.editions,
            activeEditionKey: nil,
            policy: .allEditions
        )
        #expect(allEditions == .enqueue([rawEdition, enEdition]))

        // EPUB-only volume produces empty enqueue under all policies.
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
            #expect(decision == .enqueue([]))
        }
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
            authHeader: "Bearer tok-1"
        )
        let id2 = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-2",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/2.cbz")!,
            authHeader: "Bearer tok-1"
        )
        let id3 = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-3",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/3.cbz")!,
            authHeader: "Bearer tok-1"
        )
        let id4 = try manager.enqueue(
            sourceID: "src-1",
            volumeID: "vol-4",
            editionKey: "raw",
            remoteURL: URL(string: "https://example.com/4.cbz")!,
            authHeader: "Bearer tok-1"
        )

        #expect(transport.startedRequests.map(\.id) == [id1, id2])
        #expect(transport.startedRequests[0].authHeader == "Bearer tok-1")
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
            #expect(stored?.state.localPath == expectedURL.path)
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
                sourceID == "src-1" ? "Basic ZnJlc2g6c2VjcmV0" : nil
            }
        )

        // Launch-time drainQueue() BEFORE reconnect finishes must NOT start vol-3 (2 pending reconnections already hit cap).
        manager.drainQueue()
        #expect(transport.startedRequests.isEmpty)

        // Complete reconnect reporting vol-1 active; vol-2 is orphaned and starts with fresh authHeader, vol-3 stays queued!
        transport.completeReconnect(activeIDs: [id1])
        await Task.yield()

        #expect(transport.startedRequests.map(\.id) == [id2])
        #expect(transport.startedRequests[0].authHeader == "Basic ZnJlc2g6c2VjcmV0")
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

        let deadline = Date().addingTimeInterval(0.5)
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
        let secondDeadline = Date().addingTimeInterval(0.5)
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
        let thirdDeadline = Date().addingTimeInterval(0.5)
        while !thirdCompletionCalled.get() && Date() < thirdDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(thirdCompletionCalled.get())
    }

    // MARK: - Helpers

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-download-engine-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeValidZIP(at url: URL, entries: [(String, Data)]) throws {
        let archive = try Archive(url: url, accessMode: .create)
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
