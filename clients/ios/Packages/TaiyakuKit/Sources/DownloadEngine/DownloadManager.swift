import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
import ArchiveReader
import CoreModels
import OPDSClient
import Storage
#if os(iOS)
import UIKit
#endif

/// Errors thrown by `DownloadManager`.
public enum DownloadEngineError: Error, Sendable, Equatable {
    case missingRemoteURL(id: String)
}

/// Parameters describing an individual download transfer handed to `DownloadTransport`.
public struct DownloadRequest: Sendable, Hashable {
    public let id: String
    public let remoteURL: URL
    public let authHeader: SourceAuthorization?
    public let resumeData: Data?
    public let attempt: UInt64

    public init(
        id: String,
        remoteURL: URL,
        authHeader: SourceAuthorization? = nil,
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
    case finished(id: String, attempt: UInt64, temporaryFileURL: URL, statusCode: Int?, mimeType: String? = nil)
    case failed(id: String, attempt: UInt64, reason: String, resumeData: Data?)
    case suspended(id: String, attempt: UInt64, resumeData: Data?)
}

/// Token identifying an active OS background-execution assertion.
public struct BackgroundTaskToken: Hashable, Sendable {
    public let rawValue: UInt64

    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

/// Abstraction over `UIApplication.beginBackgroundTask` so foreground cookie-gated downloads
/// finish brief app switches and yield with `resumeData` when background time expires.
public protocol BackgroundTaskControlling: AnyObject, Sendable {
    func beginBackgroundTask(
        named name: String,
        expirationHandler: @escaping @Sendable () -> Void
    ) -> BackgroundTaskToken?
    func endBackgroundTask(_ token: BackgroundTaskToken)
}

/// Default `BackgroundTaskControlling` backed by `UIApplication.shared` on iOS.
public final class SystemBackgroundTaskController: BackgroundTaskControlling, @unchecked Sendable {
    public static let shared = SystemBackgroundTaskController()

    #if os(iOS)
    private let lock = NSLock()
    private var nextToken: UInt64 = 1
    private var taskIdentifiersByToken: [BackgroundTaskToken: UIBackgroundTaskIdentifier] = [:]
    #endif

    public init() {}

    public func beginBackgroundTask(
        named name: String,
        expirationHandler: @escaping @Sendable () -> Void
    ) -> BackgroundTaskToken? {
        #if os(iOS)
        let beginOnMain: @Sendable () -> UIBackgroundTaskIdentifier = {
            MainActor.assumeIsolated {
                UIApplication.shared.beginBackgroundTask(withName: name) {
                    expirationHandler()
                }
            }
        }
        let uiTaskID: UIBackgroundTaskIdentifier
        if Thread.isMainThread {
            uiTaskID = beginOnMain()
        } else {
            uiTaskID = DispatchQueue.main.sync(execute: beginOnMain)
        }
        guard uiTaskID != .invalid else { return nil }
        return lock.withLock {
            let token = BackgroundTaskToken(rawValue: nextToken)
            nextToken &+= 1
            taskIdentifiersByToken[token] = uiTaskID
            return token
        }
        #else
        return nil
        #endif
    }

    public func endBackgroundTask(_ token: BackgroundTaskToken) {
        #if os(iOS)
        let uiTaskID: UIBackgroundTaskIdentifier? = lock.withLock {
            taskIdentifiersByToken.removeValue(forKey: token)
        }
        guard let uiTaskID, uiTaskID != .invalid else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(uiTaskID)
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(uiTaskID)
                }
            }
        }
        #endif
    }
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

/// Production download transport backed by a background `URLSession`, falling back to an
/// in-memory `AuthenticatedSessionPool` session for cookie-gated sources.
public final class BackgroundURLSessionTransport: NSObject, DownloadTransport, URLSessionDownloadDelegate, @unchecked Sendable {
    public static let defaultSessionIdentifier = "dev.taiyaku.downloads"
    static let interruptedReason = "Download interrupted before completion"
    private static let cookieBackgroundTaskName = "taiyaku.cookie-download"

    private struct HeldBackgroundResponse {
        let stagedURL: URL
        let statusCode: Int
        let mimeType: String?
    }

    private struct BackgroundTaskMetrics {
        let firstRedirectTarget: URL?
        let didRedirect: Bool
        let hasSetCookieOnOwnOrigin: Bool
        let firstDeparture: (from: WebOrigin, to: WebOrigin)?
    }

    private struct ForegroundTaskKey: Hashable {
        let sessionID: ObjectIdentifier
        let taskIdentifier: Int
    }

    private struct ForegroundDownloadEntry {
        let id: String
        let attempt: UInt64
        let task: URLSessionDownloadTask
        let lease: AuthenticatedSessionPool.SessionLease
        let delegate: ForegroundDownloadTaskDelegate
        let key: ForegroundTaskKey
    }

    private final class ForegroundDownloadTaskDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let id: String
        let attempt: UInt64
        let originalRequest: URLRequest
        let authorization: SourceAuthorization?
        let redirectPolicy = CredentialRedirectPolicy()
        weak var transport: BackgroundURLSessionTransport?

        init(
            id: String,
            attempt: UInt64,
            originalRequest: URLRequest,
            authorization: SourceAuthorization?,
            transport: BackgroundURLSessionTransport
        ) {
            self.id = id
            self.attempt = attempt
            self.originalRequest = originalRequest
            self.authorization = authorization
            self.transport = transport
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            redirectPolicy.urlSession(
                session,
                task: task,
                willPerformHTTPRedirection: response,
                newRequest: request,
                completionHandler: completionHandler
            )
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            transport?.handleForegroundProgress(
                id: id,
                attempt: attempt,
                session: session,
                taskIdentifier: downloadTask.taskIdentifier,
                totalBytesWritten: totalBytesWritten,
                totalBytesExpectedToWrite: totalBytesExpectedToWrite
            )
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            transport?.handleForegroundFinished(
                id: id,
                attempt: attempt,
                session: session,
                task: downloadTask,
                location: location,
                originalRequest: originalRequest,
                authorization: authorization,
                redirectPolicy: redirectPolicy
            )
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: (any Error)?
        ) {
            transport?.handleForegroundCompletion(
                id: id,
                attempt: attempt,
                session: session,
                task: task,
                error: error
            )
        }
    }

    public let sessionIdentifier: String
    private let stagingDirectory: URL
    private let sessions: AuthenticatedSessionPool
    private let backgroundTaskController: any BackgroundTaskControlling
    private let lock = NSLock()
    private var session: URLSession?
    private var eventHandler: (@Sendable (DownloadTransportEvent) -> Void)?
    private var backgroundCommitWaiter: (@Sendable () async -> Void)?
    private var tasksByID: [String: URLSessionDownloadTask] = [:]
    private var idsByTaskIdentifier: [Int: String] = [:]
    private var attemptsByTaskIdentifier: [Int: UInt64] = [:]
    private var requestsByTaskIdentifier: [Int: DownloadRequest] = [:]
    private var finishedTaskIdentifiers: Set<Int> = []
    private var suppressedCancelTaskIdentifiers: Set<Int> = []
    private var refusedRedirectsByTaskIdentifier: [Int: RefusedRedirect] = [:]
    private var heldResponsesByTaskIdentifier: [Int: HeldBackgroundResponse] = [:]
    private var metricsByTaskIdentifier: [Int: BackgroundTaskMetrics] = [:]
    private var foregroundTasksByID: [String: ForegroundDownloadEntry] = [:]
    private var foregroundSessionAuthByID: [String: SourceAuthorization] = [:]
    private var finishedForegroundTasks: Set<ForegroundTaskKey> = []
    private var suppressedCancelForegroundTasks: Set<ForegroundTaskKey> = []
    private var activeForegroundStagingCount = 0
    private var backgroundTaskToken: BackgroundTaskToken?
    private var backgroundTaskGeneration: UInt64 = 0
    private var expiredBackgroundTaskGeneration: UInt64?
    private var isAcquiringBackgroundTask = false
    private var backgroundCompletionHandler: (@Sendable () -> Void)?
    private var didFinishBackgroundEventsPendingHandler = false
    private let configurationOverride: URLSessionConfiguration?

    public convenience init(
        sessionIdentifier: String = BackgroundURLSessionTransport.defaultSessionIdentifier,
        stagingDirectory: URL? = nil,
        sessions: AuthenticatedSessionPool = .shared,
        backgroundTaskController: any BackgroundTaskControlling = SystemBackgroundTaskController.shared
    ) {
        self.init(
            sessionIdentifier: sessionIdentifier,
            stagingDirectory: stagingDirectory,
            configurationOverride: nil,
            sessions: sessions,
            backgroundTaskController: backgroundTaskController
        )
    }

    /// `configurationOverride` stands in for the background configuration, which a process without an
    /// app bundle cannot use.
    init(
        sessionIdentifier: String,
        stagingDirectory: URL?,
        configurationOverride: URLSessionConfiguration?,
        sessions: AuthenticatedSessionPool = .shared,
        backgroundTaskController: any BackgroundTaskControlling = SystemBackgroundTaskController.shared
    ) {
        self.configurationOverride = configurationOverride
        self.sessionIdentifier = sessionIdentifier
        self.stagingDirectory = stagingDirectory ?? FileManager.default.temporaryDirectory
        self.sessions = sessions
        self.backgroundTaskController = backgroundTaskController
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

    /// Whether a task found in the background session has yet to report its outcome.
    ///
    /// A transfer that finished while the app was not running is already `.completed` here, and its
    /// file arrives in `didFinishDownloadingTo` afterwards; leaving it out would fetch the file again.
    /// One that ended with an error has no file to wait for.
    private static func awaitsOutcome(state: URLSessionTask.State, error: (any Error)?) -> Bool {
        switch state {
        case .running, .suspended:
            return true
        case .completed:
            return error == nil
        default:
            return false
        }
    }

    /// Queries the underlying background `URLSession` for download tasks surviving from a previous
    /// launch that have yet to report their outcome, and repopulates internal tracking maps so
    /// pause/cancel can control them.
    public func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {
        let activeSession: URLSession = lock.withLock {
            ensureSessionLocked()
        }
        activeSession.getAllTasks { [weak self] tasks in
            completion(self?.reconnect(to: tasks) ?? [])
        }
    }

    /// Takes up the listed tasks that have yet to report their outcome, and returns their download IDs.
    func reconnect(to tasks: [URLSessionTask]) -> [String] {
        lock.withLock {
            var discovered: [String] = []
            for task in tasks {
                guard let downloadTask = task as? URLSessionDownloadTask,
                      Self.awaitsOutcome(state: downloadTask.state, error: downloadTask.error),
                      let id = idsByTaskIdentifier[downloadTask.taskIdentifier] ?? downloadTask.taskDescription,
                      !suppressedCancelTaskIdentifiers.contains(downloadTask.taskIdentifier),
                      !finishedTaskIdentifiers.contains(downloadTask.taskIdentifier)
                else {
                    continue
                }
                if tasksByID[id] == nil {
                    tasksByID[id] = downloadTask
                }
                idsByTaskIdentifier[downloadTask.taskIdentifier] = id
                if !discovered.contains(id) {
                    discovered.append(id)
                }
            }
            return discovered
        }
    }

    /// Builds a cookie-less `URLRequest` for a background archive download.
    public static func makeURLRequest(for request: DownloadRequest) -> URLRequest {
        var urlRequest = URLRequest(url: request.remoteURL, authorization: request.authHeader)
        urlRequest.httpShouldHandleCookies = false
        return urlRequest
    }

    /// A task that goes on from the request's resume data, or `nil` when the download has to start afresh.
    ///
    /// Resume data repeats the request it was made from, password and all. By now the source may have another
    /// address or password, and the file another path on the same server. Only the request in the data tells
    /// where it is from when an earlier launch started the transfer.
    static func continuedTask(
        for request: DownloadRequest,
        sending urlRequest: URLRequest,
        in session: URLSession
    ) -> URLSessionDownloadTask? {
        guard let resumeData = request.resumeData else { return nil }
        let task = session.downloadTask(withResumeData: resumeData)
        if let repeated = task.originalRequest,
           addressAskedFor(by: repeated) == urlRequest.url,
           repeated.value(forHTTPHeaderField: "Authorization") == urlRequest.value(forHTTPHeaderField: "Authorization"),
           repeated.httpShouldHandleCookies == urlRequest.httpShouldHandleCookies
        {
            return task
        }
        task.cancel()
        return nil
    }

    /// The address that a download was started with, also when `request` is for the target of a redirect.
    ///
    /// Such a request has the address as its `mainDocumentURL`. The system keeps that with the task, across
    /// launches too, and in its resume data, and does not send it to the server.
    private static func addressAskedFor(by request: URLRequest) -> URL? {
        request.mainDocumentURL ?? request.url
    }

    public func startDownload(_ request: DownloadRequest) {
        if shouldUseForegroundCookieSession(for: request),
           startForegroundDownload(request)
        {
            return
        }
        startBackgroundDownload(request)
    }

    private func shouldUseForegroundCookieSession(for request: DownloadRequest) -> Bool {
        guard let authHeader = request.authHeader,
              authHeader.keepsCookies,
              authHeader.covers(request.remoteURL)
        else {
            return false
        }
        if sessions.hasCookies(for: request.remoteURL, authHeader: authHeader) {
            return true
        }
        let rememberedAuth = lock.withLock { foregroundSessionAuthByID[request.id] }
        return rememberedAuth == authHeader
    }

    private func startBackgroundDownload(_ request: DownloadRequest) {
        let task: URLSessionDownloadTask = lock.withLock {
            didFinishBackgroundEventsPendingHandler = false
            foregroundSessionAuthByID.removeValue(forKey: request.id)
            let activeSession = ensureSessionLocked()
            let urlRequest = Self.makeURLRequest(for: request)
            let downloadTask = Self.continuedTask(for: request, sending: urlRequest, in: activeSession)
                ?? activeSession.downloadTask(with: urlRequest)
            downloadTask.taskDescription = request.id
            tasksByID[request.id] = downloadTask
            idsByTaskIdentifier[downloadTask.taskIdentifier] = request.id
            attemptsByTaskIdentifier[downloadTask.taskIdentifier] = request.attempt
            requestsByTaskIdentifier[downloadTask.taskIdentifier] = request
            return downloadTask
        }
        task.resume()
    }

    private func startForegroundDownload(_ request: DownloadRequest) -> Bool {
        guard let authHeader = request.authHeader,
              let lease = sessions.sessionLease(for: authHeader, reaching: request.remoteURL)
        else {
            return false
        }
        var urlRequest = URLRequest(url: request.remoteURL, authorization: authHeader)
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        let downloadTask = Self.continuedTask(for: request, sending: urlRequest, in: lease.session)
            ?? lease.session.downloadTask(with: urlRequest)
        let delegate = ForegroundDownloadTaskDelegate(
            id: request.id,
            attempt: request.attempt,
            originalRequest: urlRequest,
            authorization: authHeader,
            transport: self
        )
        downloadTask.taskDescription = request.id
        downloadTask.delegate = delegate
        let key = ForegroundTaskKey(
            sessionID: ObjectIdentifier(lease.session),
            taskIdentifier: downloadTask.taskIdentifier
        )
        lock.withLock {
            foregroundTasksByID[request.id] = ForegroundDownloadEntry(
                id: request.id,
                attempt: request.attempt,
                task: downloadTask,
                lease: lease,
                delegate: delegate,
                key: key
            )
            foregroundSessionAuthByID[request.id] = authHeader
        }
        acquireBackgroundTaskAssertionIfNeeded()
        downloadTask.resume()
        return true
    }

    public func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {
        let (backgroundTask, foregroundEntry, tokenToEnd): (
            URLSessionDownloadTask?,
            ForegroundDownloadEntry?,
            BackgroundTaskToken?
        ) = lock.withLock {
            if let existing = tasksByID.removeValue(forKey: id) {
                idsByTaskIdentifier.removeValue(forKey: existing.taskIdentifier)
                attemptsByTaskIdentifier.removeValue(forKey: existing.taskIdentifier)
                requestsByTaskIdentifier.removeValue(forKey: existing.taskIdentifier)
                suppressedCancelTaskIdentifiers.insert(existing.taskIdentifier)
                return (existing, nil, nil)
            }
            if let entry = foregroundTasksByID.removeValue(forKey: id) {
                suppressedCancelForegroundTasks.insert(entry.key)
                let token = takeBackgroundTaskTokenIfIdleLocked()
                return (nil, entry, token)
            }
            return (nil, nil, nil)
        }

        if let tokenToEnd {
            backgroundTaskController.endBackgroundTask(tokenToEnd)
        }

        if let backgroundTask {
            backgroundTask.cancel(byProducingResumeData: { resumeData in
                completion(resumeData)
            })
            return
        }
        if let foregroundEntry {
            foregroundEntry.task.cancel(byProducingResumeData: { resumeData in
                completion(resumeData)
            })
            return
        }
        completion(nil)
    }

    public func cancelDownload(id: String) {
        let (backgroundTask, foregroundEntry, tokenToEnd): (
            URLSessionDownloadTask?,
            ForegroundDownloadEntry?,
            BackgroundTaskToken?
        ) = lock.withLock {
            foregroundSessionAuthByID.removeValue(forKey: id)
            if let existing = tasksByID.removeValue(forKey: id) {
                idsByTaskIdentifier.removeValue(forKey: existing.taskIdentifier)
                attemptsByTaskIdentifier.removeValue(forKey: existing.taskIdentifier)
                requestsByTaskIdentifier.removeValue(forKey: existing.taskIdentifier)
                suppressedCancelTaskIdentifiers.insert(existing.taskIdentifier)
                return (existing, nil, nil)
            }
            if let entry = foregroundTasksByID.removeValue(forKey: id) {
                suppressedCancelForegroundTasks.insert(entry.key)
                let token = takeBackgroundTaskTokenIfIdleLocked()
                return (nil, entry, token)
            }
            return (nil, nil, nil)
        }
        if let tokenToEnd {
            backgroundTaskController.endBackgroundTask(tokenToEnd)
        }
        backgroundTask?.cancel()
        foregroundEntry?.task.cancel()
    }

    public func invalidateAndCancel() {
        let (existingSession, foregroundEntries, heldFiles, tokenToEnd): (
            URLSession?,
            [ForegroundDownloadEntry],
            [URL],
            BackgroundTaskToken?
        ) = lock.withLock {
            let current = session
            session = nil
            tasksByID.removeAll()
            idsByTaskIdentifier.removeAll()
            attemptsByTaskIdentifier.removeAll()
            requestsByTaskIdentifier.removeAll()
            finishedTaskIdentifiers.removeAll()
            suppressedCancelTaskIdentifiers.removeAll()
            refusedRedirectsByTaskIdentifier.removeAll()
            let files = heldResponsesByTaskIdentifier.values.map(\.stagedURL)
            heldResponsesByTaskIdentifier.removeAll()
            metricsByTaskIdentifier.removeAll()
            let fgEntries = Array(foregroundTasksByID.values)
            foregroundTasksByID.removeAll()
            foregroundSessionAuthByID.removeAll()
            finishedForegroundTasks.removeAll()
            suppressedCancelForegroundTasks.removeAll()
            activeForegroundStagingCount = 0
            let token = backgroundTaskToken
            backgroundTaskToken = nil
            backgroundTaskGeneration &+= 1
            if backgroundTaskGeneration == 0 {
                backgroundTaskGeneration = 1
            }
            expiredBackgroundTaskGeneration = nil
            backgroundCompletionHandler = nil
            didFinishBackgroundEventsPendingHandler = false
            return (current, fgEntries, files, token)
        }
        for file in heldFiles {
            try? FileManager.default.removeItem(at: file)
        }
        for entry in foregroundEntries {
            entry.task.cancel()
        }
        if let tokenToEnd {
            backgroundTaskController.endBackgroundTask(tokenToEnd)
        }
        existingSession?.invalidateAndCancel()
    }

    private func advanceBackgroundTaskGenerationLocked() -> UInt64 {
        backgroundTaskGeneration &+= 1
        if backgroundTaskGeneration == 0 {
            backgroundTaskGeneration = 1
        }
        return backgroundTaskGeneration
    }

    private func acquireBackgroundTaskAssertionIfNeeded() {
        let generation: UInt64? = lock.withLock {
            guard !foregroundTasksByID.isEmpty, backgroundTaskToken == nil, !isAcquiringBackgroundTask else {
                return nil
            }
            isAcquiringBackgroundTask = true
            expiredBackgroundTaskGeneration = nil
            return advanceBackgroundTaskGenerationLocked()
        }
        guard let generation else { return }

        let token = backgroundTaskController.beginBackgroundTask(
            named: Self.cookieBackgroundTaskName
        ) { [weak self] in
            self?.handleBackgroundTaskExpiration(generation: generation)
        }

        let (tokenToEndImmediately, expiringAfterAcquisition, handler): (
            BackgroundTaskToken?,
            [ForegroundDownloadEntry],
            (@Sendable (DownloadTransportEvent) -> Void)?
        ) = lock.withLock {
            isAcquiringBackgroundTask = false
            let expiredWhileAcquiring = expiredBackgroundTaskGeneration == generation
            if expiredWhileAcquiring {
                expiredBackgroundTaskGeneration = nil
                _ = advanceBackgroundTaskGenerationLocked()
                let entries = Array(foregroundTasksByID.values)
                foregroundTasksByID.removeAll()
                for entry in entries {
                    suppressedCancelForegroundTasks.insert(entry.key)
                }
                return (token, entries, eventHandler)
            }
            guard let token else { return (nil, [], nil) }
            if backgroundTaskGeneration != generation
                || (foregroundTasksByID.isEmpty && activeForegroundStagingCount == 0)
            {
                return (token, [], nil)
            }
            backgroundTaskToken = token
            return (nil, [], nil)
        }

        if !expiringAfterAcquisition.isEmpty {
            cancelExpiringForegroundTasks(
                expiringAfterAcquisition,
                handler: handler,
                tokenToEnd: tokenToEndImmediately
            )
        } else if let tokenToEndImmediately {
            backgroundTaskController.endBackgroundTask(tokenToEndImmediately)
        }
    }

    private func takeBackgroundTaskTokenIfIdleLocked() -> BackgroundTaskToken? {
        guard foregroundTasksByID.isEmpty && activeForegroundStagingCount == 0 else { return nil }
        let token = backgroundTaskToken
        backgroundTaskToken = nil
        if token != nil {
            _ = advanceBackgroundTaskGenerationLocked()
            expiredBackgroundTaskGeneration = nil
        }
        return token
    }

    private func handleBackgroundTaskExpiration(generation: UInt64) {
        let (isCurrent, expiring, handler, tokenToEnd): (
            Bool,
            [ForegroundDownloadEntry],
            (@Sendable (DownloadTransportEvent) -> Void)?,
            BackgroundTaskToken?
        ) = lock.withLock {
            guard generation == backgroundTaskGeneration else {
                return (false, [], nil, nil)
            }
            if isAcquiringBackgroundTask && backgroundTaskToken == nil {
                // Record expiration arriving before `beginBackgroundTask` returns so the acquirer
                // ends the expired token immediately and suspends active tasks.
                expiredBackgroundTaskGeneration = generation
                return (false, [], nil, nil)
            }
            let entries = Array(foregroundTasksByID.values)
            foregroundTasksByID.removeAll()
            for entry in entries {
                suppressedCancelForegroundTasks.insert(entry.key)
            }
            let token = backgroundTaskToken
            backgroundTaskToken = nil
            _ = advanceBackgroundTaskGenerationLocked()
            return (true, entries, eventHandler, token)
        }
        guard isCurrent else { return }

        guard !expiring.isEmpty else {
            if let tokenToEnd {
                backgroundTaskController.endBackgroundTask(tokenToEnd)
            }
            return
        }

        cancelExpiringForegroundTasks(expiring, handler: handler, tokenToEnd: tokenToEnd)
    }

    private func cancelExpiringForegroundTasks(
        _ expiring: [ForegroundDownloadEntry],
        handler: (@Sendable (DownloadTransportEvent) -> Void)?,
        tokenToEnd: BackgroundTaskToken?
    ) {
        let group = DispatchGroup()
        for entry in expiring {
            group.enter()
            entry.task.cancel(byProducingResumeData: { resumeData in
                handler?(.suspended(id: entry.id, attempt: entry.attempt, resumeData: resumeData))
                group.leave()
            })
        }
        group.notify(queue: DispatchQueue.global(qos: .utility)) { [backgroundTaskController] in
            if let tokenToEnd {
                backgroundTaskController.endBackgroundTask(tokenToEnd)
            }
        }
    }

    private func ensureSessionLocked() -> URLSession {
        if let existing = session {
            return existing
        }
        let created = URLSession(
            configuration: configurationOverride ?? makeSessionConfiguration(),
            delegate: self,
            delegateQueue: nil
        )
        session = created
        return created
    }

    private func stageDownloadedFile(from location: URL) throws -> URL {
        let fileManager = FileManager.default
        let stagedURL = stagingDirectory.appendingPathComponent("taiyaku-dl-\(UUID().uuidString).tmp")
        try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        try fileManager.moveItem(at: location, to: stagedURL)
        return stagedURL
    }

    // MARK: - Foreground Cookie-Session Callbacks

    private func handleForegroundProgress(
        id: String,
        attempt: UInt64,
        session: URLSession,
        taskIdentifier: Int,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let key = ForegroundTaskKey(sessionID: ObjectIdentifier(session), taskIdentifier: taskIdentifier)
        let handler: (@Sendable (DownloadTransportEvent) -> Void)? = lock.withLock {
            guard !suppressedCancelForegroundTasks.contains(key),
                  !finishedForegroundTasks.contains(key)
            else {
                return nil
            }
            return eventHandler
        }
        guard let handler else { return }
        let totalBytes: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        handler(.progress(id: id, attempt: attempt, bytesReceived: totalBytesWritten, totalBytes: totalBytes))
    }

    private func handleForegroundFinished(
        id: String,
        attempt: UInt64,
        session: URLSession,
        task: URLSessionDownloadTask,
        location: URL,
        originalRequest: URLRequest,
        authorization: SourceAuthorization?,
        redirectPolicy: CredentialRedirectPolicy
    ) {
        let key = ForegroundTaskKey(sessionID: ObjectIdentifier(session), taskIdentifier: task.taskIdentifier)
        let (handler, tokenToEndImmediately, suppressed): (
            (@Sendable (DownloadTransportEvent) -> Void)?,
            BackgroundTaskToken?,
            Bool
        ) = lock.withLock {
            let wasSuppressed = suppressedCancelForegroundTasks.contains(key)
            let wasCurrentTask = foregroundTasksByID[id]?.key == key
            if wasCurrentTask {
                foregroundTasksByID.removeValue(forKey: id)
            }
            if !wasSuppressed && wasCurrentTask {
                foregroundSessionAuthByID.removeValue(forKey: id)
            }
            finishedForegroundTasks.insert(key)
            if wasSuppressed {
                return (eventHandler, takeBackgroundTaskTokenIfIdleLocked(), true)
            }
            activeForegroundStagingCount += 1
            return (eventHandler, nil, false)
        }
        if suppressed {
            if let tokenToEndImmediately {
                backgroundTaskController.endBackgroundTask(tokenToEndImmediately)
            }
            return
        }
        // Keep the background assertion alive until staging and `.finished` delivery complete.
        defer {
            let tokenToEnd: BackgroundTaskToken? = lock.withLock {
                activeForegroundStagingCount = max(0, activeForegroundStagingCount - 1)
                return takeBackgroundTaskTokenIfIdleLocked()
            }
            if let tokenToEnd {
                backgroundTaskController.endBackgroundTask(tokenToEnd)
            }
        }

        if let response = task.response,
           let refusal = redirectPolicy.refusal(of: response, to: originalRequest, authorization: authorization)
        {
            handler?(.failed(id: id, attempt: attempt, reason: refusal.localizedDescription, resumeData: nil))
            return
        }

        let stagedURL: URL
        do {
            stagedURL = try stageDownloadedFile(from: location)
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

        let httpResponse = task.response as? HTTPURLResponse
        handler?(
            .finished(
                id: id,
                attempt: attempt,
                temporaryFileURL: stagedURL,
                statusCode: httpResponse?.statusCode,
                mimeType: httpResponse?.mimeType
            )
        )
    }

    private func handleForegroundCompletion(
        id: String,
        attempt: UInt64,
        session: URLSession,
        task: URLSessionTask,
        error: (any Error)?
    ) {
        let key = ForegroundTaskKey(sessionID: ObjectIdentifier(session), taskIdentifier: task.taskIdentifier)
        let (handler, alreadyFinished, suppressedCancel, tokenToEnd): (
            (@Sendable (DownloadTransportEvent) -> Void)?,
            Bool,
            Bool,
            BackgroundTaskToken?
        ) = lock.withLock {
            if foregroundTasksByID[id]?.key == key {
                foregroundTasksByID.removeValue(forKey: id)
            }
            let finished = finishedForegroundTasks.remove(key) != nil
            let suppressed = suppressedCancelForegroundTasks.remove(key) != nil
            if !suppressed {
                foregroundSessionAuthByID.removeValue(forKey: id)
            }
            let token = takeBackgroundTaskTokenIfIdleLocked()
            return (eventHandler, finished, suppressed, token)
        }
        if let tokenToEnd {
            backgroundTaskController.endBackgroundTask(tokenToEnd)
        }
        guard !alreadyFinished else { return }
        guard let error else {
            if !suppressedCancel {
                handler?(.failed(id: id, attempt: attempt, reason: Self.interruptedReason, resumeData: nil))
            }
            return
        }
        let nsError = error as NSError
        if suppressedCancel, nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled {
            return
        }
        let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        handler?(.failed(id: id, attempt: attempt, reason: error.localizedDescription, resumeData: resumeData))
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
        if holdResponseForMetricsIfNeeded(of: downloadTask, temporaryLocation: location) {
            return
        }
        let (id, attempt, handler): (String?, UInt64, (@Sendable (DownloadTransportEvent) -> Void)?) = lock.withLock {
            let resolvedID = idsByTaskIdentifier.removeValue(forKey: downloadTask.taskIdentifier) ?? downloadTask.taskDescription
            let attempt = attemptsByTaskIdentifier.removeValue(forKey: downloadTask.taskIdentifier) ?? 0
            requestsByTaskIdentifier.removeValue(forKey: downloadTask.taskIdentifier)
            if let resolvedID, tasksByID[resolvedID]?.taskIdentifier == downloadTask.taskIdentifier {
                tasksByID.removeValue(forKey: resolvedID)
            }
            finishedTaskIdentifiers.insert(downloadTask.taskIdentifier)
            return (resolvedID, attempt, eventHandler)
        }
        guard let id else { return }

        // Synchronously relocate the downloaded temporary file before returning, since URLSession
        // removes `location` immediately after this delegate method exits.
        let stagedURL: URL
        do {
            stagedURL = try stageDownloadedFile(from: location)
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

        let httpResponse = downloadTask.response as? HTTPURLResponse
        handler?(
            .finished(
                id: id,
                attempt: attempt,
                temporaryFileURL: stagedURL,
                statusCode: httpResponse?.statusCode,
                mimeType: httpResponse?.mimeType
            )
        )
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        let (
            id,
            attempt,
            originalDownloadRequest,
            heldResponse,
            redirect,
            collectedMetrics,
            handler,
            alreadyFinished,
            suppressedCancel
        ) = lock.withLock {
            let taskID = task.taskIdentifier
            let resolvedID = idsByTaskIdentifier.removeValue(forKey: taskID) ?? task.taskDescription
            let attempt = attemptsByTaskIdentifier.removeValue(forKey: taskID) ?? 0
            let originalReq = requestsByTaskIdentifier.removeValue(forKey: taskID)
            let held = heldResponsesByTaskIdentifier.removeValue(forKey: taskID)
            let redirect = refusedRedirectsByTaskIdentifier.removeValue(forKey: taskID)
            let collected = metricsByTaskIdentifier.removeValue(forKey: taskID)
            if let resolvedID, tasksByID[resolvedID]?.taskIdentifier == taskID {
                tasksByID.removeValue(forKey: resolvedID)
            }
            let finished = finishedTaskIdentifiers.remove(taskID) != nil
            let suppressed = suppressedCancelTaskIdentifiers.remove(taskID) != nil
            return (resolvedID, attempt, originalReq, held, redirect, collected, eventHandler, finished, suppressed)
        }

        if alreadyFinished || suppressedCancel {
            if let heldResponse {
                try? FileManager.default.removeItem(at: heldResponse.stagedURL)
            }
            return
        }

        guard let id else {
            if let heldResponse {
                try? FileManager.default.removeItem(at: heldResponse.stagedURL)
            }
            return
        }

        if let error {
            if let heldResponse {
                try? FileManager.default.removeItem(at: heldResponse.stagedURL)
            }
            let nsError = error as NSError
            let isRedirectLoop = nsError.domain == NSURLErrorDomain
                && nsError.code == NSURLErrorHTTPTooManyRedirects
            let isAuthError = nsError.domain == NSURLErrorDomain
                && (nsError.code == NSURLErrorUserAuthenticationRequired
                    || nsError.code == NSURLErrorUserCancelledAuthentication)
            let stayedOnOwnOrigin = collectedMetrics?.firstDeparture == nil
            let hasOwnCookie = collectedMetrics?.hasSetCookieOnOwnOrigin == true
            if stayedOnOwnOrigin,
               isRedirectLoop || (hasOwnCookie && isAuthError),
               let originalDownloadRequest,
               let authHeader = originalDownloadRequest.authHeader,
               authHeader.keepsCookies,
               authHeader.covers(originalDownloadRequest.remoteURL)
            {
                let retryRequest = DownloadRequest(
                    id: id,
                    remoteURL: originalDownloadRequest.remoteURL,
                    authHeader: authHeader,
                    resumeData: nil,
                    attempt: attempt
                )
                if startForegroundDownload(retryRequest) {
                    return
                }
            }
            let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            handler?(.failed(id: id, attempt: attempt, reason: error.localizedDescription, resumeData: resumeData))
            return
        }

        if let heldResponse {
            settleHeldBackgroundResponse(
                heldResponse,
                id: id,
                attempt: attempt,
                task: task,
                originalDownloadRequest: originalDownloadRequest,
                redirect: redirect,
                metrics: collectedMetrics,
                handler: handler
            )
            return
        }

        // The file was handed to an earlier launch that ended before it could record it, and the
        // session has no second copy to give.
        handler?(.failed(id: id, attempt: attempt, reason: Self.interruptedReason, resumeData: nil))
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        let requestedURL = task.originalRequest?.url
        let authHeader = lock.withLock { requestsByTaskIdentifier[task.taskIdentifier]?.authHeader }
        let firstRedirectTarget = metrics.transactionMetrics.lazy
            .compactMap(\.request.url)
            .first { $0 != requestedURL }
        let didRedirect = metrics.transactionMetrics.count > 1
        let hasSetCookie = Self.hasSetCookieOnOwnOrigin(metrics: metrics, authorization: authHeader)
        let departure = Self.firstDeparture(in: metrics, startingFrom: requestedURL)
        lock.withLock {
            metricsByTaskIdentifier[task.taskIdentifier] = BackgroundTaskMetrics(
                firstRedirectTarget: firstRedirectTarget,
                didRedirect: didRedirect,
                hasSetCookieOnOwnOrigin: hasSetCookie,
                firstDeparture: departure
            )
            refusedRedirectsByTaskIdentifier[task.taskIdentifier, default: RefusedRedirect()].target = firstRedirectTarget
        }
    }

    // MARK: - Refused redirects & cookie-gate fallback

    /// What is known about a task that a server refused after a redirect.
    private struct RefusedRedirect {
        /// Where the first redirect of the chain led.
        var target: URL?
        /// How many redirects of this download have been followed by a task of their own.
        var followed = 0
    }

    private static let maxFollowedRedirects = 16

    private static func hasSetCookieOnOwnOrigin(
        metrics: URLSessionTaskMetrics,
        authorization: SourceAuthorization?
    ) -> Bool {
        guard let authorization else { return false }
        for transaction in metrics.transactionMetrics {
            guard let requestURL = transaction.request.url,
                  authorization.covers(requestURL),
                  let response = transaction.response as? HTTPURLResponse,
                  let setCookie = response.value(forHTTPHeaderField: "Set-Cookie"),
                  !setCookie.isEmpty
            else {
                continue
            }
            return true
        }
        return false
    }

    private static func firstDeparture(
        in metrics: URLSessionTaskMetrics,
        startingFrom initialURL: URL?
    ) -> (from: WebOrigin, to: WebOrigin)? {
        var previousOrigin = initialURL.flatMap(WebOrigin.init)
        for transaction in metrics.transactionMetrics {
            guard let url = transaction.request.url, let currentOrigin = WebOrigin(url) else {
                continue
            }
            if let from = previousOrigin, !from.sharesCredential(with: currentOrigin) {
                return (from, currentOrigin)
            }
            previousOrigin = currentOrigin
        }
        return nil
    }

    /// Holds an auth refusal or HTML response until `didFinishCollecting metrics` reveals whether
    /// the background session dropped a credential across a redirect or hit a cookie gate.
    private func holdResponseForMetricsIfNeeded(
        of task: URLSessionDownloadTask,
        temporaryLocation: URL
    ) -> Bool {
        guard let response = task.response as? HTTPURLResponse else {
            return false
        }
        let original = task.originalRequest
        let hadAuthorization = original?.value(forHTTPHeaderField: "Authorization") != nil
        let isRedirectRefusal = hadAuthorization
            && ForeignServerRefusal.isRefusalWithoutCredential(response)
            && response.url != original?.url
        let authHeader = lock.withLock { requestsByTaskIdentifier[task.taskIdentifier]?.authHeader }
        let isCookieCandidate = (authHeader?.keepsCookies == true)
            && (ForeignServerRefusal.isRefusal(response.statusCode)
                || (response.statusCode < 500 && response.mimeType?.lowercased() == "text/html"))
        guard isRedirectRefusal || isCookieCandidate else {
            return false
        }
        guard let stagedURL = try? stageDownloadedFile(from: temporaryLocation) else {
            return false
        }
        lock.withLock {
            heldResponsesByTaskIdentifier[task.taskIdentifier] = HeldBackgroundResponse(
                stagedURL: stagedURL,
                statusCode: response.statusCode,
                mimeType: response.mimeType
            )
        }
        return true
    }

    private func settleHeldBackgroundResponse(
        _ held: HeldBackgroundResponse,
        id: String,
        attempt: UInt64,
        task: URLSessionTask,
        originalDownloadRequest: DownloadRequest?,
        redirect: RefusedRedirect?,
        metrics: BackgroundTaskMetrics?,
        handler: (@Sendable (DownloadTransportEvent) -> Void)?
    ) {
        let original = task.originalRequest
        let hadAuthorization = original?.value(forHTTPHeaderField: "Authorization") != nil
        let isHTML = held.statusCode < 500 && held.mimeType?.lowercased() == "text/html"
        let isAuthRefusal = ForeignServerRefusal.isRefusal(held.statusCode)
        let nonArchiveHTML = isHTML && !ZIPVerifier.isValidZIPHeader(at: held.stagedURL)

        if let departure = metrics?.firstDeparture {
            let isRefused = hadAuthorization ? (isAuthRefusal || isHTML) : isAuthRefusal
            if isRefused {
                try? FileManager.default.removeItem(at: held.stagedURL)
                let refusal = ForeignServerRefusal(
                    cause: .redirect(from: departure.from, droppedCredential: hadAuthorization),
                    server: departure.to,
                    statusCode: held.statusCode
                )
                handler?(.failed(id: id, attempt: attempt, reason: refusal.localizedDescription, resumeData: nil))
                return
            }
        } else if let originalDownloadRequest,
                  let authHeader = originalDownloadRequest.authHeader,
                  authHeader.keepsCookies,
                  authHeader.covers(originalDownloadRequest.remoteURL)
        {
            let cookieGateWithSetCookie = (metrics?.hasSetCookieOnOwnOrigin == true) && (isAuthRefusal || nonArchiveHTML)
            let unauthedRedirectGate = (metrics?.didRedirect == true)
                && authHeader.headerValue == nil
                && (isAuthRefusal || nonArchiveHTML)
            if cookieGateWithSetCookie || unauthedRedirectGate {
                try? FileManager.default.removeItem(at: held.stagedURL)
                let retryRequest = DownloadRequest(
                    id: id,
                    remoteURL: originalDownloadRequest.remoteURL,
                    authHeader: authHeader,
                    resumeData: nil,
                    attempt: attempt
                )
                if startForegroundDownload(retryRequest) {
                    return
                }
            }
        }

        if hadAuthorization,
           let original,
           isAuthRefusal || nonArchiveHTML,
           let target = metrics?.firstRedirectTarget ?? redirect?.target,
           target != original.url,
           let from = original.url.flatMap(WebOrigin.init),
           let to = WebOrigin(target),
           from.sharesCredential(with: to)
        {
            try? FileManager.default.removeItem(at: held.stagedURL)
            let followed = redirect?.followed ?? 0
            if followed < Self.maxFollowedRedirects {
                let followUp: URLSessionDownloadTask = lock.withLock {
                    var request = original
                    request.url = target
                    request.mainDocumentURL = Self.addressAskedFor(by: original)
                    let next = ensureSessionLocked().downloadTask(with: request)
                    next.taskDescription = id
                    tasksByID[id] = next
                    idsByTaskIdentifier[next.taskIdentifier] = id
                    attemptsByTaskIdentifier[next.taskIdentifier] = attempt
                    if let originalDownloadRequest {
                        requestsByTaskIdentifier[next.taskIdentifier] = originalDownloadRequest
                    }
                    refusedRedirectsByTaskIdentifier[next.taskIdentifier] = RefusedRedirect(
                        followed: followed + 1
                    )
                    return next
                }
                followUp.resume()
                return
            }

            let reason = (200...299).contains(held.statusCode)
                ? DownloadManager.webPageInsteadOfFileReason
                : "HTTP error \(held.statusCode)"
            handler?(.failed(id: id, attempt: attempt, reason: reason, resumeData: nil))
            return
        }

        handler?(
            .finished(
                id: id,
                attempt: attempt,
                temporaryFileURL: held.stagedURL,
                statusCode: held.statusCode,
                mimeType: held.mimeType
            )
        )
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

/// Result returned by a post-verification hook after an archive is verified and placed on disk.
public enum DownloadPostVerificationOutcome: Sendable, Equatable {
    case completed
    case failed(String)
}

/// Per-download live transfer progress observed by a single active download row.
@MainActor
@Observable
public final class DownloadProgress {
    public internal(set) var bytesReceived: Int64
    public internal(set) var totalBytes: Int64?

    public init(bytesReceived: Int64 = 0, totalBytes: Int64? = nil) {
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
    }
}

/// Manages queued and active comic and EPUB edition downloads with bounded concurrency,
/// ZIP verification before atomic commit, and persistent state via `DownloadStore`.
@MainActor
@Observable
public final class DownloadManager {
    public static let defaultProgressPersistInterval: TimeInterval = 0.75
    public static let defaultProgressPublishInterval: TimeInterval = 0.25
    public nonisolated static let webPageInsteadOfFileReason = "The server sent a web page instead of the file."

    private final class ForegroundNotificationToken: @unchecked Sendable {
        #if os(iOS)
        private let observers: [NSObjectProtocol]

        init(
            onWillEnterForeground: @escaping @Sendable () -> Void,
            onDidEnterBackground: @escaping @Sendable () -> Void
        ) {
            let foreground = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { _ in
                onWillEnterForeground()
            }
            let background = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { _ in
                onDidEnterBackground()
            }
            self.observers = [foreground, background]
        }

        deinit {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }
        #endif
    }

    private struct DownloadMetadata {
        let sourceID: String
        let volumeID: String
        let editionKey: String
        var remoteURL: URL
        var authHeader: SourceAuthorization?
        var mediaKind: MediaKind?
        var directionContext: DirectionContext?
    }

    public private(set) var downloads: [String: DownloadRecord] = [:]
    /// Active, queued, paused, and failed downloads in display order. Byte-count ticks do not
    /// mutate this list, so observers of the active queue do not re-evaluate on progress updates.
    public private(set) var activeQueueRecords: [DownloadRecord] = []
    /// Completed downloads keyed by download ID. Mutated only when the set of completed downloads
    /// or a completed record's metadata changes.
    public private(set) var completedDownloads: [String: DownloadRecord] = [:]
    public private(set) var activeIDs: [String] = []
    public private(set) var queuedIDs: [String] = []
    public let maxConcurrentDownloads: Int
    public let downloadsDirectory: URL
    public let progressPersistInterval: TimeInterval
    public let progressPublishInterval: TimeInterval

    @ObservationIgnored private let downloadStore: DownloadStore
    @ObservationIgnored private let transport: any DownloadTransport
    @ObservationIgnored private let authHeaderProvider: (@Sendable (String) -> SourceAuthorization?)?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var metadataByID: [String: DownloadMetadata] = [:]
    @ObservationIgnored private var liveProgressByID: [String: DownloadProgress] = [:]
    @ObservationIgnored private var activeRecordsByID: [String: DownloadRecord] = [:]
    @ObservationIgnored private var resumeDataByID: [String: Data] = [:]
    @ObservationIgnored private var generationByID: [String: UInt64] = [:]
    @ObservationIgnored private var activeAttemptByID: [String: UInt64] = [:]
    @ObservationIgnored private var reconnectedActiveIDs: Set<String> = []
    @ObservationIgnored private var pendingReconnectionIDs: Set<String> = []
    @ObservationIgnored private var lastProgressPersistAtByID: [String: Date] = [:]
    @ObservationIgnored private var lastProgressPublishAtByID: [String: Date] = [:]
    @ObservationIgnored private var pendingCommitTasksByToken: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeCommitTokenByID: [String: UUID] = [:]
    @ObservationIgnored private var suspendedForBackgroundIDs: [String] = []
    @ObservationIgnored private var pendingForegroundResumeAttemptByID: [String: UInt64] = [:]
    @ObservationIgnored private var foregroundNotificationToken: ForegroundNotificationToken?
    @ObservationIgnored private var staleStagedFileSweep: Task<Void, Never>?
    @ObservationIgnored private var postVerificationHook: (@Sendable (_ record: DownloadRecord, _ mediaKind: MediaKind) async -> DownloadPostVerificationOutcome)?

    public init(
        downloadStore: DownloadStore,
        transport: (any DownloadTransport)? = nil,
        downloadsDirectory: URL? = nil,
        maxConcurrentDownloads: Int = 2,
        progressPersistInterval: TimeInterval = DownloadManager.defaultProgressPersistInterval,
        progressPublishInterval: TimeInterval = DownloadManager.defaultProgressPublishInterval,
        authHeaderProvider: (@Sendable (String) -> SourceAuthorization?)? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        let directory = downloadsDirectory ?? Self.defaultDownloadsDirectory()
        self.downloadStore = downloadStore.resolvingFiles(in: AppFileDirectories(downloads: directory))
        self.transport = transport ?? BackgroundURLSessionTransport()
        self.downloadsDirectory = directory
        self.maxConcurrentDownloads = max(1, maxConcurrentDownloads)
        self.progressPersistInterval = max(0, progressPersistInterval)
        self.progressPublishInterval = max(0, progressPublishInterval)
        self.authHeaderProvider = authHeaderProvider
        self.now = now

        var persistedDownloadingIDs: [String] = []
        if let persisted = try? self.downloadStore.fetchAll() {
            // `fetchAll()` is ordered newest-first; sort oldest-first for FIFO queue restoration.
            let fifoRecords = persisted.sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt < rhs.updatedAt
                }
                return lhs.id < rhs.id
            }
            for record in fifoRecords {
                self.downloads[record.id] = record
                self.syncLiveProgress(for: record)
                if record.state.isCompleted {
                    self.completedDownloads[record.id] = record
                } else if Self.isActiveQueueState(record.state) {
                    self.activeRecordsByID[record.id] = Self.normalizedActiveQueueRecord(record)
                }
                if let remoteURL = record.remoteURL {
                    self.metadataByID[record.id] = DownloadMetadata(
                        sourceID: record.sourceID,
                        volumeID: record.volumeID,
                        editionKey: record.editionKey,
                        remoteURL: remoteURL,
                        authHeader: nil,
                        mediaKind: Self.inferredMediaKind(from: remoteURL),
                        directionContext: record.directionContext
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
            self.activeQueueRecords = Self.sortedActiveQueueRecords(from: self.activeRecordsByID)
        }

        self.transport.setEventHandler { [weak self] event in
            Self.runOnMainActor {
                self?.handleTransportEvent(event)
            }
        }
        self.transport.setBackgroundCommitWaiter { [weak self] in
            await self?.waitForPendingCommits()
        }
        #if os(iOS)
        self.foregroundNotificationToken = ForegroundNotificationToken(
            onWillEnterForeground: { [weak self] in
                Self.runOnMainActor {
                    self?.handleWillEnterForeground()
                }
            },
            onDidEnterBackground: { [weak self] in
                Self.runOnMainActor {
                    self?.handleDidEnterBackground()
                }
            }
        )
        #endif

        if !persistedDownloadingIDs.isEmpty {
            reconcileReconnectedDownloads(persistedDownloadingOrder: persistedDownloadingIDs)
        } else if !queuedIDs.isEmpty {
            drainQueue()
        }
    }

    /// Installs a hook invoked after archive verification, placement, and thumbnail generation,
    /// before a download settles as `.completed`.
    public func setPostVerificationHook(
        _ hook: (@Sendable (_ record: DownloadRecord, _ mediaKind: MediaKind) async -> DownloadPostVerificationOutcome)?
    ) {
        postVerificationHook = hook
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

    /// Removes the files a commit staged beside its destination when the app was ended in the middle of
    /// it. Every other cleanup of them runs in the process that staged them, so they would stay for good.
    ///
    /// The app calls this once, as it builds the manager. It does nothing while a commit is pending, and a
    /// commit that begins while it runs waits for it, so no commit loses a file it has just staged.
    public func removeStaleStagedFiles() {
        removeStaleStagedFiles { Self.removeStagedFiles(leftIn: $0) }
    }

    /// `sweep` is what removes them from the directory it is given. A test holds it back to see who waits.
    func removeStaleStagedFiles(by sweep: @escaping @Sendable (URL) async -> Void) {
        guard staleStagedFileSweep == nil, pendingCommitTasksByToken.isEmpty else { return }
        let downloadsRoot = downloadsDirectory
        staleStagedFileSweep = Task.detached(priority: .utility) {
            await sweep(downloadsRoot)
        }
    }

    /// The endings of the names a commit stages under: `.<UUID>.staging.tmp` for the archive and
    /// `.<UUID>.thumb.tmp` for its cover.
    private nonisolated static let stagedFileSuffixes = [".staging.tmp", ".thumb.tmp"]

    /// Removes every staged file under `downloadsDirectory`, whoever staged it.
    ///
    /// A name has to be a dot, a UUID and one of the staged endings. No archive or cover is named so:
    /// `AppFileDirectories.sanitizePathComponent` never lets a path component begin with a dot.
    nonisolated static func removeStagedFiles(leftIn downloadsDirectory: URL) {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: downloadsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            return
        }
        var stagedFiles: [URL] = []
        for case let fileURL as URL in enumerator {
            let name = fileURL.lastPathComponent
            guard name.hasPrefix("."),
                  let suffix = stagedFileSuffixes.first(where: { name.hasSuffix($0) }),
                  UUID(uuidString: String(name.dropFirst().dropLast(suffix.count))) != nil,
                  let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true
            else {
                continue
            }
            stagedFiles.append(fileURL)
        }
        for fileURL in stagedFiles {
            try? fileManager.removeItem(at: fileURL)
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
    public nonisolated static func sanitizePathComponent(_ raw: String) -> String {
        AppFileDirectories.sanitizePathComponent(raw)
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
        let path = AppFileDirectories.downloadPath(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            fileExtension: fileExtension(for: mediaKind)
        )
        return downloadsDirectory.appendingPathComponent(path, isDirectory: false)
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

    /// Returns the observable live progress box for a single download without observing `downloads`.
    public func liveProgress(for id: String) -> DownloadProgress {
        if let existing = liveProgressByID[id] {
            return existing
        }
        let created = DownloadProgress()
        liveProgressByID[id] = created
        return created
    }

    /// Returns the local cover thumbnail `file://` URL if the completed download's sibling
    /// `.thumb.jpg` file exists on disk.
    public func thumbnailURL(sourceID: String, volumeID: String, editionKey: String) -> URL? {
        let id = Self.downloadID(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)
        guard let record = completedDownloads[id],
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
        let completedRecords = completedDownloads.values
            .filter { $0.volumeID == volumeID }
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

    /// Resumes foreground cookie-gated downloads that yielded when OS background time expired,
    /// and marks in-flight active transfers so a late `.suspended` callback resumes immediately.
    public func handleWillEnterForeground() {
        for id in activeIDs {
            if let attempt = activeAttemptByID[id] {
                pendingForegroundResumeAttemptByID[id] = attempt
            }
        }
        guard !suspendedForBackgroundIDs.isEmpty else { return }
        let toResume = suspendedForBackgroundIDs
        suspendedForBackgroundIDs.removeAll()
        for id in toResume.reversed() {
            guard let record = downloads[id], record.state == .queued else { continue }
            if !queuedIDs.contains(id) {
                queuedIDs.insert(id, at: 0)
            }
        }
        startNextQueuedIfPossible()
    }

    /// Clears pending late-suspension auto-resume markers when leaving the foreground so a later
    /// background expiration parks downloads until the next foreground entry.
    public func handleDidEnterBackground() {
        pendingForegroundResumeAttemptByID.removeAll()
    }

    /// Enqueues an edition download and immediately starts it if concurrency capacity is available.
    @discardableResult
    public func enqueue(
        sourceID: String,
        volumeID: String,
        editionKey: String,
        remoteURL: URL,
        authHeader: SourceAuthorization? = nil,
        mediaKind: MediaKind? = nil,
        directionContext: DirectionContext? = nil
    ) throws -> String {
        let id = Self.downloadID(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)
        let resolvedMediaKind = mediaKind
            ?? metadataByID[id]?.mediaKind
            ?? Self.inferredMediaKind(from: remoteURL)
        let resolvedDirectionContext = directionContext
            ?? downloads[id]?.directionContext
            ?? metadataByID[id]?.directionContext
        let knownURL = metadataByID[id]?.remoteURL
        metadataByID[id] = DownloadMetadata(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            remoteURL: remoteURL,
            authHeader: authHeader,
            mediaKind: resolvedMediaKind,
            directionContext: resolvedDirectionContext
        )

        if activeIDs.contains(id)
            || queuedIDs.contains(id)
            || pendingReconnectionIDs.contains(id)
            || suspendedForBackgroundIDs.contains(id)
        {
            if knownURL != remoteURL {
                // It belongs to the file at the address before.
                resumeDataByID.removeValue(forKey: id)
            }
            if let directionContext, downloads[id]?.directionContext != directionContext {
                try updateDirectionContexts([
                    (
                        sourceID: sourceID,
                        volumeID: volumeID,
                        editionKey: editionKey,
                        directionContext: directionContext
                    ),
                ])
            }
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
            remoteURL: remoteURL,
            directionContext: resolvedDirectionContext
        )
        storeDownloadRecord(DownloadRecord(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            remoteURL: remoteURL,
            state: .queued,
            updatedAt: now(),
            directionContext: resolvedDirectionContext
        ))
        queuedIDs.append(id)

        startNextQueuedIfPossible()
        return id
    }

    /// Updates persisted and in-memory `directionContext` snapshots on existing downloads.
    public func updateDirectionContexts(
        _ updates: [(sourceID: String, volumeID: String, editionKey: String, directionContext: DirectionContext)]
    ) throws {
        guard !updates.isEmpty else { return }
        try downloadStore.updateDirectionContexts(updates)
        for update in updates {
            let id = Self.downloadID(
                sourceID: update.sourceID,
                volumeID: update.volumeID,
                editionKey: update.editionKey
            )
            if var record = downloads[id] {
                record.directionContext = update.directionContext
                storeDownloadRecord(record)
            }
            if var meta = metadataByID[id] {
                meta.directionContext = update.directionContext
                metadataByID[id] = meta
            }
        }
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
        } else if let suspendedIndex = suspendedForBackgroundIDs.firstIndex(of: id) {
            suspendedForBackgroundIDs.remove(at: suspendedIndex)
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
    public func resume(id: String, authHeader: SourceAuthorization? = nil) throws {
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
            suspendedForBackgroundIDs.removeAll { $0 == id }
            if !queuedIDs.contains(id) {
                queuedIDs.append(id)
            }
            startNextQueuedIfPossible()
        default:
            break
        }
    }

    /// A transfer that was stopped for a change of its source.
    private struct StoppedTransfer {
        let generation: UInt64?
        let resumeData: Data?
    }

    /// Changes the address or the credential of a source while none of its transfers is running.
    ///
    /// The system repeats the request of a running transfer by itself when the connection breaks, also
    /// while the app is not running. So every transfer of the source has ended before `save` stores the new
    /// values. `save` must leave the old ones in place when it throws; the transfers then go on as before.
    ///
    /// With a new credential they start again, and go on where they stopped only if their request does not
    /// change. After a move they stay paused, and the waiting ones are paused with them, since the address of
    /// their files is the one from before.
    public func changeSource<Result>(
        _ sourceID: String,
        movesAddress: Bool,
        save: () throws -> Result
    ) async throws -> Result {
        // A transfer that an earlier launch left running may not have been taken up yet.
        let found = await withCheckedContinuation { continuation in
            transport.reconnectActiveDownloads { continuation.resume(returning: $0) }
        }
        var stopped: [String: StoppedTransfer] = [:]
        while true {
            // Another may have been started while the last ones stopped. Nothing may wait between this
            // check and `save`.
            let running = downloads.values.filter { record in
                let isStopped = stopped[record.id].map { $0.generation == generationByID[record.id] } ?? false
                return record.sourceID == sourceID && !isStopped
                    && (isTransferring(record) || found.contains(record.id))
            }
            if running.isEmpty { break }
            let stops = running.map { record in
                (id: record.id, generation: generationByID[record.id], end: Task { await stopTransfer(record.id) })
            }
            for stop in stops {
                stopped[stop.id] = StoppedTransfer(generation: stop.generation, resumeData: await stop.end.value)
            }
        }
        // What ended by itself in the meantime, or was paused or deleted, is left as it is.
        stopped = stopped.filter { id, transfer in
            transfer.generation == generationByID[id] && downloads[id].map(isTransferring) == true
        }
        let result: Result
        do {
            result = try save()
        } catch {
            startAgain(stopped)
            throw error
        }
        if movesAddress {
            // All at once, because a place that becomes free goes to the next download that waits.
            let waiting = queuedIDs.filter { downloads[$0]?.sourceID == sourceID }
            let suspended = suspendedForBackgroundIDs.filter { downloads[$0]?.sourceID == sourceID }
            queuedIDs.removeAll(where: waiting.contains)
            suspendedForBackgroundIDs.removeAll(where: suspended.contains)
            leavePaused(Array(stopped.keys) + waiting + suspended)
        } else {
            startAgain(stopped)
        }
        return result
    }

    /// Whether a request of the download may be under way. A file that has arrived needs no more of them.
    private func isTransferring(_ record: DownloadRecord) -> Bool {
        isDownloadingState(record.state) && activeCommitTokenByID[record.id] == nil
    }

    private func stopTransfer(_ id: String) async -> Data? {
        await withCheckedContinuation { continuation in
            transport.pauseDownload(id: id) { continuation.resume(returning: $0) }
        }
    }

    private func startAgain(_ transfers: [String: StoppedTransfer]) {
        for (id, transfer) in transfers {
            guard let record = downloads[id] else { continue }
            _ = removeActiveTracking(for: id)
            resumeDataByID[id] = transfer.resumeData
            settle(.queued, for: record)
            queuedIDs.insert(id, at: 0)
        }
        startNextQueuedIfPossible()
    }

    private func leavePaused(_ ids: some Sequence<String>) {
        for id in ids {
            guard let record = downloads[id] else { continue }
            _ = removeActiveTracking(for: id)
            bumpGeneration(for: id)
            resumeDataByID.removeValue(forKey: id)
            lastProgressPersistAtByID.removeValue(forKey: id)
            lastProgressPublishAtByID.removeValue(forKey: id)
            settle(.paused, for: record)
        }
        startNextQueuedIfPossible()
    }

    /// Fetches a download from `remoteURL` when it starts or starts again. One that is running goes on.
    ///
    /// Resume data is for the file at the address before, so it is dropped. What a running transfer leaves when it
    /// is paused later is refused by the transport.
    public func move(id: String, to remoteURL: URL) throws {
        guard var record = downloads[id] else { return }
        try downloadStore.updateRemoteURL(
            remoteURL,
            sourceID: record.sourceID,
            volumeID: record.volumeID,
            editionKey: record.editionKey
        )
        record.remoteURL = remoteURL
        storeDownloadRecord(record)
        metadataByID[id]?.remoteURL = remoteURL
        resumeDataByID.removeValue(forKey: id)
        if record.state == .paused {
            // The resume data may still be on its way.
            bumpGeneration(for: id)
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
        suspendedForBackgroundIDs.removeAll { $0 == id }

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
        suspendedForBackgroundIDs.removeAll { $0 == id }
        resumeDataByID.removeValue(forKey: id)
        lastProgressPersistAtByID.removeValue(forKey: id)
        lastProgressPublishAtByID.removeValue(forKey: id)
        _ = try enqueue(
            sourceID: meta.sourceID,
            volumeID: meta.volumeID,
            editionKey: meta.editionKey,
            remoteURL: meta.remoteURL,
            authHeader: meta.authHeader,
            mediaKind: meta.mediaKind,
            directionContext: meta.directionContext ?? downloads[id]?.directionContext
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
        suspendedForBackgroundIDs.removeAll { $0 == id }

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
        let existingDirectionContext = downloads[id]?.directionContext ?? metadataByID[id]?.directionContext
        storeDownloadRecord(DownloadRecord(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            remoteURL: existingRemoteURL,
            state: .remote,
            updatedAt: now(),
            directionContext: existingDirectionContext
        ))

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
                    } else if self.adoptArchiveInPlace(for: record) {
                        continue
                    } else if self.metadata(for: id) != nil {
                        self.lastProgressPublishAtByID.removeValue(forKey: id)
                        try? self.persistState(.queued, for: record)
                        orphanedToRequeue.append(id)
                    } else {
                        self.lastProgressPublishAtByID.removeValue(forKey: id)
                        self.settle(.failed(reason: BackgroundURLSessionTransport.interruptedReason), for: record)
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
            // A provider that has no credential says that the source has none now.
            let resolvedAuthHeader = authHeaderProvider.map { $0(meta.sourceID) } ?? meta.authHeader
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
                updateInMemoryState(state, for: record, timestamp: currentTime, isProgressTick: true)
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

        case let .finished(id, attempt, temporaryFileURL, statusCode, mimeType):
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
                let requested = metadata(for: id)
                let authorization = authHeaderProvider?(record.sourceID) ?? requested?.authHeader
                let refusal = requested.flatMap {
                    authorization?.refusal(statusCode: statusCode, requestedURL: $0.remoteURL)
                }
                settle(.failed(reason: refusal?.localizedDescription ?? "HTTP error \(statusCode)"), for: record)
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
                    case webPage
                    case staged(stagedURL: URL, destination: URL, mediaKind: MediaKind)
                    case failed(String)
                }

                // The sweep removes every staged file it finds, so this commit stages its own after it.
                await self.staleStagedFileSweep?.value

                let prepared: PreparedArchive = await Task.detached(priority: .utility) {
                    let fileManager = FileManager.default
                    guard ZIPVerifier.isValidZIPHeader(at: temporaryFileURL) else {
                        let isWebPage = ZIPVerifier.looksLikeHTML(mimeType: mimeType, fileURL: temporaryFileURL)
                        try? fileManager.removeItem(at: temporaryFileURL)
                        return isWebPage ? .webPage : .invalidZIP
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
                        return .staged(stagedURL: stagedSibling, destination: destination, mediaKind: resolvedKind)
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
                    if case let .staged(stagedURL, _, _) = prepared {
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
                    self.settle(
                        .failed(reason: "Downloaded file failed ZIP archive verification"),
                        for: currentRecord
                    )
                    self.startNextQueuedIfPossible()

                case .webPage:
                    _ = self.removeActiveTracking(for: id)
                    self.lastProgressPersistAtByID.removeValue(forKey: id)
                    self.lastProgressPublishAtByID.removeValue(forKey: id)
                    self.settle(
                        .failed(reason: Self.webPageInsteadOfFileReason),
                        for: currentRecord
                    )
                    self.startNextQueuedIfPossible()

                case let .failed(reason):
                    _ = self.removeActiveTracking(for: id)
                    self.lastProgressPersistAtByID.removeValue(forKey: id)
                    self.lastProgressPublishAtByID.removeValue(forKey: id)
                    self.settle(
                        .failed(reason: "Failed to save download: \(reason)"),
                        for: currentRecord
                    )
                    self.startNextQueuedIfPossible()

                case let .staged(stagedURL, destination, mediaKind):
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

                    switch commitResult {
                    case let .success(byteSize):
                        var settledRecord = latestRecord
                        let outcome: DownloadPostVerificationOutcome
                        if let hook = self.postVerificationHook {
                            outcome = await hook(latestRecord, mediaKind)
                            guard !Task.isCancelled,
                                  let afterHookRecord = self.downloads[id],
                                  (self.generationByID[id] ?? 0) == capturedGeneration,
                                  self.isCurrentTransferEvent(id: id, attempt: attempt, record: afterHookRecord)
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
                            settledRecord = afterHookRecord
                        } else {
                            outcome = .completed
                        }

                        if case .failed = outcome {
                            let thumbURL = Self.thumbnailURL(forArchiveURL: destination)
                            await Task.detached(priority: .utility) {
                                try? FileManager.default.removeItem(at: destination)
                                try? FileManager.default.removeItem(at: thumbURL)
                            }.value
                            guard !Task.isCancelled,
                                  let afterCleanupRecord = self.downloads[id],
                                  (self.generationByID[id] ?? 0) == capturedGeneration,
                                  self.isCurrentTransferEvent(id: id, attempt: attempt, record: afterCleanupRecord)
                            else {
                                return
                            }
                            settledRecord = afterCleanupRecord
                        }

                        _ = self.removeActiveTracking(for: id)
                        self.lastProgressPersistAtByID.removeValue(forKey: id)
                        self.lastProgressPublishAtByID.removeValue(forKey: id)
                        switch outcome {
                        case .completed:
                            self.settle(
                                .completed(localPath: destination.path, byteSize: byteSize),
                                for: settledRecord
                            )
                        case let .failed(reason):
                            self.settle(
                                .failed(reason: reason),
                                for: settledRecord
                            )
                        }
                    case let .failure(error):
                        _ = self.removeActiveTracking(for: id)
                        self.lastProgressPersistAtByID.removeValue(forKey: id)
                        self.lastProgressPublishAtByID.removeValue(forKey: id)
                        self.settle(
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
            // An earlier launch may have put the archive of a reconnected transfer in place.
            if attempt != 0 || !adoptArchiveInPlace(for: record) {
                settle(.failed(reason: reason), for: record)
            }
            startNextQueuedIfPossible()

        case let .suspended(id, attempt, resumeData):
            guard let record = downloads[id],
                  isCurrentTransferEvent(id: id, attempt: attempt, record: record)
            else {
                return
            }
            let shouldResumeImmediately = pendingForegroundResumeAttemptByID[id] == attempt
            _ = removeActiveTracking(for: id)
            lastProgressPersistAtByID.removeValue(forKey: id)
            lastProgressPublishAtByID.removeValue(forKey: id)
            if let resumeData {
                resumeDataByID[id] = resumeData
            }
            settle(.queued, for: record)
            if shouldResumeImmediately {
                if !queuedIDs.contains(id) {
                    queuedIDs.insert(id, at: 0)
                }
                startNextQueuedIfPossible()
            } else if !suspendedForBackgroundIDs.contains(id) {
                suspendedForBackgroundIDs.append(id)
            }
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
        pendingForegroundResumeAttemptByID.removeValue(forKey: id)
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
        timestamp: Date? = nil,
        isProgressTick: Bool = false
    ) {
        var updated = record
        updated.state = state
        updated.updatedAt = timestamp ?? now()
        storeDownloadRecord(updated, isProgressTick: isProgressTick)
    }

    private func storeDownloadRecord(_ record: DownloadRecord, isProgressTick: Bool = false) {
        downloads[record.id] = record
        syncLiveProgress(for: record)
        guard !isProgressTick else { return }

        if record.state.isCompleted {
            if completedDownloads[record.id] != record {
                completedDownloads[record.id] = record
            }
        } else if completedDownloads[record.id] != nil {
            completedDownloads.removeValue(forKey: record.id)
        }

        let didChangeActive: Bool
        if Self.isActiveQueueState(record.state) {
            let normalized = Self.normalizedActiveQueueRecord(record)
            if activeRecordsByID[record.id] != normalized {
                activeRecordsByID[record.id] = normalized
                didChangeActive = true
            } else {
                didChangeActive = false
            }
        } else if activeRecordsByID.removeValue(forKey: record.id) != nil {
            didChangeActive = true
        } else {
            didChangeActive = false
        }

        if didChangeActive {
            activeQueueRecords = Self.sortedActiveQueueRecords(from: activeRecordsByID)
        }
    }

    private func syncLiveProgress(for record: DownloadRecord) {
        let box = liveProgressByID[record.id] ?? {
            let created = DownloadProgress()
            liveProgressByID[record.id] = created
            return created
        }()
        if case let .downloading(bytesReceived, totalBytes) = record.state {
            if box.bytesReceived != bytesReceived {
                box.bytesReceived = bytesReceived
            }
            if box.totalBytes != totalBytes {
                box.totalBytes = totalBytes
            }
        } else {
            if box.bytesReceived != 0 {
                box.bytesReceived = 0
            }
            if box.totalBytes != nil {
                box.totalBytes = nil
            }
        }
    }

    private static func isActiveQueueState(_ state: DownloadState) -> Bool {
        switch state {
        case .queued, .downloading, .paused, .failed:
            return true
        case .remote, .completed:
            return false
        }
    }

    private static func normalizedActiveQueueRecord(_ record: DownloadRecord) -> DownloadRecord {
        guard case .downloading = record.state else { return record }
        var copy = record
        copy.state = .downloading(bytesReceived: 0, totalBytes: nil)
        // Downloading rows sort by ID rather than timestamp, so fixing updatedAt keeps byte ticks
        // from changing activeQueueRecords equality.
        copy.updatedAt = .distantPast
        return copy
    }

    private static func activeQueueSortRank(_ state: DownloadState) -> Int {
        switch state {
        case .downloading: return 0
        case .queued: return 1
        case .paused: return 2
        case .failed: return 3
        case .completed: return 4
        case .remote: return 5
        }
    }

    private static func sortedActiveQueueRecords(from recordsByID: [String: DownloadRecord]) -> [DownloadRecord] {
        recordsByID.values.sorted { lhs, rhs in
            let lhsRank = activeQueueSortRank(lhs.state)
            let rhsRank = activeQueueSortRank(rhs.state)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            if lhsRank == 0 {
                return lhs.id < rhs.id
            }
            return lhs.updatedAt > rhs.updatedAt
        }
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

    /// Records the outcome of a transfer that has ended. The state shown follows it even when the row
    /// cannot be written, as on a full disk: nothing is running that could report it again.
    private func settle(_ state: DownloadState, for record: DownloadRecord) {
        try? downloadStore.updateState(
            sourceID: record.sourceID,
            volumeID: record.volumeID,
            editionKey: record.editionKey,
            state: state
        )
        updateInMemoryState(state, for: record)
    }

    /// Completes a download whose row still says `.downloading` when its archive is in place.
    ///
    /// The archive has to have been put there after the row was last written, or it is the one that the
    /// interrupted transfer was going to replace.
    private func adoptArchiveInPlace(for record: DownloadRecord) -> Bool {
        for mediaKind in [MediaKind.comic, .epub] {
            let archiveURL = destinationURL(
                sourceID: record.sourceID,
                volumeID: record.volumeID,
                editionKey: record.editionKey,
                mediaKind: mediaKind
            )
            guard let values = try? archiveURL.resourceValues(forKeys: [.addedToDirectoryDateKey, .fileSizeKey]),
                  let added = values.addedToDirectoryDate,
                  let byteSize = values.fileSize,
                  // The file system stamps this date itself, so allow a second's difference.
                  added >= record.updatedAt.addingTimeInterval(-1),
                  ZIPVerifier.isValidZIPHeader(at: archiveURL)
            else {
                continue
            }
            settle(.completed(localPath: archiveURL.path, byteSize: Int64(byteSize)), for: record)
            makeCoverIfMissing(for: record.id, archiveURL: archiveURL)
            return true
        }
        return false
    }

    /// Draws the cover of an adopted archive. It counts as a pending commit, because no later launch draws it
    /// once the row is completed.
    private func makeCoverIfMissing(for id: String, archiveURL: URL) {
        let coverURL = Self.thumbnailURL(forArchiveURL: archiveURL)
        guard !FileManager.default.fileExists(atPath: coverURL.path) else { return }
        let token = UUID()
        pendingCommitTasksByToken[token] = Task(priority: .utility) { [weak self] in
            // The sweep removes every staged file it finds, and the cover is staged before it is put in place.
            await self?.staleStagedFileSweep?.value
            await Self.generateCoverThumbnailIfPossible(forArchiveAt: archiveURL)
            guard let self else { return }
            self.pendingCommitTasksByToken.removeValue(forKey: token)
            // A download deleted meanwhile leaves no cover behind. A commit under way makes its own.
            if self.downloads[id]?.state.isCompleted != true, self.activeCommitTokenByID[id] == nil {
                try? FileManager.default.removeItem(at: coverURL)
            }
        }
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
                mediaKind: Self.inferredMediaKind(from: remoteURL),
                directionContext: record.directionContext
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
