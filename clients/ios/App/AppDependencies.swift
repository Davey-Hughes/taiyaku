import AppUI
import CoreModels
import DownloadEngine
import Foundation
import Observation
import Storage
import TaiyakuAPI
import UIKit

/// Bridges UIKit's non-Sendable background URLSession completion closure onto the `MainActor`
/// under Swift 6 strict concurrency.
private final class BackgroundCompletionBox: @unchecked Sendable {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @MainActor
    func invoke() {
        handler()
    }
}

/// Composition root for the iOS application target.
///
/// Owns the persistent on-disk SQLite database, device-local Keychain credential store,
/// background `URLSession` download transport, and `AppEnvironment`.
@MainActor
@Observable
final class AppDependencies {
    static let shared = AppDependencies()

    let backgroundTransport: BackgroundURLSessionTransport
    let keychainStore: KeychainStore

    private(set) var environment: AppEnvironment?
    private(set) var startupError: String?

    private let readingLock: ReadingLock
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private var pendingIncomingURL: URL?

    init(
        sessionIdentifier: String = BackgroundURLSessionTransport.defaultSessionIdentifier,
        keychainService: String = KeychainStore.defaultService,
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) {
        self.backgroundTransport = BackgroundURLSessionTransport(
            sessionIdentifier: sessionIdentifier
        )
        self.keychainStore = KeychainStore(service: keychainService)
        self.readingLock = Self.makeReadingLock(userDefaults: userDefaults)
        self.userDefaults = userDefaults
        self.fileManager = fileManager
        initializeEnvironment()
    }

    /// Made once, at launch, so that the lock follows the App Store even while the database will not open. Only the App
    /// Store version sells anything: every other copy has the lock that never closes, and never calls StoreKit.
    private static func makeReadingLock(userDefaults: UserDefaults) -> ReadingLock {
        guard AppBuildInfo.main.isAppStoreBuild else { return .open }
        let lock = ReadingLock(store: StoreKitPurchaseStore(), userDefaults: userDefaults)
        lock.start()
        return lock
    }

    /// Re-attempts opening the on-disk SQLite store after a startup error.
    func retryInitialization() {
        guard environment == nil else { return }
        initializeEnvironment()
    }

    /// Routes an incoming deep-link URL to `AppEnvironment`, queuing cold-launch `taiyaku://`
    /// URLs until environment initialization succeeds.
    func handleIncomingURL(_ url: URL) {
        if let environment {
            environment.handleIncomingURL(url)
            return
        }
        guard url.scheme?.lowercased() == "taiyaku" else { return }
        pendingIncomingURL = url
    }

    /// Forwards UIKit background URLSession wakeup events to `BackgroundURLSessionTransport`.
    func handleEventsForBackgroundURLSession(
        identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard environment != nil, identifier == backgroundTransport.sessionIdentifier else {
            completionHandler()
            return
        }
        let box = BackgroundCompletionBox(completionHandler)
        backgroundTransport.handleEventsForBackgroundURLSession {
            Task { @MainActor in
                box.invoke()
            }
        }
    }

    /// Reconciles local store state, resumes queued downloads, flushes pending progress and
    /// reading-direction syncs, and triggers a throttled remote catalog refresh whenever the app
    /// enters the foreground `.active` scene phase.
    func handleSceneDidBecomeActive() {
        backgroundTransport.clearPendingBackgroundFinishIfNeeded()
        guard let environment else { return }
        environment.reloadFromStore()
        environment.downloadManager.handleWillEnterForeground()
        environment.downloadManager.drainQueue()
        Task { @MainActor [weak self] in
            // The app can have left again before this runs. The refreshes that wait for it would then go on while it is
            // away, until the next time it leaves.
            guard UIApplication.shared.applicationState != .background else { return }
            await self?.environment?.handleForegroundActivation()
        }
    }

    // MARK: - Private Setup

    private func initializeEnvironment() {
        do {
            let appSupportURL = try applicationSupportDirectory()
            let databaseURL = appSupportURL.appendingPathComponent("taiyaku.sqlite", isDirectory: false)
            let downloadsURL = appSupportURL.appendingPathComponent("Downloads", isDirectory: true)
            let localLibraryURL = appSupportURL.appendingPathComponent("LocalLibrary", isDirectory: true)

            try fileManager.createDirectory(at: downloadsURL, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: localLibraryURL, withIntermediateDirectories: true)
            excludeFromBackup(downloadsURL)

            let database = try DatabaseManager.onDisk(url: databaseURL)
            let catalogStore = CatalogStore(database: database)
            let downloadStore = DownloadStore(database: database)
            let keychain = keychainStore
            let downloadManager = DownloadManager(
                downloadStore: downloadStore,
                transport: backgroundTransport,
                downloadsDirectory: downloadsURL,
                authHeaderProvider: { sourceID in
                    guard let sources = try? catalogStore.fetchSources(),
                          let source = sources.first(where: { $0.id == sourceID }),
                          source.kind != .local
                    else {
                        return nil
                    }
                    let header = source.authRef.flatMap {
                        try? keychain.credentials(for: $0)?.authorizationHeaderValue
                    }
                    return SourceAuthorization(
                        headerValue: header,
                        sourceURL: source.baseURL,
                        keepsCookies: true
                    )
                }
            )
            downloadManager.removeStaleStagedFiles()

            let environment = AppEnvironment(
                database: database,
                downloadManager: downloadManager,
                credentials: keychainStore,
                localStorageDirectory: localLibraryURL,
                userDefaults: userDefaults,
                readingLock: readingLock
            )
            if #available(iOS 26.0, *), let bundleID = Bundle.main.bundleIdentifier {
                environment.allowBackgroundRefresh(through: ContinuedProcessing(bundleID: bundleID))
            }
            self.environment = environment
            self.startupError = nil
            if let pendingURL = pendingIncomingURL {
                pendingIncomingURL = nil
                environment.handleIncomingURL(pendingURL)
            }
        } catch {
            self.environment = nil
            self.startupError = error.localizedDescription
        }
    }

    private func applicationSupportDirectory() throws -> URL {
        let base = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        try fileManager.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func excludeFromBackup(_ url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }
}

/// UIKit application delegate adaptor forwarding background `URLSession` events to `AppDependencies`.
@MainActor
final class TaiyakuAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        AppDependencies.shared.handleEventsForBackgroundURLSession(
            identifier: identifier,
            completionHandler: completionHandler
        )
    }
}
