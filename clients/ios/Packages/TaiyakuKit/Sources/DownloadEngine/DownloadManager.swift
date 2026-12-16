import CryptoKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
import ArchiveReader
import CoreModels
import Storage

/// Errors thrown by `DownloadManager`.
public enum DownloadEngineError: Error, Sendable, Equatable {
    case missingRemoteURL(id: String)
}

/// Parameters describing an individual download transfer handed to `DownloadTransport`.
public struct DownloadRequest: Sendable, Hashable {
    public let id: String
    public let remoteURL: URL
    public let authHeader: String?
    public let resumeData: Data?
    public let attempt: UInt64

    public init(
        id: String,
        remoteURL: URL,
        authHeader: String? = nil,
        resumeData: Data? = nil,
        attempt: UInt64 = 0
    ) {
        self.id = id
        self.remoteURL = remoteURL
        self.authHeader = authHeader
        self.resumeData = resumeData
        self.attempt = attempt
    }
}

/// Lifecycle callbacks emitted by a `DownloadTransport`.
///
/// `attempt` identifies the manager transfer generation that started the task (`0` for tasks
/// reconnected from an OS background session created in a previous process launch).
public enum DownloadTransportEvent: Sendable {
    case progress(id: String, attempt: UInt64, bytesReceived: Int64, totalBytes: Int64?)
    case finished(id: String, attempt: UInt64, temporaryFileURL: URL, statusCode: Int?)
    case failed(id: String, attempt: UInt64, reason: String, resumeData: Data?)
}

/// Abstraction over `URLSession` background downloads for deterministic testing.
public protocol DownloadTransport: AnyObject, Sendable {
    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?)
    func setBackgroundCommitWaiter(_ waiter: (@Sendable () async -> Void)?)
    func startDownload(_ request: DownloadRequest)
    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void)
    func cancelDownload(id: String)
    func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void)
}

public extension DownloadTransport {
    func setBackgroundCommitWaiter(_ waiter: (@Sendable () async -> Void)?) {}

    func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {
        completion([])
    }
}

/// Production download transport backed by a background `URLSession`.
public final class BackgroundURLSessionTransport: NSObject, DownloadTransport, URLSessionDownloadDelegate, @unchecked Sendable {
    public static let defaultSessionIdentifier = "dev.taiyaku.downloads"

    public let sessionIdentifier: String
    private let stagingDirectory: URL
    private let lock = NSLock()
    private var session: URLSession?
    private var eventHandler: (@Sendable (DownloadTransportEvent) -> Void)?
    private var backgroundCommitWaiter: (@Sendable () async -> Void)?
    private var tasksByID: [String: URLSessionDownloadTask] = [:]
    private var idsByTaskIdentifier: [Int: String] = [:]
    private var attemptsByTaskIdentifier: [Int: UInt64] = [:]
    private var finishedTaskIdentifiers: Set<Int> = []
    private var suppressedCancelTaskIdentifiers: Set<Int> = []
    private var backgroundCompletionHandler: (@Sendable () -> Void)?
    private var didFinishBackgroundEventsPendingHandler = false

    public init(
        sessionIdentifier: String = BackgroundURLSessionTransport.defaultSessionIdentifier,
        stagingDirectory: URL? = nil
    ) {
        self.sessionIdentifier = sessionIdentifier
        self.stagingDirectory = stagingDirectory ?? FileManager.default.temporaryDirectory
        super.init()
    }

    /// Creates the `URLSessionConfiguration` used by the background download session.
    public func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
        config.isDiscretionary = false
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        #if os(iOS)
        config.sessionSendsLaunchEvents = true
        #endif
        return config
    }

    public func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {
        lock.withLock {
            eventHandler = handler
        }
    }

    public func setBackgroundCommitWaiter(_ waiter: (@Sendable () async -> Void)?) {
        lock.withLock {
            backgroundCommitWaiter = waiter
        }
    }

    /// Connects the app delegate's background session completion handler so the OS can be
    /// notified once background download delegate callbacks finish delivering.
    public func handleEventsForBackgroundURLSession(completionHandler: @escaping @Sendable () -> Void) {
        let (pendingCompletion, waiter): ((@Sendable () -> Void)?, (@Sendable () async -> Void)?) = lock.withLock {
            _ = ensureSessionLocked()
            if didFinishBackgroundEventsPendingHandler {
                didFinishBackgroundEventsPendingHandler = false
                return (completionHandler, backgroundCommitWaiter)
            }
            if let existing = backgroundCompletionHandler {
                backgroundCompletionHandler = {
                    existing()
                    completionHandler()
                }
            } else {
                backgroundCompletionHandler = completionHandler
            }
            return (nil, nil)
        }
        if let pendingCompletion {
            dispatchBackgroundCompletion(pendingCompletion, waiter: waiter)
        }
    }

    /// Clears a latched pending-finish flag when entering foreground so a foreground launch's
    /// `urlSessionDidFinishEvents` never causes a future background wakeup's completion handler
    /// to fire prematurely.
    public func clearPendingBackgroundFinishIfNeeded() {
        lock.withLock {
            didFinishBackgroundEventsPendingHandler = false
        }
    }

    /// Queries the underlying background `URLSession` for running or suspended download tasks
    /// surviving from a previous launch and repopulates internal tracking maps so pause/cancel
    /// can control them.
    public func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {
        let activeSession: URLSession = lock.withLock {
            ensureSessionLocked()
        }
        activeSession.getAllTasks { [weak self] tasks in
            guard let self else {
                completion([])
                return
            }
            let activeIDs: [String] = self.lock.withLock {
                var discovered: [String] = []
                for task in tasks {
                    guard let downloadTask = task as? URLSessionDownloadTask,
                          downloadTask.state == .running || downloadTask.state == .suspended,
                          let id = self.idsByTaskIdentifier[downloadTask.taskIdentifier] ?? downloadTask.taskDescription,
                          !self.suppressedCancelTaskIdentifiers.contains(downloadTask.taskIdentifier),
                          !self.finishedTaskIdentifiers.contains(downloadTask.taskIdentifier)
                    else {
                        continue
                    }
                    if self.tasksByID[id] == nil {
                        self.tasksByID[id] = downloadTask
                    }
                    self.idsByTaskIdentifier[downloadTask.taskIdentifier] = id
                    if !discovered.contains(id) {
                        discovered.append(id)
                    }
                }
                return discovered
            }
            completion(activeIDs)
        }
    }

    /// Builds a cookie-less `URLRequest` for a background archive download.
    public static func makeURLRequest(for request: DownloadRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.remoteURL)
        urlRequest.httpShouldHandleCookies = false
        if let authHeader = request.authHeader, !authHeader.isEmpty {
            urlRequest.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        return urlRequest
    }

    public func startDownload(_ request: DownloadRequest) {
        let task: URLSessionDownloadTask = lock.withLock {
            didFinishBackgroundEventsPendingHandler = false
            let activeSession = ensureSessionLocked()
            let downloadTask: URLSessionDownloadTask
            if let resumeData = request.resumeData {
                downloadTask = activeSession.downloadTask(withResumeData: resumeData)
            } else {
                let urlRequest = Self.makeURLRequest(for: request)
                downloadTask = activeSession.downloadTask(with: urlRequest)
            }
            downloadTask.taskDescription = request.id
            tasksByID[request.id] = downloadTask
            idsByTaskIdentifier[downloadTask.taskIdentifier] = request.id
            attemptsByTaskIdentifier[downloadTask.taskIdentifier] = request.attempt
            return downloadTask
        }
        task.resume()
    }

    public func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {
        let task: URLSessionDownloadTask? = lock.withLock {
            guard let existing = tasksByID.removeValue(forKey: id) else {
                return nil
            }
            idsByTaskIdentifier.removeValue(forKey: existing.taskIdentifier)
            attemptsByTaskIdentifier.removeValue(forKey: existing.taskIdentifier)
            suppressedCancelTaskIdentifiers.insert(existing.taskIdentifier)
            return existing
        }

        guard let task else {
            completion(nil)
            return
        }

        task.cancel(byProducingResumeData: { resumeData in
            completion(resumeData)
        })
    }

    public func cancelDownload(id: String) {
        let task: URLSessionDownloadTask? = lock.withLock {
            guard let existing = tasksByID.removeValue(forKey: id) else {
                return nil
            }
            idsByTaskIdentifier.removeValue(forKey: existing.taskIdentifier)
            attemptsByTaskIdentifier.removeValue(forKey: existing.taskIdentifier)
            suppressedCancelTaskIdentifiers.insert(existing.taskIdentifier)
            return existing
        }
        task?.cancel()
    }

    public func invalidateAndCancel() {
        let existingSession: URLSession? = lock.withLock {
            let current = session
            session = nil
            tasksByID.removeAll()
            idsByTaskIdentifier.removeAll()
            attemptsByTaskIdentifier.removeAll()
            finishedTaskIdentifiers.removeAll()
            suppressedCancelTaskIdentifiers.removeAll()
            backgroundCompletionHandler = nil
            didFinishBackgroundEventsPendingHandler = false
            return current
        }
        existingSession?.invalidateAndCancel()
    }

    private func ensureSessionLocked() -> URLSession {
        if let existing = session {
            return existing
        }
        let created = URLSession(
            configuration: makeSessionConfiguration(),
            delegate: self,
            delegateQueue: nil
        )
        session = created
        return created
    }

    // MARK: - URLSessionDownloadDelegate

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let (id, attempt, handler): (String?, UInt64, (@Sendable (DownloadTransportEvent) -> Void)?) = lock.withLock {
            let resolvedID = idsByTaskIdentifier[downloadTask.taskIdentifier] ?? downloadTask.taskDescription
            if let resolvedID,
               !suppressedCancelTaskIdentifiers.contains(downloadTask.taskIdentifier),
               !finishedTaskIdentifiers.contains(downloadTask.taskIdentifier)
            {
                if tasksByID[resolvedID] == nil {
                    tasksByID[resolvedID] = downloadTask
                }
                idsByTaskIdentifier[downloadTask.taskIdentifier] = resolvedID
            }
            let attempt = attemptsByTaskIdentifier[downloadTask.taskIdentifier] ?? 0
            return (resolvedID, attempt, eventHandler)
        }
        guard let id else { return }
        let totalBytes: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        handler?(.progress(id: id, attempt: attempt, bytesReceived: totalBytesWritten, totalBytes: totalBytes))
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let (id, attempt, handler): (String?, UInt64, (@Sendable (DownloadTransportEvent) -> Void)?) = lock.withLock {
            let resolvedID = idsByTaskIdentifier.removeValue(forKey: downloadTask.taskIdentifier) ?? downloadTask.taskDescription
            let attempt = attemptsByTaskIdentifier.removeValue(forKey: downloadTask.taskIdentifier) ?? 0
            if let resolvedID, tasksByID[resolvedID]?.taskIdentifier == downloadTask.taskIdentifier {
                tasksByID.removeValue(forKey: resolvedID)
            }
            finishedTaskIdentifiers.insert(downloadTask.taskIdentifier)
            return (resolvedID, attempt, eventHandler)
        }
        guard let id else { return }

        // Synchronously relocate the downloaded temporary file before returning, since URLSession
        // removes `location` immediately after this delegate method exits.
        let fileManager = FileManager.default
        let stagedURL = stagingDirectory.appendingPathComponent("taiyaku-dl-\(UUID().uuidString).tmp")
        do {
            try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            try fileManager.moveItem(at: location, to: stagedURL)
        } catch {
            handler?(
                .failed(
                    id: id,
                    attempt: attempt,
                    reason: "Failed to stage downloaded file: \(error.localizedDescription)",
                    resumeData: nil
                )
            )
            return
        }

        let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode
        handler?(.finished(id: id, attempt: attempt, temporaryFileURL: stagedURL, statusCode: statusCode))
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        let (id, attempt, handler, alreadyFinished, suppressedCancel): (
            String?,
            UInt64,
            (@Sendable (DownloadTransportEvent) -> Void)?,
            Bool,
            Bool
        ) = lock.withLock {
            let resolvedID = idsByTaskIdentifier.removeValue(forKey: task.taskIdentifier) ?? task.taskDescription
            let attempt = attemptsByTaskIdentifier.removeValue(forKey: task.taskIdentifier) ?? 0
            if let resolvedID, tasksByID[resolvedID]?.taskIdentifier == task.taskIdentifier {
                tasksByID.removeValue(forKey: resolvedID)
            }
            let finished = finishedTaskIdentifiers.remove(task.taskIdentifier) != nil
            let suppressed = suppressedCancelTaskIdentifiers.remove(task.taskIdentifier) != nil
            return (resolvedID, attempt, eventHandler, finished, suppressed)
        }

        guard let error, let id, !alreadyFinished else { return }
        let nsError = error as NSError
        if suppressedCancel, nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return
        }
        let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        handler?(.failed(id: id, attempt: attempt, reason: error.localizedDescription, resumeData: resumeData))
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let (completion, waiter): ((@Sendable () -> Void)?, (@Sendable () async -> Void)?) = lock.withLock {
            if let handler = backgroundCompletionHandler {
                backgroundCompletionHandler = nil
                didFinishBackgroundEventsPendingHandler = false
                return (handler, backgroundCommitWaiter)
            }
            didFinishBackgroundEventsPendingHandler = true
            return (nil, nil)
        }
        if let completion {
            dispatchBackgroundCompletion(completion, waiter: waiter)
        }
    }

    private func dispatchBackgroundCompletion(
        _ completion: @escaping @Sendable () -> Void,
        waiter: (@Sendable () async -> Void)?
    ) {
        // Dispatch onto the serial main queue so this runs strictly FIFO after any preceding
        // delegate events (such as `.finished`), then await in-flight background verification/commit.
        DispatchQueue.main.async {
            if let waiter {
                Task { @MainActor in
                    await waiter()
                    completion()
                }
            } else {
                completion()
            }
        }
    }
}

/// Manages queued and active comic and EPUB edition downloads with bounded concurrency,
/// ZIP verification before atomic commit, and persistent state via `DownloadStore`.
@MainActor
@Observable
public final class DownloadManager {
    public static let defaultProgressPersistInterval: TimeInterval = 0.75
    public static let defaultProgressPublishInterval: TimeInterval = 0.25

    private struct DownloadMetadata {
        let sourceID: String
        let volumeID: String
        let editionKey: String
        var remoteURL: URL
        var authHeader: String?
        var mediaKind: MediaKind?
    }

    public private(set) var downloads: [String: DownloadRecord] = [:]
    public private(set) var activeIDs: [String] = []
    public private(set) var queuedIDs: [String] = []
    public let maxConcurrentDownloads: Int
    public let downloadsDirectory: URL
    public let progressPersistInterval: TimeInterval
    public let progressPublishInterval: TimeInterval

    @ObservationIgnored private let downloadStore: DownloadStore
    @ObservationIgnored private let transport: any DownloadTransport
    @ObservationIgnored private let authHeaderProvider: (@Sendable (String) -> String?)?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var metadataByID: [String: DownloadMetadata] = [:]
    @ObservationIgnored private var resumeDataByID: [String: Data] = [:]
    @ObservationIgnored private var generationByID: [String: UInt64] = [:]
    @ObservationIgnored private var activeAttemptByID: [String: UInt64] = [:]
    @ObservationIgnored private var reconnectedActiveIDs: Set<String> = []
    @ObservationIgnored private var pendingReconnectionIDs: Set<String> = []
    @ObservationIgnored private var lastProgressPersistAtByID: [String: Date] = [:]
    @ObservationIgnored private var lastProgressPublishAtByID: [String: Date] = [:]
    @ObservationIgnored private var pendingCommitTasksByToken: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeCommitTokenByID: [String: UUID] = [:]

    public init(
        downloadStore: DownloadStore,
        transport: (any DownloadTransport)? = nil,
        downloadsDirectory: URL? = nil,
        maxConcurrentDownloads: Int = 2,
        progressPersistInterval: TimeInterval = DownloadManager.defaultProgressPersistInterval,
        progressPublishInterval: TimeInterval = DownloadManager.defaultProgressPublishInterval,
        authHeaderProvider: (@Sendable (String) -> String?)? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.downloadStore = downloadStore
        self.transport = transport ?? BackgroundURLSessionTransport()
        self.downloadsDirectory = downloadsDirectory ?? Self.defaultDownloadsDirectory()
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
        self.progressPersistInterval = max(0, progressPersistInterval)
        self.progressPublishInterval = max(0, progressPublishInterval)
        self.authHeaderProvider = authHeaderProvider
        self.now = now

        var persistedDownloadingIDs: [String] = []
        if let persisted = try? downloadStore.fetchAll() {
            // `fetchAll()` is ordered newest-first; sort oldest-first for FIFO queue restoration.
            let fifoRecords = persisted.sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt < rhs.updatedAt
                }
                return lhs.id < rhs.id
            }
            for record in fifoRecords {
                self.downloads[record.id] = record
                if let remoteURL = record.remoteURL {
                    self.metadataByID[record.id] = DownloadMetadata(
                        sourceID: record.sourceID,
                        volumeID: record.volumeID,
                        editionKey: record.editionKey,
                        remoteURL: remoteURL,
                        authHeader: nil,
                        mediaKind: Self.inferredMediaKind(from: remoteURL)
                    )
                }
                switch record.state {
                case .queued:
                    self.queuedIDs.append(record.id)
                case .downloading:
                    persistedDownloadingIDs.append(record.id)
                    self.pendingReconnectionIDs.insert(record.id)
                default:
                    break
                }
            }
        }

        self.transport.setEventHandler { [weak self] event in
            Self.runOnMainActor {
                self?.handleTransportEvent(event)
            }
        }
        self.transport.setBackgroundCommitWaiter { [weak self] in
            await self?.waitForPendingCommits()
        }

        if !persistedDownloadingIDs.isEmpty {
            reconcileReconnectedDownloads(persistedDownloadingOrder: persistedDownloadingIDs)
        } else if !queuedIDs.isEmpty {
            drainQueue()
        }
    }

    /// Waits until all in-flight background ZIP verification and archive commit tasks complete.
    public func waitForPendingCommits() async {
        while !pendingCommitTasksByToken.isEmpty {
            let tasks = Array(pendingCommitTasksByToken.values)
            for task in tasks {
                await task.value
            }
        }
    }

    /// Canonical identifier matching `DownloadRecord.id`.
    public static func downloadID(sourceID: String, volumeID: String, editionKey: String) -> String {
        "\(sourceID):\(volumeID):\(editionKey)"
    }

    /// Default persistent directory: `Application Support/Downloads`.
    public static func defaultDownloadsDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// Sanitizes an arbitrary identifier for safe use as a single path component.
    ///
    /// Safe ASCII strings stay verbatim; whenever sanitization alters `raw` (non-ASCII or special
    /// punctuation), a deterministic 8-hex-character SHA-256 suffix prevents collisions.
    public nonisolated static func sanitizePathComponent(_ raw: String) -> String {
        var sanitized = String(raw.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            let isAllowed =
                (v >= 0x30 && v <= 0x39) || // 0-9
                (v >= 0x41 && v <= 0x5A) || // A-Z
                (v >= 0x61 && v <= 0x7A) || // a-z
                v == 0x2D || // -
                v == 0x5F || // _
                v == 0x2E    // .
            return isAllowed ? Character(scalar) : "_"
        })
        while sanitized.contains("..") {
            sanitized = sanitized.replacingOccurrences(of: "..", with: "__")
        }
        while sanitized.hasPrefix(".") {
            sanitized = "_" + sanitized.dropFirst()
        }
        if sanitized.isEmpty {
            sanitized = "_"
        }
        if sanitized == raw {
            return sanitized
        }
        let digest = SHA256.hash(data: Data(raw.utf8))
        let suffix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        let prefix = sanitized.count > 180 ? String(sanitized.prefix(180)) : sanitized
        return "\(prefix)-\(suffix)"
    }

    /// Returns the deterministic local archive destination inside `downloadsDirectory`
    /// (`.cbz` for comics, `.epub` for EPUBs).
    public func destinationURL(
        sourceID: String,
        volumeID: String,
        editionKey: String,
        mediaKind: MediaKind = .comic
    ) -> URL {
        Self.destinationURL(
            in: downloadsDirectory,
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            mediaKind: mediaKind
        )
    }

    private nonisolated static func destinationURL(
        in downloadsDirectory: URL,
        sourceID: String,
        volumeID: String,
        editionKey: String,
        mediaKind: MediaKind = .comic
    ) -> URL {
        let safeSource = sanitizePathComponent(sourceID)
        let safeVolume = sanitizePathComponent(volumeID)
        let safeEdition = sanitizePathComponent(editionKey)
        let ext = fileExtension(for: mediaKind)
        return downloadsDirectory
            .appendingPathComponent(safeSource, isDirectory: true)
            .appendingPathComponent(safeVolume, isDirectory: true)
            .appendingPathComponent("\(safeEdition).\(ext)", isDirectory: false)
    }

    private nonisolated static func fileExtension(for mediaKind: MediaKind) -> String {
        switch mediaKind {
        case .comic:
            return "cbz"
        case .epub:
            return "epub"
        }
    }

    private nonisolated static func inferredMediaKind(from remoteURL: URL) -> MediaKind? {
        remoteURL.pathExtension.lowercased() == "epub" ? .epub : nil
    }

    /// Returns the sibling `.thumb.jpg` URL for a given `.cbz` or `.epub` archive URL.
    public nonisolated static func thumbnailURL(forArchiveURL archiveURL: URL) -> URL {
        let fileName = archiveURL.lastPathComponent
        let lower = fileName.lowercased()
        let baseName: String
        if lower.hasSuffix(".cbz") {
            baseName = String(fileName.dropLast(4))
        } else if lower.hasSuffix(".epub") {
            baseName = String(fileName.dropLast(5))
        } else {
            baseName = archiveURL.deletingPathExtension().lastPathComponent
        }
        return archiveURL
            .deletingLastPathComponent()
            .appendingPathComponent("\(baseName).thumb.jpg", isDirectory: false)
    }

    /// Returns the local cover thumbnail `file://` URL if the completed download's sibling
    /// `.thumb.jpg` file exists on disk.
    public func thumbnailURL(sourceID: String, volumeID: String, editionKey: String) -> URL? {
        let id = Self.downloadID(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)
        guard let record = downloads[id],
              case let .completed(localPath, _) = record.state
        else {
            return nil
        }
        let archiveURL: URL
        if !localPath.isEmpty {
            archiveURL = URL(fileURLWithPath: localPath)
        } else {
            let fallbackKind = metadataByID[id]?.mediaKind
                ?? record.remoteURL.flatMap(Self.inferredMediaKind(from:))
                ?? .comic
            archiveURL = destinationURL(
                sourceID: sourceID,
                volumeID: volumeID,
                editionKey: editionKey,
                mediaKind: fallbackKind
            )
        }
        let candidate = Self.thumbnailURL(forArchiveURL: archiveURL)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// Returns the first existing local cover thumbnail `file://` URL for `volumeID`,
    /// preferring `preferredEditionKey` when present.
    public func localThumbnailURL(forVolumeID volumeID: String, preferredEditionKey: String? = nil) -> URL? {
        let completedRecords = downloads.values
            .filter { $0.volumeID == volumeID && $0.state.isCompleted }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.id < rhs.id
            }

        if let preferredEditionKey {
            for record in completedRecords where record.editionKey == preferredEditionKey {
                if let url = thumbnailURL(
                    sourceID: record.sourceID,
                    volumeID: record.volumeID,
                    editionKey: record.editionKey
                ) {
                    return url
                }
            }
        }

        for record in completedRecords {
            if let preferredEditionKey, record.editionKey == preferredEditionKey {
                continue
            }
            if let url = thumbnailURL(
                sourceID: record.sourceID,
                volumeID: record.volumeID,
                editionKey: record.editionKey
            ) {
                return url
            }
        }
        return nil
    }

    /// Returns the current download record for `id`, if tracked.
    public func record(for id: String) -> DownloadRecord? {
        downloads[id]
    }

    /// Returns the current `DownloadState` for `(sourceID, volumeID, editionKey)`.
    public func state(sourceID: String, volumeID: String, editionKey: String) -> DownloadState {
        let id = Self.downloadID(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)
        return downloads[id]?.state ?? .remote
    }

    /// Starts queued downloads up to `maxConcurrentDownloads`.
    public func drainQueue() {
        startNextQueuedIfPossible()
    }

    /// Enqueues an edition download and immediately starts it if concurrency capacity is available.
    @discardableResult
    public func enqueue(
        sourceID: String,
        volumeID: String,
        editionKey: String,
        remoteURL: URL,
        authHeader: String? = nil,
        mediaKind: MediaKind? = nil
    ) throws -> String {
        let id = Self.downloadID(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)
        let resolvedMediaKind = mediaKind
            ?? metadataByID[id]?.mediaKind
            ?? Self.inferredMediaKind(from: remoteURL)
        metadataByID[id] = DownloadMetadata(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            remoteURL: remoteURL,
            authHeader: authHeader,
            mediaKind: resolvedMediaKind
        )

        if activeIDs.contains(id) || queuedIDs.contains(id) || pendingReconnectionIDs.contains(id) {
            return id
        }

        bumpGeneration(for: id)
        resumeDataByID.removeValue(forKey: id)
        lastProgressPersistAtByID.removeValue(forKey: id)
        lastProgressPublishAtByID.removeValue(forKey: id)

        try downloadStore.enqueue(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            remoteURL: remoteURL
        )
        downloads[id] = DownloadRecord(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            remoteURL: remoteURL,
            state: .queued,
            updatedAt: now()
        )
        queuedIDs.append(id)

        startNextQueuedIfPossible()
        return id
    }

    /// Pauses an active or queued download, preserving resume data if produced by the transport.
    public func pause(id: String) throws {
        guard let record = downloads[id] else { return }

        let isActiveInSession = removeActiveTracking(for: id) || isDownloadingState(record.state)
        if isActiveInSession {
            cancelPendingCommit(for: id)
            let generation = bumpGeneration(for: id)
            lastProgressPersistAtByID.removeValue(forKey: id)
            lastProgressPublishAtByID.removeValue(forKey: id)
            try persistState(.paused, for: record)

            transport.pauseDownload(id: id) { [weak self] resumeData in
                Self.runOnMainActor {
                    guard let self,
                          self.generationByID[id] == generation,
                          self.downloads[id]?.state == .paused
                    else {
                        return
                    }
                    if let resumeData {
                        self.resumeDataByID[id] = resumeData
                    }
                }
            }

            startNextQueuedIfPossible()
        } else if let queuedIndex = queuedIDs.firstIndex(of: id) {
            queuedIDs.remove(at: queuedIndex)
            bumpGeneration(for: id)
            lastProgressPersistAtByID.removeValue(forKey: id)
            lastProgressPublishAtByID.removeValue(forKey: id)
            try persistState(.paused, for: record)
        }
    }

    /// Resumes a paused download, re-queueing it behind the concurrency cap and reusing resume data when available.
    ///
    /// Pass `authHeader` when resuming persisted downloads after an app relaunch so authenticated
    /// servers receive fresh credentials.
    public func resume(id: String, authHeader: String? = nil) throws {
        guard let record = downloads[id] else { return }

        if let authHeader, var meta = metadata(for: id) {
            meta.authHeader = authHeader
            metadataByID[id] = meta
        }

        switch record.state {
        case .paused:
            guard metadata(for: id) != nil else {
                throw DownloadEngineError.missingRemoteURL(id: id)
            }
            bumpGeneration(for: id)
            lastProgressPersistAtByID.removeValue(forKey: id)
            lastProgressPublishAtByID.removeValue(forKey: id)
            try persistState(.queued, for: record)
            if !queuedIDs.contains(id) {
                queuedIDs.append(id)
            }
            startNextQueuedIfPossible()
        case .queued:
            if !queuedIDs.contains(id) {
                queuedIDs.append(id)
            }
            startNextQueuedIfPossible()
        default:
            break
        }
    }

    /// Cancels an active, queued, or paused download and resets its state to `.remote`.
    public func cancel(id: String) throws {
        cancelPendingCommit(for: id)
        bumpGeneration(for: id)
        resumeDataByID.removeValue(forKey: id)
        lastProgressPersistAtByID.removeValue(forKey: id)
        lastProgressPublishAtByID.removeValue(forKey: id)

        let wasActive = removeActiveTracking(for: id)
        let wasDownloading = downloads[id].map { isDownloadingState($0.state) } ?? false
        if wasActive || wasDownloading {
            transport.cancelDownload(id: id)
        }
        if let queuedIndex = queuedIDs.firstIndex(of: id) {
            queuedIDs.remove(at: queuedIndex)
        }

        if let record = downloads[id] {
            try persistState(.remote, for: record)
        }

        if wasActive {
            startNextQueuedIfPossible()
        }
    }

    /// Retries a failed, active, paused, or remote download from scratch.
    public func retry(id: String) throws {
        guard let meta = metadata(for: id) else {
            throw DownloadEngineError.missingRemoteURL(id: id)
        }
        let wasActive = removeActiveTracking(for: id)
        let wasDownloading = downloads[id].map { isDownloadingState($0.state) } ?? false
        if wasActive || wasDownloading {
            cancelPendingCommit(for: id)
            bumpGeneration(for: id)
            transport.cancelDownload(id: id)
        }
        if let queuedIndex = queuedIDs.firstIndex(of: id) {
            queuedIDs.remove(at: queuedIndex)
        }
        resumeDataByID.removeValue(forKey: id)
        lastProgressPersistAtByID.removeValue(forKey: id)
        lastProgressPublishAtByID.removeValue(forKey: id)
        _ = try enqueue(
            sourceID: meta.sourceID,
            volumeID: meta.volumeID,
            editionKey: meta.editionKey,
            remoteURL: meta.remoteURL,
            authHeader: meta.authHeader,
            mediaKind: meta.mediaKind
        )
    }

    /// Removes the downloaded `.cbz` or `.epub` file from disk and resets the `DownloadStore` record
    /// to `.remote` without modifying `ProgressStore`.
    public func deleteDownload(sourceID: String, volumeID: String, editionKey: String) throws {
        let id = Self.downloadID(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)
        cancelPendingCommit(for: id)
        bumpGeneration(for: id)
        resumeDataByID.removeValue(forKey: id)
        lastProgressPersistAtByID.removeValue(forKey: id)
        lastProgressPublishAtByID.removeValue(forKey: id)

        let wasActive = removeActiveTracking(for: id)
        let wasDownloading = downloads[id].map { isDownloadingState($0.state) } ?? false
        if wasActive || wasDownloading {
            transport.cancelDownload(id: id)
        }
        if let queuedIndex = queuedIDs.firstIndex(of: id) {
            queuedIDs.remove(at: queuedIndex)
        }

        let fileManager = FileManager.default
        var archiveCandidateURLs: [URL] = [
            destinationURL(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey, mediaKind: .comic),
            destinationURL(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey, mediaKind: .epub),
        ]
        if let recordedPath = downloads[id]?.state.localPath, !recordedPath.isEmpty {
            archiveCandidateURLs.append(URL(fileURLWithPath: recordedPath))
        } else if let storedPath = try downloadStore.fetchDownload(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey
        )?.state.localPath, !storedPath.isEmpty {
            archiveCandidateURLs.append(URL(fileURLWithPath: storedPath))
        }

        let candidateURLs = archiveCandidateURLs.flatMap { archiveURL in
            [archiveURL, Self.thumbnailURL(forArchiveURL: archiveURL)]
        }

        var removedPaths: Set<String> = []
        for url in candidateURLs {
            let standardizedPath = url.standardizedFileURL.path
            guard removedPaths.insert(standardizedPath).inserted else { continue }
            if fileManager.fileExists(atPath: standardizedPath) {
                try fileManager.removeItem(atPath: standardizedPath)
            }
        }

        try downloadStore.updateState(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            state: .remote
        )
        let existingRemoteURL = downloads[id]?.remoteURL ?? metadataByID[id]?.remoteURL
        downloads[id] = DownloadRecord(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            remoteURL: existingRemoteURL,
            state: .remote,
            updatedAt: now()
        )

        if wasActive {
            startNextQueuedIfPossible()
        }
    }

    /// Batch-deletes each download matching `ids`, removing its `.cbz` archive and sibling
    /// `.thumb.jpg` thumbnail and resetting its record to `.remote`. Missing IDs are skipped.
    public func deleteDownloads(ids: [String]) throws {
        var persistedByID: [String: DownloadRecord]?
        var seen: Set<String> = []
        for id in ids {
            guard seen.insert(id).inserted else { continue }
            if let record = downloads[id] {
                try deleteDownload(
                    sourceID: record.sourceID,
                    volumeID: record.volumeID,
                    editionKey: record.editionKey
                )
            } else if let meta = metadataByID[id] {
                try deleteDownload(
                    sourceID: meta.sourceID,
                    volumeID: meta.volumeID,
                    editionKey: meta.editionKey
                )
            } else {
                if persistedByID == nil {
                    let allPersisted = try downloadStore.fetchAll()
                    persistedByID = Dictionary(uniqueKeysWithValues: allPersisted.map { ($0.id, $0) })
                }
                if let stored = persistedByID?[id] {
                    try deleteDownload(
                        sourceID: stored.sourceID,
                        volumeID: stored.volumeID,
                        editionKey: stored.editionKey
                    )
                }
            }
        }
    }

    // MARK: - Queue, Reconnection & Transport Event Handling

    private func reconcileReconnectedDownloads(persistedDownloadingOrder: [String]) {
        transport.reconnectActiveDownloads { [weak self] osActiveIDs in
            Self.runOnMainActor {
                guard let self else { return }
                let osActiveSet = Set(osActiveIDs)
                var orphanedToRequeue: [String] = []

                for id in persistedDownloadingOrder {
                    // Skip entries already completed, cancelled, paused, verifying, or retried before reconnection finished.
                    guard self.pendingReconnectionIDs.remove(id) != nil,
                          self.activeCommitTokenByID[id] == nil,
                          let record = self.downloads[id],
                          self.isDownloadingState(record.state)
                    else {
                        continue
                    }

                    if osActiveSet.contains(id) {
                        self.reconnectedActiveIDs.insert(id)
                        if !self.activeIDs.contains(id) {
                            self.activeIDs.append(id)
                        }
                    } else if self.metadata(for: id) != nil {
                        self.lastProgressPublishAtByID.removeValue(forKey: id)
                        try? self.persistState(.queued, for: record)
                        orphanedToRequeue.append(id)
                    } else {
                        self.lastProgressPublishAtByID.removeValue(forKey: id)
                        try? self.persistState(.failed(reason: "Download interrupted before completion"), for: record)
                    }
                }

                if !orphanedToRequeue.isEmpty {
                    let existingQueued = self.queuedIDs.filter { !orphanedToRequeue.contains($0) }
                    self.queuedIDs = orphanedToRequeue + existingQueued
                }

                self.startNextQueuedIfPossible()
            }
        }
    }

    private var activeSlotCount: Int {
        Set(activeIDs).union(pendingReconnectionIDs).count
    }

    private func startNextQueuedIfPossible() {
        while activeSlotCount < maxConcurrentDownloads, !queuedIDs.isEmpty {
            let nextID = queuedIDs.removeFirst()
            guard let meta = metadata(for: nextID),
                  let record = downloads[nextID]
            else {
                continue
            }

            let attempt = bumpGeneration(for: nextID)
            activeIDs.append(nextID)
            activeAttemptByID[nextID] = attempt
            reconnectedActiveIDs.remove(nextID)
            pendingReconnectionIDs.remove(nextID)

            let startTime = now()
            lastProgressPersistAtByID[nextID] = startTime
            lastProgressPublishAtByID.removeValue(forKey: nextID)
            let initialState = DownloadState.downloading(bytesReceived: 0, totalBytes: nil)
            try? persistState(initialState, for: record, timestamp: startTime)

            let resumeData = resumeDataByID.removeValue(forKey: nextID)
            let resolvedAuthHeader = authHeaderProvider?(meta.sourceID) ?? meta.authHeader
            let request = DownloadRequest(
                id: nextID,
                remoteURL: meta.remoteURL,
                authHeader: resolvedAuthHeader,
                resumeData: resumeData,
                attempt: attempt
            )
            transport.startDownload(request)
        }
    }

    private func handleTransportEvent(_ event: DownloadTransportEvent) {
        switch event {
        case let .progress(id, attempt, bytesReceived, totalBytes):
            guard let record = downloads[id],
                  isCurrentTransferEvent(id: id, attempt: attempt, record: record)
            else {
                return
            }
            let currentTime = now()
            let state = DownloadState.downloading(bytesReceived: bytesReceived, totalBytes: totalBytes)

            let shouldPersist: Bool
            if let lastPersisted = lastProgressPersistAtByID[id] {
                shouldPersist = currentTime.timeIntervalSince(lastPersisted) >= progressPersistInterval
            } else {
                shouldPersist = true
            }

            let isCompleteFlush = totalBytes.map { $0 > 0 && bytesReceived >= $0 } ?? false
            let shouldPublish: Bool
            if let lastPublished = lastProgressPublishAtByID[id] {
                shouldPublish =
                    currentTime.timeIntervalSince(lastPublished) >= progressPublishInterval
                    || isCompleteFlush
                    || shouldPersist
            } else {
                shouldPublish = true
            }

            if shouldPublish {
                lastProgressPublishAtByID[id] = currentTime
                updateInMemoryState(state, for: record, timestamp: currentTime)
            }

            if shouldPersist {
                lastProgressPersistAtByID[id] = currentTime
                try? downloadStore.updateState(
                    sourceID: record.sourceID,
                    volumeID: record.volumeID,
                    editionKey: record.editionKey,
                    state: state
                )
            }

        case let .finished(id, attempt, temporaryFileURL, statusCode):
            guard let record = downloads[id],
                  isCurrentTransferEvent(id: id, attempt: attempt, record: record)
            else {
                if FileManager.default.fileExists(atPath: temporaryFileURL.path) {
                    try? FileManager.default.removeItem(at: temporaryFileURL)
                }
                return
            }

            if let statusCode, !(200...299).contains(statusCode) {
                if FileManager.default.fileExists(atPath: temporaryFileURL.path) {
                    try? FileManager.default.removeItem(at: temporaryFileURL)
                }
                _ = removeActiveTracking(for: id)
                lastProgressPersistAtByID.removeValue(forKey: id)
                lastProgressPublishAtByID.removeValue(forKey: id)
                try? persistState(.failed(reason: "HTTP error \(statusCode)"), for: record)
                startNextQueuedIfPossible()
                return
            }

            let capturedGeneration = generationByID[id] ?? 0
            let configuredMediaKind = metadata(for: id)?.mediaKind
            let remoteURL = metadata(for: id)?.remoteURL ?? record.remoteURL
            let downloadsRoot = downloadsDirectory
            let sourceID = record.sourceID
            let volumeID = record.volumeID
            let editionKey = record.editionKey
            let commitToken = UUID()
            cancelPendingCommit(for: id)

            let commitTask = Task { @MainActor [weak self] in
                guard let self else {
                    try? FileManager.default.removeItem(at: temporaryFileURL)
                    return
                }
                defer {
                    self.pendingCommitTasksByToken.removeValue(forKey: commitToken)
                    if self.activeCommitTokenByID[id] == commitToken {
                        self.activeCommitTokenByID.removeValue(forKey: id)
                    }
                }

                enum PreparedArchive: Sendable {
                    case invalidZIP
                    case staged(stagedURL: URL, destination: URL)
                    case failed(String)
                }

                let prepared: PreparedArchive = await Task.detached(priority: .utility) {
                    let fileManager = FileManager.default
                    guard ZIPVerifier.isValidZIPHeader(at: temporaryFileURL) else {
                        try? fileManager.removeItem(at: temporaryFileURL)
                        return .invalidZIP
                    }
                    let resolvedKind: MediaKind
                    if let configuredMediaKind {
                        resolvedKind = configuredMediaKind
                    } else if EPUBArchive.isEPUBArchive(at: temporaryFileURL) {
                        resolvedKind = .epub
                    } else if let remoteURL, Self.inferredMediaKind(from: remoteURL) == .epub {
                        resolvedKind = .epub
                    } else {
                        resolvedKind = .comic
                    }
                    let destination = Self.destinationURL(
                        in: downloadsRoot,
                        sourceID: sourceID,
                        volumeID: volumeID,
                        editionKey: editionKey,
                        mediaKind: resolvedKind
                    )
                    do {
                        let parentDir = destination.deletingLastPathComponent()
                        try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
                        let stagedSibling = parentDir.appendingPathComponent(".\(UUID().uuidString).staging.tmp")
                        do {
                            try fileManager.moveItem(at: temporaryFileURL, to: stagedSibling)
                        } catch {
                            try fileManager.copyItem(at: temporaryFileURL, to: stagedSibling)
                            try? fileManager.removeItem(at: temporaryFileURL)
                        }
                        return .staged(stagedURL: stagedSibling, destination: destination)
                    } catch {
                        try? fileManager.removeItem(at: temporaryFileURL)
                        return .failed(error.localizedDescription)
                    }
                }.value

                guard !Task.isCancelled,
                      let currentRecord = self.downloads[id],
                      (self.generationByID[id] ?? 0) == capturedGeneration,
                      self.isCurrentTransferEvent(id: id, attempt: attempt, record: currentRecord)
                else {
                    if case let .staged(stagedURL, _) = prepared {
                        await Task.detached(priority: .utility) {
                            try? FileManager.default.removeItem(at: stagedURL)
                        }.value
                    }
                    return
                }

                switch prepared {
                case .invalidZIP:
                    _ = self.removeActiveTracking(for: id)
                    self.lastProgressPersistAtByID.removeValue(forKey: id)
                    self.lastProgressPublishAtByID.removeValue(forKey: id)
                    try? self.persistState(
                        .failed(reason: "Downloaded file failed ZIP archive verification"),
                        for: currentRecord
                    )
                    self.startNextQueuedIfPossible()

                case let .failed(reason):
                    _ = self.removeActiveTracking(for: id)
                    self.lastProgressPersistAtByID.removeValue(forKey: id)
                    self.lastProgressPublishAtByID.removeValue(forKey: id)
                    try? self.persistState(
                        .failed(reason: "Failed to save download: \(reason)"),
                        for: currentRecord
                    )
                    self.startNextQueuedIfPossible()

                case let .staged(stagedURL, destination):
                    let commitResult: Result<Int64, Error> = await Task.detached(priority: .utility) {
                        let fileManager = FileManager.default
                        defer {
                            if fileManager.fileExists(atPath: stagedURL.path) {
                                try? fileManager.removeItem(at: stagedURL)
                            }
                        }
                        do {
                            if fileManager.fileExists(atPath: destination.path) {
                                _ = try fileManager.replaceItemAt(destination, withItemAt: stagedURL)
                            } else {
                                try fileManager.moveItem(at: stagedURL, to: destination)
                            }
                            let attributes = try fileManager.attributesOfItem(atPath: destination.path)
                            let byteSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                            await Self.generateCoverThumbnailIfPossible(forArchiveAt: destination)
                            return .success(byteSize)
                        } catch {
                            return .failure(error)
                        }
                    }.value

                    guard !Task.isCancelled,
                          let latestRecord = self.downloads[id],
                          (self.generationByID[id] ?? 0) == capturedGeneration,
                          self.isCurrentTransferEvent(id: id, attempt: attempt, record: latestRecord)
                    else {
                        if case .remote? = self.downloads[id]?.state {
                            let thumbURL = Self.thumbnailURL(forArchiveURL: destination)
                            await Task.detached(priority: .utility) {
                                try? FileManager.default.removeItem(at: destination)
                                try? FileManager.default.removeItem(at: thumbURL)
                            }.value
                        }
                        return
                    }

                    _ = self.removeActiveTracking(for: id)
                    self.lastProgressPersistAtByID.removeValue(forKey: id)
                    self.lastProgressPublishAtByID.removeValue(forKey: id)
                    switch commitResult {
                    case let .success(byteSize):
                        try? self.persistState(
                            .completed(localPath: destination.path, byteSize: byteSize),
                            for: latestRecord
                        )
                    case let .failure(error):
                        try? self.persistState(
                            .failed(reason: "Failed to save download: \(error.localizedDescription)"),
                            for: latestRecord
                        )
                    }
                    self.startNextQueuedIfPossible()
                }
            }
            activeCommitTokenByID[id] = commitToken
            pendingCommitTasksByToken[commitToken] = commitTask

        case let .failed(id, attempt, reason, _):
            guard let record = downloads[id],
                  isCurrentTransferEvent(id: id, attempt: attempt, record: record)
            else {
                return
            }
            _ = removeActiveTracking(for: id)
            lastProgressPersistAtByID.removeValue(forKey: id)
            lastProgressPublishAtByID.removeValue(forKey: id)
            try? persistState(.failed(reason: reason), for: record)
            startNextQueuedIfPossible()
        }
    }

    private func isCurrentTransferEvent(id: String, attempt: UInt64, record: DownloadRecord) -> Bool {
        if attempt != 0 {
            return activeIDs.contains(id) && activeAttemptByID[id] == attempt
        }
        // Reconnected OS background tasks have `attempt == 0`; accept only if no newer in-process
        // attempt superseded the transfer and it is still tracked as reconnected/downloading.
        guard activeAttemptByID[id] == nil else {
            return false
        }
        return reconnectedActiveIDs.contains(id)
            || pendingReconnectionIDs.contains(id)
            || isDownloadingState(record.state)
    }

    private func removeActiveTracking(for id: String) -> Bool {
        var removed = false
        if let activeIndex = activeIDs.firstIndex(of: id) {
            activeIDs.remove(at: activeIndex)
            removed = true
        }
        if activeAttemptByID.removeValue(forKey: id) != nil {
            removed = true
        }
        if reconnectedActiveIDs.remove(id) != nil {
            removed = true
        }
        if pendingReconnectionIDs.remove(id) != nil {
            removed = true
        }
        return removed
    }

    private func cancelPendingCommit(for id: String) {
        if let token = activeCommitTokenByID.removeValue(forKey: id) {
            pendingCommitTasksByToken[token]?.cancel()
        }
    }

    private func isDownloadingState(_ state: DownloadState) -> Bool {
        if case .downloading = state {
            return true
        }
        return false
    }

    private func updateInMemoryState(
        _ state: DownloadState,
        for record: DownloadRecord,
        timestamp: Date? = nil
    ) {
        var updated = record
        updated.state = state
        updated.updatedAt = timestamp ?? now()
        downloads[record.id] = updated
    }

    private func persistState(
        _ state: DownloadState,
        for record: DownloadRecord,
        timestamp: Date? = nil
    ) throws {
        try downloadStore.updateState(
            sourceID: record.sourceID,
            volumeID: record.volumeID,
            editionKey: record.editionKey,
            state: state
        )
        updateInMemoryState(state, for: record, timestamp: timestamp)
    }

    private func metadata(for id: String) -> DownloadMetadata? {
        if let existing = metadataByID[id] {
            return existing
        }
        if let record = downloads[id], let remoteURL = record.remoteURL {
            let created = DownloadMetadata(
                sourceID: record.sourceID,
                volumeID: record.volumeID,
                editionKey: record.editionKey,
                remoteURL: remoteURL,
                authHeader: nil,
                mediaKind: Self.inferredMediaKind(from: remoteURL)
            )
            metadataByID[id] = created
            return created
        }
        return nil
    }

    @discardableResult
    private func bumpGeneration(for id: String) -> UInt64 {
        let next = (generationByID[id] ?? 0) &+ 1
        let nonZero = next == 0 ? 1 : next
        generationByID[id] = nonZero
        return nonZero
    }

    private nonisolated static let thumbnailMaxPixelSize = 600
    private nonisolated static let thumbnailJPEGQuality: Double = 0.82

    private nonisolated static func generateCoverThumbnailIfPossible(forArchiveAt archiveURL: URL) async {
        do {
            var coverData: Data?
            if EPUBArchive.isEPUBArchive(at: archiveURL) {
                let epub = try EPUBArchive(fileURL: archiveURL)
                coverData = try await epub.coverImageData()
            } else {
                // A download does not say what kind of source it came from. The server's first page is
                // the cover its own clients show; when there is none, or it does not load, the first
                // page the device can load is drawn.
                for listing in [ArchivePageListing.server, .device] where coverData?.isEmpty ?? true {
                    let reader = try CBZArchiveReader(fileURL: archiveURL, listing: listing)
                    coverData = reader.pageCount > 0 ? try? await reader.pageData(at: 0) : nil
                }
            }
            guard let pageData = coverData,
                  let source = CGImageSourceCreateWithData(pageData as CFData, nil)
            else {
                return
            }

            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: thumbnailMaxPixelSize,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                thumbnailOptions as CFDictionary
            ) else {
                return
            }

            let thumbDestination = thumbnailURL(forArchiveURL: archiveURL)
            let parentDir = thumbDestination.deletingLastPathComponent()
            let tempThumbURL = parentDir.appendingPathComponent(".\(UUID().uuidString).thumb.tmp")
            let fileManager = FileManager.default
            defer {
                if fileManager.fileExists(atPath: tempThumbURL.path) {
                    try? fileManager.removeItem(at: tempThumbURL)
                }
            }

            guard let imageDestination = CGImageDestinationCreateWithURL(
                tempThumbURL as CFURL,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                return
            }
            let destinationProperties: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: thumbnailJPEGQuality,
            ]
            CGImageDestinationAddImage(imageDestination, cgImage, destinationProperties as CFDictionary)
            guard CGImageDestinationFinalize(imageDestination) else {
                return
            }

            if fileManager.fileExists(atPath: thumbDestination.path) {
                _ = try fileManager.replaceItemAt(thumbDestination, withItemAt: tempThumbURL)
            } else {
                try fileManager.moveItem(at: tempThumbURL, to: thumbDestination)
            }
        } catch {
            // Best-effort thumbnail generation: never fail a completed archive download.
        }
    }

    private nonisolated static func runOnMainActor(_ work: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                work()
            }
        } else {
            // Serial main-queue FIFO dispatch preserves exact delivery order between delegate
            // events (e.g. `.finished`) and `urlSessionDidFinishEvents(forBackgroundURLSession:)`.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    work()
                }
            }
        }
    }
}
