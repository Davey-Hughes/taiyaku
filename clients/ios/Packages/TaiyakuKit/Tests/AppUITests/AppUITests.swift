import CryptoKit
import Foundation
import Testing
import UniformTypeIdentifiers
import ZIPFoundation
@testable import AppUI
import ArchiveReader
import CoreModels
import DownloadEngine
import OPDSClient
import Storage
import TaiyakuAPI

private final class CapturingTransport: DownloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (DownloadTransportEvent) -> Void)?
    private var _startedRequests: [DownloadRequest] = []

    var startedRequests: [DownloadRequest] {
        lock.withLock { _startedRequests }
    }

    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func startDownload(_ request: DownloadRequest) {
        lock.withLock { _startedRequests.append(request) }
    }

    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {
        completion(nil)
    }

    func cancelDownload(id: String) {}
}

private final class MockProgressURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var recordedSlots: [Int] = []
    nonisolated(unsafe) private static var delayNanoseconds: UInt64 = 0

    private static let sidecarJSON = """
    {
      "taiyaku": 1,
      "work": { "title": "Vol 1", "reading": "rtl" },
      "editions": {
        "jp": { "label": "JP", "members": [{ "path": "jp.cbz", "sha256": "jp", "pages": 20 }], "spreads": [] }
      },
      "hub": "jp",
      "alignments": []
    }
    """

    static func reset(delayNanoseconds: UInt64 = 0) {
        lock.withLock {
            recordedSlots = []
            self.delayNanoseconds = delayNanoseconds
        }
    }

    static func snapshotSlots() -> [Int] {
        lock.withLock { recordedSlots }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        if request.httpMethod == "GET" {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(Self.sidecarJSON.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let body = readBody(from: request)
        let delay = Self.lock.withLock { Self.delayNanoseconds }

        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(Int(delay))) { [weak self] in
            guard let self else { return }
            if let body,
               let payload = try? JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: body)
            {
                Self.lock.withLock {
                    Self.recordedSlots.append(payload.slot)
                }
            }
            let response = HTTPURLResponse(
                url: self.request.url!,
                statusCode: 204,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    private func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 1024
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: bufferSize)
            if count > 0 {
                data.append(buffer, count: count)
            } else {
                break
            }
        }
        return data
    }
}

@Suite("AppUITests", .serialized)
struct AppUITests {
    @Test("Editing a Basic-auth source preserves saved password when password field is empty")
    func testBasicAuthEditPreservesSavedPassword() {
        let existing = SourceCredentials.basic(username: "alice", password: "s3cr3t-password")

        // Unchanged username + empty password preserves existing credentials without replacing.
        let unchanged = SourceCredentialResolver.resolve(
            mode: .basic,
            apiKey: "",
            username: "alice",
            password: "",
            existing: existing
        )
        #expect(unchanged.shouldReplace == false)
        #expect(unchanged.effectiveCredentials == existing)

        // Updated username + empty password reuses saved password instead of overwriting with "".
        let renamedUser = SourceCredentialResolver.resolve(
            mode: .basic,
            apiKey: "",
            username: "bob",
            password: "",
            existing: existing
        )
        #expect(renamedUser.shouldReplace == true)
        #expect(renamedUser.effectiveCredentials == .basic(username: "bob", password: "s3cr3t-password"))

        // Explicit new password replaces stored password.
        let newPassword = SourceCredentialResolver.resolve(
            mode: .basic,
            apiKey: "",
            username: "alice",
            password: "new-password",
            existing: existing
        )
        #expect(newPassword.shouldReplace == true)
        #expect(newPassword.effectiveCredentials == .basic(username: "alice", password: "new-password"))

        // Switching to None explicitly clears credentials.
        let cleared = SourceCredentialResolver.resolve(
            mode: .none,
            apiKey: "",
            username: "alice",
            password: "",
            existing: existing
        )
        #expect(cleared.shouldReplace == true)
        #expect(cleared.effectiveCredentials == nil)

        // API key preservation when left blank on edit.
        let existingKey = SourceCredentials.apiKey("tyk_original")
        let keptKey = SourceCredentialResolver.resolve(
            mode: .apiKey,
            apiKey: "",
            username: "",
            password: "",
            existing: existingKey
        )
        #expect(keptKey.shouldReplace == false)
        #expect(keptKey.effectiveCredentials == existingKey)
    }

    @Test("Switching from API key to Basic auth with empty fields clears the old API key")
    func testSwitchAPIKeyToBasicWithEmptyFieldsClearsCredentials() {
        let existingKey = SourceCredentials.apiKey("tyk_old_secret")

        let switchedEmpty = SourceCredentialResolver.resolve(
            mode: .basic,
            apiKey: "",
            username: "   ",
            password: "",
            existing: existingKey
        )
        #expect(switchedEmpty.effectiveCredentials == nil)
        #expect(switchedEmpty.shouldReplace == true)

        // Switching from nil to Basic auth with empty fields still yields nil + shouldReplace == true.
        let fromNil = SourceCredentialResolver.resolve(
            mode: .basic,
            apiKey: "",
            username: "",
            password: "",
            existing: nil
        )
        #expect(fromNil.effectiveCredentials == nil)
        #expect(fromNil.shouldReplace == true)

        // Preserving existing Basic credentials with both fields empty remains unchanged.
        let existingBasic = SourceCredentials.basic(username: "alice", password: "pw")
        let preservedBasic = SourceCredentialResolver.resolve(
            mode: .basic,
            apiKey: "",
            username: "",
            password: "",
            existing: existingBasic
        )
        #expect(preservedBasic.effectiveCredentials == existingBasic)
        #expect(preservedBasic.shouldReplace == false)
    }

    @Test("Non-ASCII local CBZ filenames produce distinct seriesIDs and storage directories")
    @MainActor
    func testNonASCIILocalCBZImportDoesNotCollide() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cbz1 = tempRoot.appendingPathComponent("よつばと! 01.cbz")
        let cbz2 = tempRoot.appendingPathComponent("ワンピース 01.cbz")
        try makeMinimalCBZ(at: cbz1)
        try makeMinimalCBZ(at: cbz2)

        let db = try DatabaseManager.inMemory()
        let storageDir = tempRoot.appendingPathComponent("LocalStorage", isDirectory: true)
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            localStorageDirectory: storageDir,
            userDefaults: defaults
        )

        let imported = try await env.importLocalCBZFiles([cbz1, cbz2])
        #expect(imported.importedCount == 2)
        #expect(env.series.count == 2)

        let seriesIDs = Set(env.series.map(\.id))
        #expect(seriesIDs.count == 2)

        let seriesTitles = Set(env.series.map(\.title))
        #expect(seriesTitles == Set(["よつばと! 01", "ワンピース 01"]))

        var archivePaths = Set<String>()
        for series in env.series {
            let volumes = try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: false)
            #expect(volumes.count == 1)
            if let path = volumes[0].editions.first?.remoteURL?.path {
                archivePaths.insert(path)
                #expect(FileManager.default.fileExists(atPath: path))
            }
        }
        #expect(archivePaths.count == 2)
    }

    @Test("Resuming a paused persisted download after relaunch supplies fresh Authorization header")
    @MainActor
    func testResumePausedDownloadReattachesAuthHeader() throws {
        let db = try DatabaseManager.inMemory()
        let catalogStore = CatalogStore(database: db)
        let downloadStore = DownloadStore(database: db)

        let source = Source(
            id: "taiyaku-1",
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://taiyaku.example.com"),
            authRef: "source.taiyaku-1"
        )
        try catalogStore.upsertSources([source])

        let remoteURL = URL(string: "https://taiyaku.example.com/api/works/vol-1/jp/download")!
        try downloadStore.enqueue(
            sourceID: source.id,
            volumeID: "vol-1",
            editionKey: "jp",
            remoteURL: remoteURL
        )
        try downloadStore.updateState(
            sourceID: source.id,
            volumeID: "vol-1",
            editionKey: "jp",
            state: .paused
        )

        // Simulate fresh app launch: DownloadManager reloads paused row with authHeader == nil.
        let transport = CapturingTransport()
        let manager = DownloadManager(downloadStore: downloadStore, transport: transport)
        let creds = InMemoryCredentialProvider(initial: [
            "source.taiyaku-1": .apiKey("tyk_test_secret"),
        ])
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            downloadManager: manager,
            credentials: creds,
            userDefaults: defaults
        )

        let id = DownloadManager.downloadID(sourceID: source.id, volumeID: "vol-1", editionKey: "jp")
        let record = try #require(manager.record(for: id))
        try env.resumeDownload(record: record)

        #expect(transport.startedRequests.count == 1)
        #expect(transport.startedRequests[0].authHeader?.headerValue == SourceCredentials.apiKey("tyk_test_secret").authorizationHeaderValue)
    }

    @Test("Rapid saveProgress debounces remote PUTs and avoids mid-swipe dataVersion reloads")
    @MainActor
    func testSaveProgressDebouncesAndAvoidsMidSwipeReload() async throws {
        MockProgressURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockProgressURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let catalogStore = CatalogStore(database: db)
        let source = Source(
            id: "taiyaku-1",
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://taiyaku.example.com"),
            authRef: "source.taiyaku-1"
        )
        try catalogStore.upsertSources([source])
        let series = Series(id: "s1", sourceID: source.id, title: "Test Series", volumeCount: 1, unreadCount: 1)
        let edition = Edition(id: "v1:jp", key: "jp", label: "JP", pageCount: 20, isDefault: true, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: source.id, seriesID: "s1", title: "Vol 1", editions: [edition])
        try catalogStore.upsertCatalog(sourceID: source.id, series: [series], volumes: [volume], editions: [edition])

        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            credentials: InMemoryCredentialProvider(initial: ["source.taiyaku-1": .apiKey("tyk_123")]),
            userDefaults: defaults,
            urlSession: session,
            progressSyncDebounceInterval: .milliseconds(60)
        )

        let versionBeforeSwipes = env.dataVersion

        // Simulate rapid page swipes 1 -> 2 -> 3 -> 4 -> 5.
        for page in 1...5 {
            env.saveProgress(
                ReadingProgress(volumeID: "v1", editionKey: "jp", pageIndex: page, totalPages: 20),
                sourceID: source.id,
                seriesID: "s1",
                refreshUI: false,
                debounceSync: true
            )
        }

        // Mid-swipe: no full reloadFromStore() churn occurred, yet SQLite already holds page 5.
        #expect(env.dataVersion == versionBeforeSwipes)
        let stored = try env.progressStore.fetchProgress(volumeID: "v1", editionKey: "jp")
        #expect(stored?.pageIndex == 5)

        // Wait for debounced remote sync — only the latest slot (5) should be PUT.
        await env.waitForPendingProgressSyncs()
        #expect(MockProgressURLProtocol.snapshotSlots() == [5])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Finishing reader session refreshes continueReading and bumps dataVersion once.
        env.finishReaderSession(seriesID: "s1")
        #expect(env.dataVersion == versionBeforeSwipes + 1)
        #expect(env.continueReading.first?.id == "v1")
        #expect(env.continueReading.first?.progress?.pageIndex == 5)
    }

    @Test("CoverImageCacheKey changes on credential update without exposing secret")
    func testCoverImageCacheKeyFingerprintsCredentials() {
        let url = URL(string: "https://taiyaku.example.com/api/cover/1")!
        let secretA = SourceCredentials.apiKey("tyk_secret_alpha").authorizationHeaderValue
        let authA = SourceAuthorization(headerValue: secretA, sourceURL: url)
        let authB = SourceAuthorization(
            headerValue: SourceCredentials.apiKey("tyk_secret_beta").authorizationHeaderValue,
            sourceURL: url
        )

        let idNone = CoverImageCacheKey.taskIdentifier(url: url, authHeader: nil)
        let idA = CoverImageCacheKey.taskIdentifier(url: url, authHeader: authA)
        let idB = CoverImageCacheKey.taskIdentifier(url: url, authHeader: authB)

        #expect(idNone != idA)
        #expect(idA != idB)
        #expect(!idA.contains("tyk_secret_alpha"))
        #expect(!idA.contains(secretA))

        let keyA = CoverImageCacheKey.cacheKey(url: url, authHeader: authA)
        let keyB = CoverImageCacheKey.cacheKey(url: url, authHeader: authB)
        #expect(keyA != nil)
        #expect(keyA != keyB)
        #expect(CoverImageCacheKey.cacheKey(url: nil, authHeader: authA) == nil)
    }

    @Test("CoverImageRequestBuilder bypasses URLCache and attaches Authorization header only when non-empty")
    func testCoverImageRequestBuilderBypassesURLCacheAndSetsAuthHeader() {
        let url = URL(string: "https://taiyaku.example.com/api/cover/42")!
        let headerValue = SourceCredentials.apiKey("tyk_cover_secret_\(UUID().uuidString)").authorizationHeaderValue
        let auth = SourceAuthorization(headerValue: headerValue, sourceURL: url)
        let noCredential = SourceAuthorization(headerValue: "", sourceURL: url)

        let authed = CoverImageRequestBuilder.makeRequest(url: url, authHeader: auth)
        #expect(authed.url == url)
        #expect(authed.httpMethod == "GET")
        #expect(authed.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(authed.value(forHTTPHeaderField: "Authorization") == headerValue)
        #expect(authed.httpShouldHandleCookies == true)

        let unauthed = CoverImageRequestBuilder.makeRequest(url: url, authHeader: nil)
        #expect(unauthed.httpMethod == "GET")
        #expect(unauthed.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(unauthed.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(unauthed.httpShouldHandleCookies == false)

        let emptyAuth = CoverImageRequestBuilder.makeRequest(url: url, authHeader: noCredential)
        #expect(emptyAuth.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(emptyAuth.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(emptyAuth.httpShouldHandleCookies == false)

        #expect(CoverImageRequestBuilder.session.configuration.urlCache == nil)
        #expect(CoverImageRequestBuilder.session.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
        #expect(CoverImageRequestBuilder.session.configuration.httpShouldSetCookies == false)
        #expect(CoverImageRequestBuilder.session.configuration.httpCookieAcceptPolicy == .never)
        #expect(CoverImageRequestBuilder.session.configuration.httpCookieStorage == nil)

        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: auth) }
        #expect(CoverImageRequestBuilder.session(for: auth) === AuthenticatedSessionPool.shared.session(for: auth))
        #expect(CoverImageRequestBuilder.session(for: nil) === CoverImageRequestBuilder.session)
        #expect(CoverImageRequestBuilder.session(for: noCredential) === CoverImageRequestBuilder.session)
    }

    @Test("Indexed OPDS volumes stream online via readingOrder, PSE, or manifest hydration and reset completed pages")
    @MainActor
    func testIndexedOPDSVolumesStreamOnlineAndResetCompleted() async throws {
        let host = "opds-stream-\(UUID().uuidString.lowercased()).local"
        let pageBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02, 0x03])
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/manifest.json" {
                let json = """
                {
                  "metadata": { "title": "Manifest Book", "identifier": "pub-manifest", "numberOfPages": 2 },
                  "readingOrder": [
                    { "href": "/m/0.png", "type": "image/png" },
                    { "href": "/m/1.png", "type": "image/png" }
                  ]
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/divina+json"])!,
                    Data(json.utf8)
                )
            }
            if url.path.hasPrefix("/m/") || url.path.hasPrefix("/pse/") || url.path.hasPrefix("/order/") {
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic dXNlcjpwYXNz")
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!,
                    pageBytes
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let creds = InMemoryCredentialProvider(initial: [
            "source.opds-1": .basic(username: "user", password: "pass"),
        ])
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            credentials: creds,
            userDefaults: defaults,
            urlSession: session
        )
        let source = Source(
            id: "opds-1",
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://\(host)/opds/v2/catalog")!,
            authRef: "source.opds-1"
        )
        try env.catalogStore.upsertSources([source])

        let pseEdition = Edition(
            id: "opds-1:vol:pse:default",
            key: "default",
            label: "CBZ",
            pageCount: 5,
            isDefault: true,
            volumeID: "opds-1:vol:pse",
            remoteURL: URL(string: "https://\(host)/dl/pse.cbz")!,
            streamMetadata: OPDSStreamMetadata(
                pseStreamTemplate: "https://\(host)/pse/{pageNumber}",
                psePageCount: 5,
                pseZeroBased: true
            )
        )
        let pseVol = Volume(id: "opds-1:vol:pse", sourceID: source.id, seriesID: "opds-1:ser:1", title: "PSE", editions: [pseEdition])

        let manifestEdition = Edition(
            id: "opds-1:vol:man:default",
            key: "default",
            label: "CBZ",
            pageCount: 0,
            isDefault: true,
            volumeID: "opds-1:vol:man",
            remoteURL: URL(string: "https://\(host)/dl/man.cbz")!,
            streamMetadata: OPDSStreamMetadata(manifestURL: URL(string: "https://\(host)/manifest.json")!)
        )
        let manVol = Volume(id: "opds-1:vol:man", sourceID: source.id, seriesID: "opds-1:ser:1", title: "Manifest", editions: [manifestEdition])

        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "opds-1:ser:1", sourceID: source.id, title: "Series 1")],
            volumes: [pseVol, manVol],
            editions: [pseEdition, manifestEdition]
        )
        env.reloadFromStore()

        // Direct PSE streaming via makePageProvider without downloading archive.
        let pseProvider = env.makePageProvider(for: pseVol, edition: pseEdition)
        #expect(pseProvider is OPDSRemotePageProvider)
        #expect(pseProvider?.pageCount == 5)
        #expect(try await pseProvider?.pageData(at: 2) == pageBytes)

        // Manifest-only OPDS volume hydrates asynchronously then provides OPDSRemotePageProvider.
        #expect(env.makePageProvider(for: manVol, edition: manifestEdition) == nil)
        let hydratedEdition = try await env.hydrateOPDSManifest(for: manVol, edition: manifestEdition)
        #expect(hydratedEdition.pageCount == 2)
        let hydratedProvider = env.makePageProvider(for: manVol, edition: hydratedEdition)
        #expect(hydratedProvider is OPDSRemotePageProvider)
        #expect(hydratedProvider?.pageCount == 2)
        #expect(try await hydratedProvider?.pageData(at: 1) == pageBytes)

        // openOPDSPublication resets initialPage to 0 when saved progress is completed.
        let completedPubID = "pub-completed"
        let completedVolID = "\(source.id):vol:\(completedPubID)"
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: completedVolID, editionKey: "default", pageIndex: 11, totalPages: 12, isCompleted: true),
            needsSync: false
        )
        let pub = OPDSPublication(
            id: completedPubID,
            title: "Completed OPDS",
            pageCount: 12,
            links: [
                OPDSLink(
                    href: URL(string: "https://\(host)/pse/%7BpageNumber%7D")!,
                    hrefTemplate: "https://\(host)/pse/{pageNumber}",
                    type: "image/jpeg",
                    rels: ["http://vaemendis.net/opds-pse/stream"],
                    templated: true,
                    pageCount: 12
                ),
            ]
        )
        try await env.openOPDSPublication(pub, source: source)
        #expect(env.activeReaderSession?.initialPage == 0)
    }

    @Test("Taiyaku two-way reconciliation, spread slots, completion end observation, and multi-server isolation")
    @MainActor
    func testTaiyakuReconciliationAndMultiServerIsolation() async throws {
        let host = "taiyaku-sync-\(UUID().uuidString.lowercased()).local"
        let putPayloads = AppUITestBox<[TaiyakuPutProgressRequestDTO]>([])
        let requestedPaths = AppUITestBox<[String]>([])

        let sidecarJSON = """
        {
          "taiyaku": 1,
          "work": { "title": "Shared Work", "reading": "rtl" },
          "editions": {
            "raw": {
              "label": "Japanese Edition",
              "members": [{ "path": "raw.cbz", "sha256": "deadbeef", "pages": 10 }],
              "spreads": [4]
            },
            "novel": {
              "label": "Bonus Novel",
              "members": [{ "path": "novel.epub", "sha256": "epubhash", "pages": 120 }],
              "spreads": [],
              "book": true
            }
          },
          "hub": "raw",
          "alignments": []
        }
        """

        let progressJSON = AppUITestBox<String>("""
        {
          "positions": [
            { "edition": "raw", "slot": 6, "updated": "2026-12-13 04:00:00" }
          ]
        }
        """)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            requestedPaths.modify { $0.append("\(request.httpMethod ?? "GET") \(url.path)") }
            if request.httpMethod == "GET" && url.path == "/api/works/shared-slug" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(sidecarJSON.utf8)
                )
            }
            if request.httpMethod == "GET" && url.path == "/api/works/shared-slug/progress" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(progressJSON.get().utf8)
                )
            }
            if request.httpMethod == "PUT" && url.path == "/api/works/shared-slug/progress" {
                if let body = AppUITestURLProtocol.readBody(from: request),
                   let dto = try? JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: body)
                {
                    putPayloads.modify { $0.append(dto) }
                }
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            userDefaults: defaults,
            urlSession: session,
            progressSyncDebounceInterval: .milliseconds(20)
        )
        let sourceA = Source(id: "src-a", kind: .taiyaku, name: "Alpha", baseURL: URL(string: "https://\(host)")!)
        let sourceB = Source(id: "src-b", kind: .taiyaku, name: "Beta", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([sourceA, sourceB])

        let volAID = TaiyakuClient.volumeID(sourceID: sourceA.id, slug: "shared-slug")
        let volBID = TaiyakuClient.volumeID(sourceID: sourceB.id, slug: "shared-slug")
        let edA = Edition(id: TaiyakuClient.editionID(sourceID: sourceA.id, slug: "shared-slug", key: "raw"), key: "raw", label: "Raw", pageCount: 0, isDefault: true, volumeID: volAID)
        let leakedBookEd = Edition(id: TaiyakuClient.editionID(sourceID: sourceA.id, slug: "shared-slug", key: "novel"), key: "novel", label: "Novel", pageCount: 0, isDefault: false, mediaKind: .comic, volumeID: volAID)
        let edB = Edition(id: TaiyakuClient.editionID(sourceID: sourceB.id, slug: "shared-slug", key: "raw"), key: "raw", label: "Raw", pageCount: 10, isDefault: true, volumeID: volBID)

        let volA = Volume(id: volAID, sourceID: sourceA.id, seriesID: "src-a:series:1", title: "Shared A", editions: [edA, leakedBookEd])
        let volB = Volume(id: volBID, sourceID: sourceB.id, seriesID: "src-b:series:1", title: "Shared B", editions: [edB])
        try env.catalogStore.upsertCatalog(
            sourceID: sourceA.id,
            series: [Series(id: "src-a:series:1", sourceID: sourceA.id, title: "Alpha Series")],
            volumes: [volA],
            editions: [edA, leakedBookEd]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: sourceB.id,
            series: [Series(id: "src-b:series:1", sourceID: sourceB.id, title: "Beta Series")],
            volumes: [volB],
            editions: [edB]
        )
        env.reloadFromStore()

        // 1. Remote slot 6 (after spread page 4) reconciles to pageIndex 5 when no local progress exists,
        //    and leaked EPUB edition (`book: true`) is filtered out of v1 comic editions!
        let prep1 = try await env.prepareTaiyakuReader(for: volA, currentEditions: [edA, leakedBookEd])
        #expect(prep1.resolvedEditionKey == "raw")
        #expect(prep1.resolvedPageIndex == 5)
        #expect(prep1.comicEditions.map(\.key) == ["raw"])
        #expect(try env.progressStore.fetchProgress(volumeID: volAID, editionKey: "raw")?.pageIndex == 5)
        // Server B has zero progress leakage from Server A.
        #expect(try env.progressStore.fetchProgress(volumeID: volBID, editionKey: "raw") == nil)
        // Routes always use raw slug (`shared-slug`), never namespaced ID.
        #expect(requestedPaths.get().allSatisfy { !$0.contains("src-a:work:") })

        // 2. Newer local progress wins over older remote progress.
        let newerLocalDate = Date(timeIntervalSince1970: 2_000_000_000) // year 2033 > 2026
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: volAID, editionKey: "raw", pageIndex: 8, totalPages: 10, isCompleted: false, updatedAt: newerLocalDate),
            needsSync: false
        )
        let prep2 = try await env.prepareTaiyakuReader(for: volA, currentEditions: prep1.comicEditions)
        #expect(prep2.resolvedPageIndex == 8)

        // 3. Completed server position resets resolvedPageIndex to 0 while preserving completion.
        progressJSON.set("""
        {
          "positions": [
            {
              "edition": "raw",
              "slot": 10,
              "updated": "2099-01-01 00:00:00",
              "end": { "kind": "comic", "at": { "sha256": "deadbeef", "nth": 0, "page": 9 } }
            }
          ]
        }
        """)
        let prep3 = try await env.prepareTaiyakuReader(for: volA, currentEditions: prep1.comicEditions)
        #expect(prep3.resolvedPageIndex == 0)
        #expect(try env.progressStore.fetchProgress(volumeID: volAID, editionKey: "raw")?.isCompleted == true)

        // 4. markVolume(completed: true) on a volume with pageCount == 0 hydrates detail and sends final spread slot + `end` observation!
        let zeroCountVol = Volume(
            id: volBID,
            sourceID: sourceB.id,
            seriesID: "src-b:series:1",
            title: "Shared B",
            editions: [Edition(id: edB.id, key: "raw", label: "Raw", pageCount: 0, isDefault: true, volumeID: volBID)]
        )
        env.markVolume(zeroCountVol, completed: true)
        await env.waitForPendingProgressSyncs()

        let sent = try #require(putPayloads.get().last)
        #expect(sent.edition == "raw")
        #expect(sent.slot == 10) // 10 pages with spread at page 4 -> 11 slots (0...10)
        #expect(sent.at == TaiyakuMemberPageDTO(sha256: "deadbeef", nth: 0, page: 9, half: nil))
        #expect(sent.end == TaiyakuEndObservationDTO(kind: "comic", at: sent.at))
        let repairedLocal = try #require(try env.progressStore.fetchProgress(volumeID: volBID, editionKey: "raw"))
        #expect(repairedLocal.totalPages == 10)
        #expect(repairedLocal.pageIndex == 9)
        #expect(repairedLocal.isCompleted == true)
    }

    @Test("OPDS refresh recalculates unreadCount, catalog sync prunes deletions, and errors surface cleanly")
    @MainActor
    func testOPDSUnreadRefreshCatalogPruningAndOfflineErrors() async throws {
        let host = "opds-refresh-\(UUID().uuidString.lowercased()).local"
        let opdsFeedV1 = """
        {
          "metadata": { "title": "OPDS Catalog" },
          "publications": [
            {
              "metadata": { "identifier": "b1", "title": "Manga Vol. 1", "belongsTo": { "series": { "name": "Manga", "identifier": "s1", "position": 1 } } },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/b1.cbz", "type": "application/vnd.comicbook+zip" }]
            },
            {
              "metadata": { "identifier": "b2", "title": "Manga Vol. 2", "belongsTo": { "series": { "name": "Manga", "identifier": "s1", "position": 2 } } },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/b2.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """
        let opdsFeedV2 = """
        {
          "metadata": { "title": "OPDS Catalog" },
          "publications": [
            {
              "metadata": { "identifier": "b1", "title": "Manga Vol. 1", "belongsTo": { "series": { "name": "Manga", "identifier": "s1", "position": 1 } } },
              "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/b1.cbz", "type": "application/vnd.comicbook+zip" }]
            }
          ]
        }
        """
        let feedBody = AppUITestBox(opdsFeedV1)
        let shouldFail = AppUITestBox(false)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if shouldFail.get() {
                throw URLError(.notConnectedToInternet)
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(feedBody.get().utf8)
            )
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        env.opdsCrawlPatience = .withoutPauses
        let opdsSource = Source(id: "opds-1", kind: .opds, name: "Komga", baseURL: URL(string: "https://\(host)/opds")!)
        try env.catalogStore.upsertSources([opdsSource])
        env.reloadFromStore()

        // Mark b1 completed BEFORE refreshing OPDS; refresh should set volumeCount=2, unreadCount=1 (not 0!).
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: "opds-1:vol:b1", editionKey: "default", pageIndex: 10, totalPages: 10, isCompleted: true),
            needsSync: false
        )
        try await env.refreshSource(opdsSource)
        #expect(env.series.count == 1)
        #expect(env.series[0].volumeCount == 2)
        #expect(env.series[0].unreadCount == 1)

        // The second refresh in a row where b2 was deleted on server prunes b2 locally.
        feedBody.set(opdsFeedV2)
        try await env.refreshSource(opdsSource)
        #expect(env.series[0].volumeCount == 2)
        try await env.refreshSource(opdsSource)
        let remainingVols = try env.catalogStore.fetchVolumes(seriesID: env.series[0].id, includeEPUB: false)
        #expect(remainingVols.map(\.id) == ["opds-1:vol:b1"])

        // Offline sync failure of an OPDS source surfaces as a notice, not as an alert.
        shouldFail.set(true)
        await env.refreshSourceReportingError(opdsSource)
        #expect(env.refreshNotices(for: .all).map(\.title) == ["“Komga” could not be refreshed"])
        #expect(env.lastErrorMessage == nil)

        // Offline prepareTaiyakuReader with pageCount == 0 throws instead of silently returning empty.
        let offlineTaiyaku = Source(id: "tyk-off", kind: .taiyaku, name: "Offline", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([offlineTaiyaku])
        let offlineVol = Volume(
            id: "tyk-off:work:w1",
            sourceID: offlineTaiyaku.id,
            seriesID: "tyk-off:series:1",
            title: "Offline Work",
            editions: [Edition(id: "tyk-off:work:w1:raw", key: "raw", label: "Raw", pageCount: 0, isDefault: true, volumeID: "tyk-off:work:w1")]
        )
        env.reloadFromStore()
        await #expect(throws: Error.self) {
            _ = try await env.prepareTaiyakuReader(for: offlineVol, currentEditions: offlineVol.editions)
        }
    }

    private func makeMinimalCBZ(at url: URL, names: [String] = ["001.png"]) throws {
        let archive = try Archive(url: url, accessMode: .create)
        let pngBytes = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
            0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
            0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
            0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
            0x44, 0xAE, 0x42, 0x60, 0x82,
        ])
        for name in names {
            try archive.addEntry(
                with: name,
                type: .file,
                uncompressedSize: Int64(pngBytes.count),
                provider: { position, size in
                    pngBytes.subdata(in: Int(position)..<Int(position) + size)
                }
            )
        }
    }

    @Test("syncPendingProgress uses slot+end mapping and preserves needsSync when newer write lands in flight")
    @MainActor
    func testSyncPendingProgressAndStaleGuard() async throws {
        let host = "taiyaku-pending-\(UUID().uuidString.lowercased()).local"
        let (putStartedStream, putStartedCont) = AsyncStream<Void>.makeStream()
        let allowPutFinish = DispatchSemaphore(value: 0)
        let capturedSlots = AppUITestBox<[Int]>([])

        let sidecarJSON = """
        {
          "taiyaku": 1,
          "work": { "title": "Pending", "reading": "rtl" },
          "editions": {
            "raw": {
              "label": "Raw",
              "members": [{ "path": "raw.cbz", "sha256": "abc123", "pages": 6 }],
              "spreads": [2]
            }
          },
          "hub": "raw",
          "alignments": []
        }
        """

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if request.httpMethod == "GET" && url.path == "/api/works/pending-slug" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(sidecarJSON.utf8)
                )
            }
            if request.httpMethod == "GET" && url.path == "/api/works/pending-slug/progress" {
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            if request.httpMethod == "PUT" && url.path == "/api/works/pending-slug/progress" {
                if let body = AppUITestURLProtocol.readBody(from: request),
                   let dto = try? JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: body)
                {
                    capturedSlots.modify { $0.append(dto.slot) }
                }
                putStartedCont.yield()
                _ = allowPutFinish.wait(timeout: .now() + 2)
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer {
            putStartedCont.finish()
            AppUITestURLProtocol.unregister(host: host)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            userDefaults: defaults,
            urlSession: session,
            progressSyncDebounceInterval: .milliseconds(50)
        )
        let source = Source(id: "s-pend", kind: .taiyaku, name: "Tyk", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "pending-slug")
        let vol = Volume(
            id: volID,
            sourceID: source.id,
            seriesID: "s-pend:series:1",
            title: "Pending",
            editions: [Edition(id: "\(volID):raw", key: "raw", label: "Raw", pageCount: 6, isDefault: true, volumeID: volID)]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "s-pend:series:1", sourceID: source.id, title: "Pending Series")],
            volumes: [vol],
            editions: vol.editions
        )
        env.reloadFromStore()

        let t1 = Date(timeIntervalSince1970: 1_000)
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: volID, editionKey: "raw", pageIndex: 3, totalPages: 6, isCompleted: false, updatedAt: t1),
            needsSync: true
        )

        let syncTask = Task { @MainActor in
            await env.syncPendingProgress()
        }

        // Wait until first PUT is in flight on background URLProtocol thread.
        var iterator = putStartedStream.makeAsyncIterator()
        _ = await iterator.next()

        // While first PUT is in flight, a newer local write arrives!
        let t2 = Date(timeIntervalSince1970: 1_010)
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: volID, editionKey: "raw", pageIndex: 4, totalPages: 6, isCompleted: false, updatedAt: t2),
            needsSync: true
        )
        allowPutFinish.signal()
        await syncTask.value

        // Page 3 (after spread at page 2) mapped to slot 4, AND because t2 landed in flight, needsSync remains true!
        #expect(capturedSlots.get() == [4])
        #expect(try env.progressStore.fetchUnsyncedProgress().count == 1)
        #expect(try env.progressStore.fetchUnsyncedProgress()[0].pageIndex == 4)

        // Second sync drains t2 cleanly.
        allowPutFinish.signal()
        await env.syncPendingProgress()
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Add Source draft persists per kind across dismissals until explicitly cleared")
    @MainActor
    func testSourceEditorDraftPersistenceAndExplicitClear() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        #expect(!env.hasSourceEditorDraft(for: .taiyaku))
        #expect(!env.hasSourceEditorDraft(for: .opds))

        let tykDraft = SourceEditorDraft(
            name: "Home",
            urlText: "https://taiyaku.example.com",
            authMode: .basic,
            username: "alice",
            password: "secret"
        )
        env.saveSourceEditorDraft(tykDraft, for: .taiyaku)
        #expect(env.hasSourceEditorDraft(for: .taiyaku))
        #expect(!env.hasSourceEditorDraft(for: .opds))
        #expect(env.sourceEditorDraft(for: .taiyaku) == tykDraft)

        env.clearSourceEditorDraft(for: .taiyaku)
        #expect(!env.hasSourceEditorDraft(for: .taiyaku))
        #expect(env.sourceEditorDraft(for: .taiyaku) == .empty(for: .taiyaku))

        // Saving an empty draft removes any stale entry.
        env.saveSourceEditorDraft(.empty(for: .opds), for: .opds)
        #expect(!env.hasSourceEditorDraft(for: .opds))
    }

    @Test("A draft keeps Browse Live")
    @MainActor
    func testSourceEditorDraftKeepsBrowseLive() throws {
        let defaults = InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)")
        let env = AppEnvironment(database: try DatabaseManager.inMemory(), userDefaults: defaults)
        #expect(!SourceEditorDraft.empty(for: .opds).browsesLive)

        // The switch alone is something that a dismissed sheet must not lose.
        env.saveSourceEditorDraft(SourceEditorDraft(authMode: .none, browsesLive: true), for: .opds)
        #expect(env.hasSourceEditorDraft(for: .opds))
        let state = SourceEditorInitialState.resolve(
            kind: .opds, existingSource: nil, initialDraft: env.sourceEditorDraft(for: .opds),
            incomingConnectPayload: nil
        )
        #expect(state.browsesLive)

        env.clearSourceEditorDraft(for: .opds)
        #expect(!env.sourceEditorDraft(for: .opds).browsesLive)
    }

    @Test("Taiyaku refresh flushes pending offline progress before fetching catalog unread counts")
    @MainActor
    func testTaiyakuRefreshFlushesPendingProgressBeforeFetchingCatalog() async throws {
        let host = "taiyaku-refresh-order-\(UUID().uuidString.lowercased()).local"
        let hasSyncedCompletion = AppUITestBox(false)
        let requestLog = AppUITestBox<[String]>([])

        let sidecarJSON = """
        {
          "taiyaku": 1,
          "work": { "title": "Vol 1", "reading": "rtl" },
          "editions": {
            "raw": {
              "label": "Raw",
              "members": [{ "path": "raw.cbz", "sha256": "deadbeef", "pages": 10 }],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": []
        }
        """

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let method = request.httpMethod ?? "GET"
            requestLog.modify { $0.append("\(method) \(url.path)") }

            if method == "GET" && url.path == "/api/works/vol-1" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(sidecarJSON.utf8)
                )
            }
            if method == "GET" && url.path == "/api/works/vol-1/progress" {
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            if method == "PUT" && url.path == "/api/works/vol-1/progress" {
                if let body = AppUITestURLProtocol.readBody(from: request),
                   let dto = try? JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: body),
                   dto.end != nil
                {
                    hasSyncedCompletion.set(true)
                }
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            if method == "GET" && url.path == "/api/library/series" {
                let unread = hasSyncedCompletion.get() ? 0 : 1
                let json = """
                {
                  "series": [
                    { "id": 42, "title": "Offline Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": \(unread) }
                  ],
                  "unfiled": []
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            if method == "GET" && url.path == "/api/library/series/42" {
                let unread = hasSyncedCompletion.get() ? 0 : 1
                let isUnread = unread > 0 ? "true" : "false"
                let json = """
                {
                  "series": { "id": 42, "title": "Offline Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": \(unread) },
                  "works": [
                    {
                      "id": 1,
                      "slug": "vol-1",
                      "title": "Vol 1",
                      "volume": 1,
                      "aligned": false,
                      "pages": 10,
                      "opens": "rtl",
                      "unread": \(isUnread),
                      "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 10, "missing": 0 }]
                    }
                  ]
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let source = Source(id: "tyk-1", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "vol-1")
        let edition = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: "vol-1", key: "raw"),
            key: "raw",
            label: "Raw",
            pageCount: 10,
            isDefault: true,
            volumeID: volID
        )
        let volume = Volume(id: volID, sourceID: source.id, seriesID: "tyk-1:series:42", title: "Vol 1", editions: [edition])
        let series = Series(id: "tyk-1:series:42", sourceID: source.id, title: "Offline Series", volumeCount: 1, unreadCount: 0)
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: [edition]
        )
        // Simulate offline completion waiting to sync.
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: volID, editionKey: "raw", pageIndex: 9, totalPages: 10, isCompleted: true),
            needsSync: true
        )
        env.reloadFromStore()

        try await env.refreshSource(source)

        let log = requestLog.get()
        let putIndex = try #require(log.firstIndex(of: "PUT /api/works/vol-1/progress"))
        let catalogIndex = try #require(log.firstIndex(of: "GET /api/library/series"))
        #expect(putIndex < catalogIndex)
        #expect(env.series.first?.unreadCount == 0)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Taiyaku refresh awaits both in-flight markVolume sync tasks and concurrent syncPendingProgress")
    @MainActor
    func testTaiyakuRefreshAwaitsInFlightProgressSyncAndConcurrentFlush() async throws {
        let host = "taiyaku-refresh-concurrent-\(UUID().uuidString.lowercased()).local"
        let hasSyncedCompletion = AppUITestBox(false)
        let requestLog = AppUITestBox<[String]>([])
        let (putStartedStream, putStartedCont) = AsyncStream<Void>.makeStream()
        let allowPutFinish = DispatchSemaphore(value: 0)

        let sidecarJSON = """
        {
          "taiyaku": 1,
          "work": { "title": "Vol 1", "reading": "rtl" },
          "editions": {
            "raw": {
              "label": "Raw",
              "members": [{ "path": "raw.cbz", "sha256": "deadbeef", "pages": 10 }],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": []
        }
        """

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let method = request.httpMethod ?? "GET"
            requestLog.modify { $0.append("\(method) \(url.path)") }

            if method == "GET" && url.path == "/api/works/vol-1" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(sidecarJSON.utf8)
                )
            }
            if method == "GET" && url.path == "/api/works/vol-1/progress" {
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            if method == "PUT" && url.path == "/api/works/vol-1/progress" {
                putStartedCont.yield()
                _ = allowPutFinish.wait(timeout: .now() + 2)
                if let body = AppUITestURLProtocol.readBody(from: request),
                   let dto = try? JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: body)
                {
                    hasSyncedCompletion.set(dto.end != nil)
                }
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            if method == "GET" && url.path == "/api/library/series" {
                let unread = hasSyncedCompletion.get() ? 0 : 1
                let json = """
                {
                  "series": [
                    { "id": 42, "title": "Concurrent Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": \(unread) }
                  ],
                  "unfiled": []
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            if method == "GET" && url.path == "/api/library/series/42" {
                let unread = hasSyncedCompletion.get() ? 0 : 1
                let isUnread = unread > 0 ? "true" : "false"
                let json = """
                {
                  "series": { "id": 42, "title": "Concurrent Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": \(unread) },
                  "works": [
                    {
                      "id": 1,
                      "slug": "vol-1",
                      "title": "Vol 1",
                      "volume": 1,
                      "aligned": false,
                      "pages": 10,
                      "opens": "rtl",
                      "unread": \(isUnread),
                      "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 10, "missing": 0 }]
                    }
                  ]
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer {
            putStartedCont.finish()
            AppUITestURLProtocol.unregister(host: host)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            userDefaults: defaults,
            urlSession: session,
            progressSyncDebounceInterval: .milliseconds(50)
        )
        let source = Source(id: "tyk-conc", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "vol-1")
        let edition = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: "vol-1", key: "raw"),
            key: "raw",
            label: "Raw",
            pageCount: 10,
            isDefault: true,
            volumeID: volID
        )
        let volume = Volume(id: volID, sourceID: source.id, seriesID: "tyk-conc:series:42", title: "Vol 1", editions: [edition])
        let series = Series(id: "tyk-conc:series:42", sourceID: source.id, title: "Concurrent Series", volumeCount: 1, unreadCount: 1)
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: [edition]
        )
        env.reloadFromStore()

        var putIterator = putStartedStream.makeAsyncIterator()

        // Case A: markVolume kicks off an in-flight progressSyncTasks entry; immediate refresh must await it.
        env.markVolume(volume, completed: true)
        _ = await putIterator.next()

        let refreshA = Task { @MainActor in
            try await env.refreshSource(source)
        }
        // Give refreshSource a chance to start; it must NOT fetch /api/library/series while PUT is blocked.
        try await Task.sleep(for: .milliseconds(40))
        #expect(!requestLog.get().contains("GET /api/library/series"))

        allowPutFinish.signal()
        try await refreshA.value
        #expect(env.series.first?.unreadCount == 0)

        // Case B: concurrent syncPendingProgress() is already in flight; refreshSource must await it.
        requestLog.set([])
        hasSyncedCompletion.set(false)
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: volID, editionKey: "raw", pageIndex: 9, totalPages: 10, isCompleted: true),
            needsSync: true
        )

        let bgFlush = Task { @MainActor in
            await env.syncPendingProgress()
        }
        _ = await putIterator.next()

        let refreshB = Task { @MainActor in
            try await env.refreshSource(source)
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(!requestLog.get().contains("GET /api/library/series"))

        allowPutFinish.signal()
        await bgFlush.value
        try await refreshB.value
        #expect(env.series.first?.unreadCount == 0)
    }

    @Test("Overlapping refreshSource calls keep isRefreshing true until all active refreshes finish")
    @MainActor
    func testOverlappingRefreshSourceCallsMaintainIsRefreshing() async throws {
        let hostSlow = "refresh-slow-\(UUID().uuidString.lowercased()).local"
        let hostFast = "refresh-fast-\(UUID().uuidString.lowercased()).local"
        let (slowStartedStream, slowStartedCont) = AsyncStream<Void>.makeStream()
        let allowSlowFinish = DispatchSemaphore(value: 0)
        let emptyCatalogJSON = Data(#"{"series":[],"unfiled":[]}"#.utf8)

        AppUITestURLProtocol.register(host: hostSlow) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            slowStartedCont.yield()
            _ = allowSlowFinish.wait(timeout: .now() + 5)
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                emptyCatalogJSON
            )
        }
        AppUITestURLProtocol.register(host: hostFast) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                emptyCatalogJSON
            )
        }
        defer {
            slowStartedCont.finish()
            AppUITestURLProtocol.unregister(host: hostSlow)
            AppUITestURLProtocol.unregister(host: hostFast)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            userDefaults: defaults,
            urlSession: session
        )
        let sourceSlow = Source(id: "tyk-slow", kind: .taiyaku, name: "Slow", baseURL: URL(string: "https://\(hostSlow)")!)
        let sourceFast = Source(id: "tyk-fast", kind: .taiyaku, name: "Fast", baseURL: URL(string: "https://\(hostFast)")!)
        try env.catalogStore.upsertSources([sourceSlow, sourceFast])
        env.reloadFromStore()

        #expect(env.isRefreshing == false)

        var slowIterator = slowStartedStream.makeAsyncIterator()
        let slowTask = Task { @MainActor in
            try await env.refreshSource(sourceSlow)
        }
        _ = await slowIterator.next()
        #expect(env.isRefreshing == true)

        // Complete a second overlapping refreshSource while the first is still blocked.
        try await env.refreshSource(sourceFast)
        #expect(env.isRefreshing == true)

        allowSlowFinish.signal()
        try await slowTask.value
        #expect(env.isRefreshing == false)
    }

    @Test("Cancelling refreshAllSources caller mid-flight finishes cleanly without error and coalesces concurrent callers")
    @MainActor
    func testRefreshAllSourcesSurvivesCallerCancellationAndCoalesces() async throws {
        let host = "refresh-cancel-\(UUID().uuidString.lowercased()).local"
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let allowFinish = DispatchSemaphore(value: 0)
        let seriesListRequests = AppUITestBox(0)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/series" {
                seriesListRequests.modify { $0 += 1 }
                startedCont.yield()
                _ = allowFinish.wait(timeout: .now() + 5)
                let json = """
                {
                  "series": [
                    { "id": 7, "title": "Refreshed Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 }
                  ],
                  "unfiled": []
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            if url.path == "/api/library/series/7" {
                let json = """
                {
                  "series": { "id": 7, "title": "Refreshed Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 },
                  "works": [
                    {
                      "id": 1,
                      "slug": "vol-1",
                      "title": "Vol 1",
                      "volume": 1,
                      "aligned": false,
                      "pages": 10,
                      "opens": "rtl",
                      "unread": true,
                      "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 10, "missing": 0 }]
                    }
                  ]
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer {
            allowFinish.signal()
            startedCont.finish()
            AppUITestURLProtocol.unregister(host: host)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let source = Source(id: "tyk-1", kind: .taiyaku, name: "devhosts taiyaku", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()

        var startedIterator = startedStream.makeAsyncIterator()
        let pullToRefreshTask = Task { @MainActor in
            await env.refreshAllSources()
        }
        _ = await startedIterator.next()
        #expect(env.isRefreshing == true)

        // Simulate SwiftUI cancelling the .refreshable task mid-request.
        pullToRefreshTask.cancel()

        // A concurrent caller should coalesce onto the in-flight refresh rather than starting a second pass.
        let concurrentCaller = Task { @MainActor in
            await env.refreshAllSources()
        }
        await Task.yield()

        allowFinish.signal()
        await pullToRefreshTask.value
        await concurrentCaller.value

        #expect(env.lastErrorMessage == nil)
        #expect(env.isRefreshing == false)
        #expect(env.series.map(\.title) == ["Refreshed Series"])
        #expect(seriesListRequests.get() == 1)
    }

    @Test("refreshAllSources surfaces genuine HTTP errors and suppresses cancellation errors")
    @MainActor
    func testRefreshAllSourcesSurfacesGenuineFailureAndSuppressesCancellation() async throws {
        let host = "refresh-errors-\(UUID().uuidString.lowercased()).local"
        enum FailureMode: Sendable {
            case http500
            case urlCancelled
            case taskCancelled
            case nsURLErrorCancelled
        }
        let mode = AppUITestBox<FailureMode>(.http500)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            switch mode.get() {
            case .http500:
                return (
                    HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!,
                    Data("upstream exploded".utf8)
                )
            case .urlCancelled:
                throw URLError(.cancelled)
            case .taskCancelled:
                throw CancellationError()
            case .nsURLErrorCancelled:
                throw NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
            }
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let source = Source(id: "tyk-err", kind: .taiyaku, name: "devhosts taiyaku", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()

        // Genuine HTTP 500 error must surface on lastErrorMessage.
        await env.refreshAllSources()
        #expect(env.lastErrorMessage?.contains("devhosts taiyaku") == true)
        #expect(env.lastErrorMessage?.contains("500") == true)

        // Cancellation errors must never surface on lastErrorMessage.
        for cancelMode in [FailureMode.urlCancelled, .taskCancelled, .nsURLErrorCancelled] {
            env.lastErrorMessage = nil
            mode.set(cancelMode)
            await env.refreshAllSources()
            #expect(env.lastErrorMessage == nil)
        }
    }

    @Test("refreshSourceReportingError suppresses cancellation errors and surfaces genuine errors")
    @MainActor
    func testRefreshSourceReportingErrorSuppressesCancellationAndSurfacesRealErrors() async throws {
        let host = "refresh-single-cancel-\(UUID().uuidString.lowercased()).local"
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let allowFinish = DispatchSemaphore(value: 0)
        let shouldReturn500 = AppUITestBox(false)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if shouldReturn500.get() {
                return (
                    HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!,
                    Data("server down".utf8)
                )
            }
            startedCont.yield()
            _ = allowFinish.wait(timeout: .now() + 5)
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(#"{"series":[],"unfiled":[]}"#.utf8)
            )
        }
        defer {
            allowFinish.signal()
            startedCont.finish()
            AppUITestURLProtocol.unregister(host: host)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let source = Source(id: "tyk-single", kind: .taiyaku, name: "devhosts taiyaku", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()

        var startedIterator = startedStream.makeAsyncIterator()
        let task = Task { @MainActor in
            await env.refreshSourceReportingError(source)
        }
        _ = await startedIterator.next()
        task.cancel()
        await task.value
        allowFinish.signal()

        #expect(env.lastErrorMessage == nil)
        #expect(env.isRefreshing == false)

        // Genuine 500 still reports an error.
        shouldReturn500.set(true)
        await env.refreshSourceReportingError(source)
        #expect(env.lastErrorMessage?.contains("devhosts taiyaku") == true)
        #expect(env.lastErrorMessage?.contains("500") == true)
    }

    @Test("isCancellationError recognizes direct, bridged, and nested cancellation errors without false positives")
    func testIsCancellationErrorClassification() {
        let nestedCancelled = NSError(
            domain: "TestWrapperDomain",
            code: 1,
            userInfo: [NSUnderlyingErrorKey: URLError(.cancelled)]
        )
        let nestedTimeout = NSError(
            domain: "TestWrapperDomain",
            code: 2,
            userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)]
        )

        #expect(AppEnvironment.isCancellationError(CancellationError()) == true)
        #expect(AppEnvironment.isCancellationError(URLError(.cancelled)) == true)
        #expect(AppEnvironment.isCancellationError(NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)) == true)
        #expect(AppEnvironment.isCancellationError(NSError(domain: String(reflecting: CancellationError.self), code: 1)) == true)
        #expect(AppEnvironment.isCancellationError(nestedCancelled) == true)

        #expect(AppEnvironment.isCancellationError(URLError(.timedOut)) == false)
        #expect(AppEnvironment.isCancellationError(URLError(.notConnectedToInternet)) == false)
        #expect(AppEnvironment.isCancellationError(TaiyakuAPIError.httpStatus(500, "boom")) == false)
        #expect(AppEnvironment.isCancellationError(nestedTimeout) == false)
    }

    @Test("OPDSNavigationLinkFilter strips self links, normalized feed URLs, and duplicate hrefs")
    func testOPDSNavigationLinkFilterFiltersSelfLinksAndDeduplicates() throws {
        let currentFeedURL = URL(string: "https://Komga.Example.COM/opds/v2/catalog/")!
        let feedSelfURL = URL(string: "https://komga.example.com/opds/v2/recommended")!

        // Normalization lowercases scheme/host, strips trailing slash on non-root paths, normalizes empty path to "/", and strips fragments.
        #expect(
            OPDSNavigationLinkFilter.normalizedURLString(URL(string: "HTTPS://KOMGA.LOCAL/opds/v2/catalog/#top")!)
                == "https://komga.local/opds/v2/catalog"
        )
        #expect(
            OPDSNavigationLinkFilter.normalizedURLString(URL(string: "https://KOMGA.LOCAL")!)
                == "https://komga.local/"
        )
        #expect(
            OPDSNavigationLinkFilter.normalizedURLString(URL(string: "https://komga.local/#section")!)
                == "https://komga.local/"
        )

        let relSelfLink = OPDSLink(
            href: URL(string: "https://komga.example.com/opds/v2/other")!,
            title: "Self Rel",
            rels: ["self"]
        )
        let matchingFeedURLLink = OPDSLink(
            href: URL(string: "https://komga.example.com/opds/v2/catalog#frag")!,
            title: "Catalog Again",
            rels: ["subsection"]
        )
        let matchingFeedSelfLink = OPDSLink(
            href: URL(string: "HTTPS://KOMGA.EXAMPLE.COM/opds/v2/recommended/")!,
            title: "Recommended",
            rels: ["subsection"]
        )
        let librariesLink = OPDSLink(
            href: URL(string: "https://komga.example.com/opds/v2/libraries")!,
            title: "Libraries",
            rels: ["subsection"]
        )
        let duplicateLibrariesLink = OPDSLink(
            href: URL(string: "https://KOMGA.EXAMPLE.COM/opds/v2/libraries/")!,
            title: "Libraries Duplicate",
            rels: ["subsection"]
        )
        let seriesLink = OPDSLink(
            href: URL(string: "https://komga.example.com/opds/v2/series?page=1")!,
            title: "All Series",
            rels: ["subsection"]
        )

        #expect(OPDSNavigationLinkFilter.isSelfLink(relSelfLink, currentFeedURL: currentFeedURL, feedSelfURL: feedSelfURL))
        #expect(OPDSNavigationLinkFilter.isSelfLink(matchingFeedURLLink, currentFeedURL: currentFeedURL, feedSelfURL: feedSelfURL))
        #expect(OPDSNavigationLinkFilter.isSelfLink(matchingFeedSelfLink, currentFeedURL: currentFeedURL, feedSelfURL: feedSelfURL))
        #expect(!OPDSNavigationLinkFilter.isSelfLink(librariesLink, currentFeedURL: currentFeedURL, feedSelfURL: feedSelfURL))
        #expect(!OPDSNavigationLinkFilter.isSelfLink(seriesLink, currentFeedURL: currentFeedURL, feedSelfURL: nil))

        let filtered = OPDSNavigationLinkFilter.navigableLinks(
            from: [
                relSelfLink,
                matchingFeedURLLink,
                librariesLink,
                matchingFeedSelfLink,
                duplicateLibrariesLink,
                seriesLink,
            ],
            currentFeedURL: currentFeedURL,
            feedSelfURL: feedSelfURL
        )
        #expect(filtered.map(\.title) == ["Libraries", "All Series"])

        // Ancestor URLs already on the navigation stack (e.g. Recommended -> Browse -> Recommended)
        // must also be filtered out so multi-hop cycles cannot nest infinitely.
        let browseURL = URL(string: "https://komga.example.com/opds/v2/libraries")!
        let nextAncestors = OPDSNavigationLinkFilter.nextAncestorURLs(
            from: [],
            currentFeedURL: currentFeedURL,
            feedSelfURL: feedSelfURL
        )
        let backToRecommended = OPDSLink(
            href: URL(string: "https://komga.example.com/opds/v2/catalog")!,
            title: "Recommended",
            rels: ["subsection"]
        )
        let backToRecommendedSelf = OPDSLink(
            href: URL(string: "https://komga.example.com/opds/v2/recommended/")!,
            title: "Recommended (Self)",
            rels: ["subsection"]
        )
        let mangaLibrary = OPDSLink(
            href: URL(string: "https://komga.example.com/opds/v2/libraries/1")!,
            title: "Manga",
            rels: ["subsection"]
        )
        let childFiltered = OPDSNavigationLinkFilter.navigableLinks(
            from: [backToRecommended, backToRecommendedSelf, librariesLink, mangaLibrary],
            currentFeedURL: browseURL,
            feedSelfURL: nil,
            ancestorURLs: nextAncestors
        )
        #expect(childFiltered.map(\.title) == ["Manga"])
    }

    @Test("OPDSRootSectionTabs builds in-place top-level switcher tabs and excludes them from nested rows")
    func testOPDSRootSectionTabsBuildsSwitcherTabsWithoutNesting() throws {
        let rootURL = URL(string: "https://komga.example.com/opds/v2/catalog")!
        let browseURL = URL(string: "https://komga.example.com/opds/v2/libraries")!
        let seriesURL = URL(string: "https://komga.example.com/opds/v2/series")!
        let mangaURL = URL(string: "https://komga.example.com/opds/v2/libraries/1")!

        // Case 1: Komga-style root feed whose navigation already contains Recommended (root) + Browse.
        let komgaRoot = OPDSFeed(
            title: "Komga",
            baseURL: rootURL,
            links: [OPDSLink(href: rootURL, rels: ["self"])],
            navigation: [
                OPDSLink(href: rootURL, title: "Recommended", rels: ["subsection"]),
                OPDSLink(href: browseURL, title: "Browse", rels: ["subsection"]),
                OPDSLink(href: browseURL, title: "Browse Duplicate", rels: ["subsection"]),
            ],
            groups: [OPDSGroup(title: "Keep Reading")]
        )
        let komgaTabs = OPDSRootSectionTabs.buildTabs(rootFeedURL: rootURL, rootFeed: komgaRoot)
        #expect(komgaTabs.map(\.title) == ["Recommended", "Browse"])
        #expect(OPDSRootSectionTabs.isActiveTab(komgaTabs[0], activeFeedURL: rootURL, feedSelfURL: rootURL))
        #expect(!OPDSRootSectionTabs.isActiveTab(komgaTabs[1], activeFeedURL: rootURL, feedSelfURL: rootURL))

        // Switching to Browse keeps tab URLs out of in-list navigation rows so only real child items remain.
        let tabURLs = OPDSRootSectionTabs.normalizedURLSet(for: komgaTabs)
        let browseListItems = OPDSNavigationLinkFilter.navigableLinks(
            from: [
                OPDSLink(href: rootURL, title: "Recommended", rels: ["subsection"]),
                OPDSLink(href: browseURL, title: "Browse", rels: ["subsection"]),
                OPDSLink(href: mangaURL, title: "Manga", rels: ["subsection"]),
            ],
            currentFeedURL: browseURL,
            feedSelfURL: browseURL,
            ancestorURLs: tabURLs
        )
        #expect(browseListItems.map(\.title) == ["Manga"])

        // Case 2: Root feed with groups/publications whose navigation omits the root URL prepends a Home/title tab.
        let omittedRoot = OPDSFeed(
            title: "Catalog",
            baseURL: rootURL,
            links: [OPDSLink(href: rootURL, rels: ["self"])],
            navigation: [
                OPDSLink(href: browseURL, title: "Libraries", rels: ["subsection"]),
                OPDSLink(href: seriesURL, title: "All Series", rels: ["subsection"]),
            ],
            groups: [OPDSGroup(title: "Keep Reading")]
        )
        let prependedTabs = OPDSRootSectionTabs.buildTabs(rootFeedURL: rootURL, rootFeed: omittedRoot)
        #expect(prependedTabs.map(\.title) == ["Catalog", "Libraries", "All Series"])

        // Case 3: Pure navigation-directory root (e.g. OPDS 1.2 root with only navigation links
        // and no root self-tab or inline content) returns no switcher tabs so links stay in the list.
        let navDirectoryRoot = OPDSFeed(
            title: "Library Directory",
            baseURL: rootURL,
            links: [OPDSLink(href: rootURL, rels: ["self"])],
            navigation: [
                OPDSLink(href: browseURL, title: "Libraries", rels: ["subsection"]),
                OPDSLink(href: seriesURL, title: "All Series", rels: ["subsection"]),
            ]
        )
        #expect(OPDSRootSectionTabs.buildTabs(rootFeedURL: rootURL, rootFeed: navDirectoryRoot).isEmpty)

        // Case 4: Flat feed with no navigation links produces no section tabs.
        let flatFeed = OPDSFeed(title: "Flat", baseURL: rootURL)
        #expect(OPDSRootSectionTabs.buildTabs(rootFeedURL: rootURL, rootFeed: flatFeed).isEmpty)
    }

    @Test("OPDSRootSectionTabs.shouldLoadFeed avoids reloading an already loaded feed on reappear")
    func testOPDSRootSectionTabsShouldLoadFeedPolicy() {
        let rootURL = URL(string: "https://komga.example.com/opds/v2/catalog")!
        let browseURL = URL(string: "https://komga.example.com/opds/v2/libraries")!

        // Initial load (no feed loaded yet).
        #expect(OPDSRootSectionTabs.shouldLoadFeed(hasLoadedFeed: false, loadedFeedURL: nil, activeFeedURL: rootURL))
        // Reappear when the same feed is already loaded: skip reload.
        #expect(!OPDSRootSectionTabs.shouldLoadFeed(hasLoadedFeed: true, loadedFeedURL: rootURL, activeFeedURL: rootURL))
        // Switching to a different tab URL: reload.
        #expect(OPDSRootSectionTabs.shouldLoadFeed(hasLoadedFeed: true, loadedFeedURL: rootURL, activeFeedURL: browseURL))
        // Previous load failed (feed is nil even if URL was recorded): reload.
        #expect(OPDSRootSectionTabs.shouldLoadFeed(hasLoadedFeed: false, loadedFeedURL: rootURL, activeFeedURL: rootURL))
    }

    @Test("Taiyaku testConnection uses fast snapshot without series detail fan-out and reports library/series/book counts")
    @MainActor
    func testTaiyakuTestConnectionReportsComicAndEPUBCounts() async throws {
        let host = "taiyaku-conn-\(UUID().uuidString.lowercased()).local"
        let mode = AppUITestBox(0)
        let detailRequestCount = AppUITestBox(0)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path.hasPrefix("/api/library/series/") {
                detailRequestCount.modify { $0 += 1 }
                return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path == "/api/library/status" {
                if mode.get() == 0 {
                    let json = """
                    {
                      "libraries": [
                        { "id": 1, "name": "Manga", "scanned": true },
                        { "id": 2, "name": "Light Novels", "scanned": true }
                      ],
                      "restricted": false
                    }
                    """
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                        Data(json.utf8)
                    )
                }
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path == "/api/library/series" {
                let currentMode = mode.get()
                let json: String
                if currentMode == 0 {
                    json = """
                    {
                      "series": [
                        { "id": 1, "title": "Manga Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 },
                        { "id": 2, "title": "Light Novel Series", "works": 1, "editions": 1, "aligned": 0, "added": 101, "unread": 1 },
                        { "id": 3, "title": "Mixed Series", "works": 2, "editions": 2, "aligned": 0, "added": 102, "unread": 2 }
                      ],
                      "unfiled": []
                    }
                    """
                } else if currentMode == 1 {
                    json = """
                    {
                      "series": [
                        { "id": 1, "title": "Manga Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 },
                        { "id": 2, "title": "Light Novel Series", "works": 1, "editions": 1, "aligned": 0, "added": 101, "unread": 1 },
                        { "id": 3, "title": "Mixed Series", "works": 2, "editions": 2, "aligned": 0, "added": 102, "unread": 2 }
                      ],
                      "unfiled": [
                        {
                          "id": 99, "slug": "solo-novel", "title": "Solo Novel",
                          "aligned": false, "pages": 250, "opens": "epub", "unread": true,
                          "editions": [{ "key": "epub", "label": "EPUB", "members": 1, "pages": 250, "missing": 0, "book": true }]
                        }
                      ]
                    }
                    """
                } else {
                    json = """
                    {
                      "series": [
                        { "id": 1, "title": "Manga Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 },
                        { "id": 3, "title": "Mixed Series", "works": 1, "editions": 1, "aligned": 0, "added": 102, "unread": 1 }
                      ],
                      "unfiled": []
                    }
                    """
                }
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let baseURL = URL(string: "https://\(host)")!

        // 2 libraries, 3 series, 0 standalone books.
        let withLibraries = try await env.testConnection(kind: .taiyaku, baseURL: baseURL, sourceCredentials: nil)
        #expect(withLibraries == "Connected • 2 libraries • 3 series")

        // 0 libraries, 3 series, 1 standalone book.
        mode.set(1)
        let withStandaloneBook = try await env.testConnection(kind: .taiyaku, baseURL: baseURL, sourceCredentials: nil)
        #expect(withStandaloneBook == "Connected • 3 series • 1 book")

        // 0 libraries, 2 series, 0 standalone books.
        mode.set(2)
        let seriesOnly = try await env.testConnection(kind: .taiyaku, baseURL: baseURL, sourceCredentials: nil)
        #expect(seriesOnly == "Connected • 2 series")

        // Fast snapshot must never fan out to /api/library/series/{id}.
        #expect(detailRequestCount.get() == 0)
    }

    @Test("Cover selection prefers downloaded thumbnails and respects library artwork on standalone book tiles")
    @MainActor
    func testStandaloneBookTileCoverPrecedence() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-thumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = CapturingTransport()
        let tempManager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: tempRoot
        )

        let archiveURL = tempManager.destinationURL(sourceID: "src-1", volumeID: "vol-1", editionKey: "jp")
        try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makeMinimalCBZ(at: archiveURL)
        let thumbURL = DownloadManager.thumbnailURL(forArchiveURL: archiveURL)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: thumbURL)

        let remoteDownloadURL = URL(string: "https://example.com/vol-1/jp.cbz")!
        try downloadStore.enqueue(
            sourceID: "src-1",
            volumeID: "vol-1",
            editionKey: "jp",
            remoteURL: remoteDownloadURL
        )
        try downloadStore.updateState(
            sourceID: "src-1",
            volumeID: "vol-1",
            editionKey: "jp",
            state: .completed(localPath: archiveURL.path, byteSize: 512)
        )

        // Reload manager so it loads the completed download record from store.
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: tempRoot
        )
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            downloadManager: manager,
            userDefaults: defaults
        )

        let remoteCover = URL(string: "https://example.com/covers/vol-1.jpg")!
        let downloadedVol = Volume(
            id: "vol-1",
            sourceID: "src-1",
            seriesID: "ser-1",
            title: "Vol 1",
            coverURL: remoteCover,
            editions: [Edition(id: "vol-1:jp", key: "jp", label: "JP", pageCount: 10, isDefault: true, volumeID: "vol-1")]
        )
        let remoteOnlyVol = Volume(
            id: "vol-2",
            sourceID: "src-1",
            seriesID: "ser-1",
            title: "Vol 2",
            coverURL: remoteCover,
            editions: [Edition(id: "vol-2:jp", key: "jp", label: "JP", pageCount: 10, isDefault: true, volumeID: "vol-2")]
        )

        let recordID = DownloadManager.downloadID(sourceID: "src-1", volumeID: "vol-1", editionKey: "jp")
        let record = try #require(manager.record(for: recordID))

        #expect(env.preferredCoverURL(for: record, fallback: remoteCover) == thumbURL)
        #expect(env.preferredCoverURL(for: downloadedVol) == thumbURL)
        #expect(env.preferredCoverURL(for: remoteOnlyVol) == remoteCover)

        let scopedCover = URL(string: "https://example.com/covers/lib-a.jpg")!
        let libraryScope = LibraryScope.taiyakuLibrary(sourceID: "src-1", libraryID: "lib-a")
        let groupScope = LibraryScope.taiyakuGroup(sourceID: "src-1", groupID: "src-1:group:7")
        var book = Series(
            id: "ser-1",
            sourceID: "src-1",
            title: "Book",
            coverURL: scopedCover,
            itemKind: .book,
            standaloneVolumeID: "vol-1"
        )
        #expect(env.standaloneBookTileCoverURL(for: book, volume: downloadedVol, scope: libraryScope) == thumbURL)
        #expect(env.standaloneBookTileFallbackCoverURL(for: book, volume: downloadedVol, scope: groupScope) == scopedCover)

        // When the local thumbnail file does not exist, fall back to the remote URL.
        try FileManager.default.removeItem(at: thumbURL)
        #expect(env.preferredCoverURL(for: record, fallback: remoteCover) == remoteCover)
        #expect(env.preferredCoverURL(for: downloadedVol) == remoteCover)

        #expect(env.standaloneBookTileCoverURL(for: book, volume: downloadedVol, scope: libraryScope) == scopedCover)
        #expect(env.standaloneBookTileCoverURL(for: book, volume: downloadedVol, scope: .all) == remoteCover)
        #expect(env.standaloneBookTileCoverURL(for: book, volume: downloadedVol, scope: .source(sourceID: "src-1")) == remoteCover)
        #expect(env.standaloneBookTileCoverURL(for: book, volume: nil, scope: .all) == scopedCover)

        book.coverURL = nil
        #expect(env.standaloneBookTileCoverURL(for: book, volume: downloadedVol, scope: libraryScope) == nil)
    }

    @Test("A scoped series header never borrows artwork from a sibling library's shared volume")
    @MainActor
    func testScopedSeriesDetailHeaderCoverAfterSiblingRefresh() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-header-cover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let source = Source(id: "tyk-header", kind: .taiyaku, name: "Taiyaku")
        let libraryA = TaiyakuLibrary(id: "tyk-header:lib:1", sourceID: source.id, remoteID: 1, name: "Library A")
        let libraryB = TaiyakuLibrary(id: "tyk-header:lib:2", sourceID: source.id, remoteID: 2, name: "Library B")
        let series = Series(id: "tyk-header:series:10", sourceID: source.id, title: "Shared Series", volumeCount: 1)
        let volume = Volume(id: "tyk-header:work:v1", sourceID: source.id, seriesID: series.id, title: "Volume 1")
        let archiveURL = tempRoot.appendingPathComponent(AppFileDirectories.downloadPath(
            sourceID: source.id, volumeID: volume.id, editionKey: "jp", fileExtension: "cbz"
        ))
        try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makeMinimalCBZ(at: archiveURL)
        try downloadStore.enqueue(
            sourceID: source.id, volumeID: volume.id, editionKey: "jp",
            remoteURL: URL(string: "https://example.com/v1.cbz")!
        )
        try downloadStore.updateState(
            sourceID: source.id, volumeID: volume.id, editionKey: "jp",
            state: .completed(localPath: archiveURL.path, byteSize: 512)
        )
        let manager = DownloadManager(
            downloadStore: downloadStore, transport: CapturingTransport(), downloadsDirectory: tempRoot
        )
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let env = AppEnvironment(database: db, downloadManager: manager, userDefaults: defaults)
        let catalog = env.catalogStore
        try catalog.upsertSources([source])
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id, libraries: [libraryA, libraryB], seriesMemberships: [], volumeMemberships: []
        )

        let coverA = try #require(URL(string: "https://example.com/covers/a.jpg"))
        let coverB = try #require(URL(string: "https://example.com/covers/b.jpg"))

        func saveDetail(in library: TaiyakuLibrary, cover: URL?) throws {
            var hydratedSeries = series
            hydratedSeries.coverURL = cover
            var hydratedVolume = volume
            hydratedVolume.coverURL = cover
            try catalog.upsertSeriesDetail(
                sourceID: source.id, series: hydratedSeries, volumes: [hydratedVolume], taiyakuLibraryID: library.id
            )
        }

        func scopedSeries(in library: TaiyakuLibrary) throws -> Series {
            try #require(try catalog.fetchSeries(
                sourceID: source.id, taiyakuLibraryID: library.id, includeEPUBOnly: true
            ).first { $0.id == series.id })
        }

        try saveDetail(in: libraryA, cover: coverA)
        #expect(try scopedSeries(in: libraryA).coverURL == coverA)
        try saveDetail(in: libraryA, cover: nil)
        try saveDetail(in: libraryB, cover: coverB)

        let resetSeries = try scopedSeries(in: libraryA)
        let sharedVolume = try #require(try catalog.fetchVolumes(
            seriesID: series.id, taiyakuLibraryID: libraryA.id, includeEPUB: true
        ).first)
        #expect(resetSeries.coverURL == nil)
        #expect(sharedVolume.coverURL == coverB)
        let scopeA = LibraryScope.taiyakuLibrary(sourceID: source.id, libraryID: libraryA.id)
        let scopeB = LibraryScope.taiyakuLibrary(sourceID: source.id, libraryID: libraryB.id)
        let groupScope = LibraryScope.taiyakuGroup(sourceID: source.id, groupID: "tyk-header:group:7")
        #expect(env.seriesDetailHeaderCoverURL(for: resetSeries, firstVolume: sharedVolume, scope: scopeA) == nil)
        #expect(env.seriesDetailHeaderCoverURL(for: series, firstVolume: sharedVolume, scope: .all) == coverB)
        #expect(env.seriesDetailHeaderCoverURL(for: resetSeries, firstVolume: sharedVolume, scope: groupScope) == nil)

        let thumbnail = DownloadManager.thumbnailURL(forArchiveURL: archiveURL)
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: thumbnail)
        #expect(env.seriesDetailHeaderCoverURL(for: resetSeries, firstVolume: sharedVolume, scope: scopeA) == thumbnail)
        #expect(env.seriesDetailHeaderFallbackCoverURL(for: resetSeries, firstVolume: sharedVolume, scope: groupScope) == nil)

        let siblingSeries = try scopedSeries(in: libraryB)
        #expect(env.seriesDetailHeaderCoverURL(for: siblingSeries, firstVolume: sharedVolume, scope: scopeB) == coverB)
    }

    @Test("deleteDownloads(ids:) batch-deletes multiple downloads while preserving reading progress")
    @MainActor
    func testBatchDeleteDownloadsPreservesReadingProgress() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-batchdel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = CapturingTransport()
        let pathProbe = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: tempRoot
        )

        var idsToDelete: [String] = []
        var archivePaths: [URL] = []
        var thumbPaths: [URL] = []
        for idx in 1...2 {
            let volID = "vol-\(idx)"
            let archiveURL = pathProbe.destinationURL(sourceID: "src-1", volumeID: volID, editionKey: "jp")
            try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try makeMinimalCBZ(at: archiveURL)
            let thumbURL = DownloadManager.thumbnailURL(forArchiveURL: archiveURL)
            try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: thumbURL)

            try downloadStore.enqueue(
                sourceID: "src-1",
                volumeID: volID,
                editionKey: "jp",
                remoteURL: URL(string: "https://example.com/\(volID).cbz")!
            )
            try downloadStore.updateState(
                sourceID: "src-1",
                volumeID: volID,
                editionKey: "jp",
                state: .completed(localPath: archiveURL.path, byteSize: 256)
            )
            idsToDelete.append(DownloadManager.downloadID(sourceID: "src-1", volumeID: volID, editionKey: "jp"))
            archivePaths.append(archiveURL)
            thumbPaths.append(thumbURL)
        }

        // Third download remains untouched.
        let keptArchiveURL = pathProbe.destinationURL(sourceID: "src-1", volumeID: "vol-3", editionKey: "jp")
        try FileManager.default.createDirectory(at: keptArchiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makeMinimalCBZ(at: keptArchiveURL)
        try downloadStore.enqueue(
            sourceID: "src-1",
            volumeID: "vol-3",
            editionKey: "jp",
            remoteURL: URL(string: "https://example.com/vol-3.cbz")!
        )
        try downloadStore.updateState(
            sourceID: "src-1",
            volumeID: "vol-3",
            editionKey: "jp",
            state: .completed(localPath: keptArchiveURL.path, byteSize: 256)
        )

        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: tempRoot
        )
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            downloadManager: manager,
            userDefaults: defaults
        )

        // Persist reading progress for the volumes being batch-deleted.
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-1", editionKey: "jp", pageIndex: 7, totalPages: 20),
            needsSync: false
        )
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: "vol-2", editionKey: "jp", pageIndex: 12, totalPages: 20),
            needsSync: false
        )

        let versionBefore = env.dataVersion
        try env.deleteDownloads(ids: idsToDelete)

        #expect(env.dataVersion > versionBefore)
        for path in archivePaths + thumbPaths {
            #expect(!FileManager.default.fileExists(atPath: path.path))
        }
        #expect(env.liveDownloadState(sourceID: "src-1", volumeID: "vol-1", editionKey: "jp") == .remote)
        #expect(env.liveDownloadState(sourceID: "src-1", volumeID: "vol-2", editionKey: "jp") == .remote)
        #expect(env.liveDownloadState(sourceID: "src-1", volumeID: "vol-3", editionKey: "jp").isCompleted)
        #expect(FileManager.default.fileExists(atPath: keptArchiveURL.path))

        // Reading progress survives batch deletion.
        #expect(try env.progressStore.fetchProgress(volumeID: "vol-1", editionKey: "jp")?.pageIndex == 7)
        #expect(try env.progressStore.fetchProgress(volumeID: "vol-2", editionKey: "jp")?.pageIndex == 12)
    }

    @Test("openDownloadedRecord opens both catalog-backed and unindexed completed downloads")
    @MainActor
    func testOpenDownloadedRecordHandlesCatalogAndUnindexedRecords() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-opendl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = CapturingTransport()
        let pathProbe = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: tempRoot
        )

        // 1. Catalog-backed completed download (multi-edition volume, user taps the "en" edition).
        let catalogArchive = pathProbe.destinationURL(sourceID: "tyk-1", volumeID: "tyk-1:work:w1", editionKey: "en")
        try FileManager.default.createDirectory(at: catalogArchive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makeMinimalCBZ(at: catalogArchive)
        try downloadStore.enqueue(
            sourceID: "tyk-1",
            volumeID: "tyk-1:work:w1",
            editionKey: "en",
            remoteURL: URL(string: "https://example.com/w1/en.cbz")!
        )
        try downloadStore.updateState(
            sourceID: "tyk-1",
            volumeID: "tyk-1:work:w1",
            editionKey: "en",
            state: .completed(localPath: catalogArchive.path, byteSize: 400)
        )

        // 2. Unindexed completed download (e.g. from raw OPDS browse not present in CatalogStore).
        let unindexedArchive = pathProbe.destinationURL(sourceID: "opds-raw", volumeID: "opds-raw:vol:orphan", editionKey: "default")
        try FileManager.default.createDirectory(at: unindexedArchive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makeMinimalCBZ(at: unindexedArchive)
        try downloadStore.enqueue(
            sourceID: "opds-raw",
            volumeID: "opds-raw:vol:orphan",
            editionKey: "default",
            remoteURL: URL(string: "https://example.com/orphan.cbz")!
        )
        try downloadStore.updateState(
            sourceID: "opds-raw",
            volumeID: "opds-raw:vol:orphan",
            editionKey: "default",
            state: .completed(localPath: unindexedArchive.path, byteSize: 300)
        )

        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: tempRoot
        )
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            downloadManager: manager,
            userDefaults: defaults
        )

        let jpEdition = Edition(id: "tyk-1:work:w1:jp", key: "jp", label: "Japanese", pageCount: 10, isDefault: true, volumeID: "tyk-1:work:w1")
        let enEdition = Edition(id: "tyk-1:work:w1:en", key: "en", label: "English", pageCount: 10, isDefault: false, volumeID: "tyk-1:work:w1")
        let catalogVolume = Volume(
            id: "tyk-1:work:w1",
            sourceID: "tyk-1",
            seriesID: "tyk-1:series:1",
            title: "Catalog Vol 1",
            editions: [jpEdition, enEdition]
        )

        let catalogRecordID = DownloadManager.downloadID(sourceID: "tyk-1", volumeID: "tyk-1:work:w1", editionKey: "en")
        let catalogRecord = try #require(manager.record(for: catalogRecordID))
        env.openDownloadedRecord(catalogRecord, catalogVolume: catalogVolume)

        let catalogSession = try #require(env.activeReaderSession)
        #expect(catalogSession.volume.id == "tyk-1:work:w1")
        #expect(catalogSession.initialEditionKey == "en")
        #expect(catalogSession.explicitEditionKey == "en")

        // Now open the unindexed completed download (catalogVolume == nil).
        env.activeReaderSession = nil
        let unindexedRecordID = DownloadManager.downloadID(sourceID: "opds-raw", volumeID: "opds-raw:vol:orphan", editionKey: "default")
        let unindexedRecord = try #require(manager.record(for: unindexedRecordID))
        env.openDownloadedRecord(unindexedRecord, catalogVolume: nil)

        let unindexedSession = try #require(env.activeReaderSession)
        #expect(unindexedSession.volume.id == "opds-raw:vol:orphan")
        #expect(unindexedSession.initialEditionKey == "default")
        let syntheticEdition = try #require(unindexedSession.editions.first)
        #expect(syntheticEdition.downloadState.isCompleted)
        #expect(syntheticEdition.downloadState.localPath == unindexedArchive.path)

        // The synthetic edition opens via local CBZArchiveReader even with no configured Source.
        let provider = env.makePageProvider(for: unindexedSession.volume, edition: syntheticEdition)
        #expect(provider is CBZArchiveReader)
        #expect(provider?.pageCount == 1)
    }

    @Test("A comic on the device lists the server's pages only when a Taiyaku server is its source")
    @MainActor
    func testComicPageListFollowsItsSource() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-listing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let archiveURL = tempRoot.appendingPathComponent("mixed.cbz")
        try makeMinimalCBZ(at: archiveURL, names: ["001.png", "002.heic", "003.png"])

        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let env = AppEnvironment(database: try DatabaseManager.inMemory(), userDefaults: defaults)
        try env.catalogStore.upsertSources([
            Source(id: "tyk", kind: .taiyaku, name: "Server", baseURL: URL(string: "https://taiyaku.example")!),
            Source(id: "opds", kind: .opds, name: "Catalog", baseURL: URL(string: "https://opds.example")!),
            Source(id: "local", kind: .local, name: "Local"),
        ])
        env.reloadFromStore()

        for (sourceID, pages) in [("tyk", 2), ("opds", 3), ("local", 3), ("not-configured", 3)] {
            let volumeID = "\(sourceID):vol"
            let volume = Volume(id: volumeID, sourceID: sourceID, seriesID: "\(sourceID):series", title: "Mixed", editions: [])
            let state = DownloadState.completed(localPath: archiveURL.path, byteSize: 1)
            let downloaded = Edition(
                id: "\(volumeID):a", key: "a", label: "A", pageCount: 0, isDefault: true, downloadState: state, volumeID: volumeID
            )
            let imported = Edition(
                id: "\(volumeID):b", key: "b", label: "B", pageCount: 0, isDefault: false, volumeID: volumeID, remoteURL: archiveURL
            )
            #expect(env.makePageProvider(for: volume, edition: downloaded)?.pageCount == pages, "\(sourceID)")
            #expect(env.makePageProvider(for: volume, edition: imported)?.pageCount == pages, "\(sourceID)")

            env.openDownloadedRecord(DownloadRecord(sourceID: sourceID, volumeID: volumeID, editionKey: "a", state: state))
            #expect(env.activeReaderSession?.editions.first?.pageCount == pages, "\(sourceID)")
        }
    }

    @Test("Importing a comic keeps its HEIC pages")
    @MainActor
    func testImportedComicKeepsHEICPages() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-heic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let heicOnly = tempRoot.appendingPathComponent("Heic.cbz")
        let mixed = tempRoot.appendingPathComponent("Mixed.cbz")
        try makeMinimalCBZ(at: heicOnly, names: ["001.heic", "002.heic"])
        try makeMinimalCBZ(at: mixed, names: ["001.png", "002.heic", "003.png"])

        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let env = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            localStorageDirectory: tempRoot.appendingPathComponent("LocalStorage", isDirectory: true),
            userDefaults: defaults
        )

        #expect(try await env.importLocalCBZFiles([heicOnly, mixed]).importedCount == 2)
        var pageCounts: [String: Int] = [:]
        for series in env.series {
            let volume = try #require(try env.catalogStore.fetchVolumes(seriesID: series.id).first)
            pageCounts[series.title] = volume.editions.first?.pageCount
        }
        #expect(pageCounts == ["Heic": 2, "Mixed": 3])
    }

    @Test("SourceEditorDraft.applyingConnectPayload populates API key auth, URL, and fallback name")
    func testSourceEditorDraftApplyingConnectPayload() throws {
        let fullPayload = try TaiyakuConnectPayload.parse(
            "taiyaku://connect?url=https%3A%2F%2Fmanga.example.com%3A8080%2F&key=tyk_abc12345"
        )

        // Blank draft gets authMode = .apiKey, URL, API key, host-derived name, and clears password.
        var blank = SourceEditorDraft.empty(for: .taiyaku)
        blank.authMode = .basic
        blank.password = "stale-secret"
        let fromBlank = blank.applyingConnectPayload(fullPayload)
        #expect(fromBlank.authMode == .apiKey)
        #expect(fromBlank.apiKey == "tyk_abc12345")
        #expect(fromBlank.urlText == "https://manga.example.com:8080")
        #expect(fromBlank.name == "manga.example.com")
        #expect(fromBlank.password.isEmpty)

        // User-typed name is preserved when scanning a full connect payload.
        let namedDraft = SourceEditorDraft(
            name: "Home Server",
            urlText: "https://old.example.com",
            authMode: .none
        )
        let fromNamed = namedDraft.applyingConnectPayload(fullPayload)
        #expect(fromNamed.name == "Home Server")
        #expect(fromNamed.urlText == "https://manga.example.com:8080")
        #expect(fromNamed.authMode == .apiKey)
        #expect(fromNamed.apiKey == "tyk_abc12345")
        #expect(fromNamed.password.isEmpty)

        // Bare tyk_ scan preserves existing URL and name while updating authMode, apiKey, and clearing password.
        let barePayload = try TaiyakuConnectPayload.parse("tyk_barekey999")
        let withURL = SourceEditorDraft(
            name: "My Server",
            urlText: "https://existing.example.com",
            authMode: .basic,
            username: "alice",
            password: "typed-password"
        )
        let fromBare = withURL.applyingConnectPayload(barePayload)
        #expect(fromBare.name == "My Server")
        #expect(fromBare.urlText == "https://existing.example.com")
        #expect(fromBare.authMode == .apiKey)
        #expect(fromBare.apiKey == "tyk_barekey999")
        #expect(fromBare.password.isEmpty)

        // deviceKeyName defaults empty and counts as draft content when set.
        var emptyDraft = SourceEditorDraft.empty(for: .taiyaku)
        #expect(emptyDraft.deviceKeyName.isEmpty)
        #expect(!emptyDraft.hasContent(for: .taiyaku))
        emptyDraft.deviceKeyName = "Living Room iPad"
        #expect(emptyDraft.hasContent(for: .taiyaku))
    }

    @Test("AppEnvironment.mintTaiyakuAPIKey calls POST /api/keys with Basic auth and returns minted secret")
    @MainActor
    func testMintTaiyakuAPIKeyCallsEndpointWithBasicAuth() async throws {
        let host = "taiyaku-mint-\(UUID().uuidString.lowercased()).local"
        let capturedAuth = AppUITestBox<[String]>([])
        let capturedNames = AppUITestBox<[String]>([])

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if request.httpMethod == "POST" && url.path == "/api/keys" {
                if let auth = request.value(forHTTPHeaderField: "Authorization") {
                    capturedAuth.modify { $0.append(auth) }
                }
                if let body = AppUITestURLProtocol.readBody(from: request),
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let name = obj["name"] as? String
                {
                    capturedNames.modify { $0.append(name) }
                }
                let json = #"{"id":1,"name":"Test","prefix":"tyk_mint","secret":"tyk_minted_secret_01"}"#
                return (
                    HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let baseURL = URL(string: "https://\(host)")!

        let secret = try await env.mintTaiyakuAPIKey(
            baseURL: baseURL,
            username: "alice",
            password: "s3cr3t-password",
            deviceName: "Study iPad"
        )
        #expect(secret == "tyk_minted_secret_01")
        #expect(capturedAuth.get() == [SourceCredentials.basic(username: "alice", password: "s3cr3t-password").authorizationHeaderValue])
        #expect(capturedNames.get() == ["Study iPad"])

        // Blank deviceName falls back to default device key name.
        _ = try await env.mintTaiyakuAPIKey(
            baseURL: baseURL,
            username: "alice",
            password: "s3cr3t-password",
            deviceName: "   "
        )
        #expect(capturedNames.get().last == AppEnvironment.defaultDeviceKeyName)
        #expect(AppEnvironment.defaultDeviceKeyName.hasPrefix("Taiyaku "))
    }

    @Test("saveTaiyakuSourceWithAutoMint mints API key and stores only .apiKey, never raw password")
    @MainActor
    func testSaveTaiyakuSourceWithAutoMintPersistsOnlyAPIKey() async throws {
        let host = "taiyaku-automint-ok-\(UUID().uuidString.lowercased()).local"
        let mintCallCount = AppUITestBox(0)
        let capturedBodyName = AppUITestBox<String?>(nil)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if request.httpMethod == "POST" && url.path == "/api/keys" {
                mintCallCount.modify { $0 += 1 }
                #expect(
                    request.value(forHTTPHeaderField: "Authorization")
                        == SourceCredentials.basic(username: "alice", password: "raw-password").authorizationHeaderValue
                )
                if let body = AppUITestURLProtocol.readBody(from: request),
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let name = obj["name"] as? String
                {
                    capturedBodyName.set(name)
                }
                let json = #"{"id":7,"name":"Desk iPad","prefix":"tyk_auto","secret":"tyk_automint_secret_77"}"#
                return (
                    HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let creds = InMemoryCredentialProvider()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            credentials: creds,
            userDefaults: defaults,
            urlSession: session
        )

        let saved = try await env.saveTaiyakuSourceWithAutoMint(
            name: "Home Taiyaku",
            baseURL: URL(string: "https://\(host)")!,
            authMode: .basic,
            username: "alice",
            password: "raw-password",
            deviceKeyName: "Desk iPad"
        )

        #expect(mintCallCount.get() == 1)
        #expect(capturedBodyName.get() == "Desk iPad")
        #expect(env.sources.count == 1)
        #expect(env.sources[0].id == saved.id)
        let authRef = try #require(saved.authRef)
        let stored = try #require(try creds.credentials(for: authRef))
        #expect(stored == .apiKey("tyk_automint_secret_77"))
    }

    @Test("saveTaiyakuSourceWithAutoMint does not save source or credentials when POST /api/keys fails")
    @MainActor
    func testSaveTaiyakuSourceWithAutoMintFailureIsolation() async throws {
        let host = "taiyaku-automint-fail-\(UUID().uuidString.lowercased()).local"
        let statusCode = AppUITestBox(401)
        let shouldThrowNetworkError = AppUITestBox(false)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if shouldThrowNetworkError.get() {
                throw URLError(.cannotConnectToHost)
            }
            let code = statusCode.get()
            return (
                HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!,
                Data("error".utf8)
            )
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let creds = RecordingCredentialProvider()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            credentials: creds,
            userDefaults: defaults,
            urlSession: session
        )

        // 401, 400, 403, 500, and network errors: throw, save no source, store no credentials.
        for code in [401, 400, 403, 500] {
            statusCode.set(code)
            await #expect(throws: Error.self) {
                _ = try await env.saveTaiyakuSourceWithAutoMint(
                    name: "Bad Auth \(code)",
                    baseURL: URL(string: "https://\(host)")!,
                    authMode: .basic,
                    username: "alice",
                    password: "wrong-password",
                    deviceKeyName: "My iPhone"
                )
            }
            #expect(env.sources.isEmpty)
            #expect(creds.savedEntries.isEmpty)
        }

        shouldThrowNetworkError.set(true)
        await #expect(throws: Error.self) {
            _ = try await env.saveTaiyakuSourceWithAutoMint(
                name: "Offline",
                baseURL: URL(string: "https://\(host)")!,
                authMode: .basic,
                username: "alice",
                password: "secret-password",
                deviceKeyName: "My iPhone"
            )
        }
        #expect(env.sources.isEmpty)
        #expect(creds.savedEntries.isEmpty)

        // Missing password on new .basic source throws without saving anything.
        shouldThrowNetworkError.set(false)
        await #expect(throws: Error.self) {
            _ = try await env.saveTaiyakuSourceWithAutoMint(
                name: "Incomplete",
                baseURL: URL(string: "https://\(host)")!,
                authMode: .basic,
                username: "alice",
                password: "",
                deviceKeyName: ""
            )
        }
        #expect(env.sources.isEmpty)
        #expect(creds.savedEntries.isEmpty)

        // Failed auto-mint while editing an existing source preserves original source and API key.
        let existing = try await env.saveTaiyakuSourceWithAutoMint(
            name: "Existing",
            baseURL: URL(string: "https://\(host)")!,
            authMode: .apiKey,
            apiKey: "tyk_keep_me"
        )
        statusCode.set(401)
        await #expect(throws: Error.self) {
            _ = try await env.saveTaiyakuSourceWithAutoMint(
                existingID: existing.id,
                name: "Should Not Rename",
                baseURL: URL(string: "https://\(host)")!,
                authMode: .basic,
                username: "alice",
                password: "bad-password",
                deviceKeyName: "My iPad"
            )
        }
        #expect(env.source(id: existing.id)?.name == "Existing")
        #expect(env.credentials(for: existing) == .apiKey("tyk_keep_me"))
        #expect(creds.savedEntries.count == 1)
    }

    @Test("Editing existing Taiyaku source preserves API key on blank fields and mints fresh key on Basic credentials")
    @MainActor
    func testEditExistingTaiyakuSourcePreservesKeyAndReMintsOnBasic() async throws {
        let host = "taiyaku-edit-mint-\(UUID().uuidString.lowercased()).local"
        let mintCallCount = AppUITestBox(0)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if request.httpMethod == "POST" && url.path == "/api/keys" {
                mintCallCount.modify { $0 += 1 }
                let json = #"{"id":9,"name":"Taiyaku iOS","prefix":"tyk_rot","secret":"tyk_rotated_999"}"#
                return (
                    HTTPURLResponse(url: url, statusCode: 201, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let creds = InMemoryCredentialProvider()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            credentials: creds,
            userDefaults: defaults,
            urlSession: session
        )
        let baseURL = URL(string: "https://\(host)")!

        // Initial save with an explicit API key.
        let initial = try await env.saveTaiyakuSourceWithAutoMint(
            name: "Original",
            baseURL: baseURL,
            authMode: .apiKey,
            apiKey: "tyk_original_111"
        )
        #expect(mintCallCount.get() == 0)
        #expect(env.credentials(for: initial) == .apiKey("tyk_original_111"))

        // 1. Edit existing with .apiKey and empty key preserves saved .apiKey without calling /api/keys.
        let renamed = try await env.saveTaiyakuSourceWithAutoMint(
            existingID: initial.id,
            name: "Renamed",
            baseURL: baseURL,
            authMode: .apiKey,
            apiKey: ""
        )
        #expect(mintCallCount.get() == 0)
        #expect(renamed.name == "Renamed")
        #expect(env.credentials(for: renamed) == .apiKey("tyk_original_111"))

        // 2. Edit existing switching to .basic with empty username & password does NOT mint and preserves saved .apiKey.
        let switchedEmpty = try await env.saveTaiyakuSourceWithAutoMint(
            existingID: initial.id,
            name: "Renamed Again",
            baseURL: baseURL,
            authMode: .basic,
            username: "",
            password: ""
        )
        #expect(mintCallCount.get() == 0)
        #expect(switchedEmpty.name == "Renamed Again")
        #expect(env.credentials(for: switchedEmpty) == .apiKey("tyk_original_111"))

        // 3. Edit existing switching to .basic with username + password mints a fresh tyk_ key and replaces saved .apiKey.
        let rotated = try await env.saveTaiyakuSourceWithAutoMint(
            existingID: initial.id,
            name: "Rotated",
            baseURL: baseURL,
            authMode: .basic,
            username: "alice",
            password: "new-password",
            deviceKeyName: "Updated iPad"
        )
        #expect(mintCallCount.get() == 1)
        #expect(rotated.name == "Rotated")
        #expect(env.credentials(for: rotated) == .apiKey("tyk_rotated_999"))
    }

    @Test("AppTab preserves canonical tab order and non-empty metadata")
    func testAppTabOrderingAndMetadata() {
        #expect(AppTab.allCases == [.library, .downloads, .sources, .settings])
        for tab in AppTab.allCases {
            #expect(!tab.title.isEmpty)
            #expect(!tab.systemImage.isEmpty)
        }
    }

    @Test("AppEnvironment caches credential lookups, handles nil vs error, and invalidates on save/reload/delete")
    @MainActor
    func testAuthHeaderCachesCredentialsAndInvalidatesOnMutation() async throws {
        let db = try DatabaseManager.inMemory()
        let creds = RecordingCredentialProvider()
        let env = AppEnvironment(
            database: db,
            credentials: creds,
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test")
        )

        let source = try await env.saveSource(
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://taiyaku.example.com"),
            sourceCredentials: .apiKey("tyk_cached_1")
        )
        creds.resetReadCount()

        let expectedHeader = SourceCredentials.apiKey("tyk_cached_1").authorizationHeaderValue
        for _ in 0..<10 {
            #expect(env.authHeader(for: source.id)?.headerValue == expectedHeader)
        }
        // Only the first lookup after save/reload should touch the underlying credential store.
        #expect(creds.readCount == 1)

        // reloadFromStore() invalidates the cache so the next lookup hits the store once.
        env.reloadFromStore()
        #expect(env.authHeader(for: source.id)?.headerValue == expectedHeader)
        #expect(env.authHeader(for: source.id)?.headerValue == expectedHeader)
        #expect(creds.readCount == 2)

        // Updating credentials invalidates the cache and serves the new value immediately.
        let updatedSource = try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://taiyaku.example.com"),
            sourceCredentials: .apiKey("tyk_cached_2")
        )
        creds.resetReadCount()
        let updatedHeader = SourceCredentials.apiKey("tyk_cached_2").authorizationHeaderValue
        #expect(env.authHeader(for: updatedSource.id)?.headerValue == updatedHeader)
        #expect(env.authHeader(for: updatedSource.id)?.headerValue == updatedHeader)
        #expect(creds.readCount == 1)

        // Clearing credentials via saveSource(..., sourceCredentials: nil) evicts the cached entry.
        let clearedSource = try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://taiyaku.example.com"),
            sourceCredentials: nil
        )
        #expect(env.credentials(for: clearedSource) == nil)
        #expect(env.credentials(for: updatedSource) == nil)

        // Re-save with credentials, warm the cache, then deleteSource and verify direct authRef eviction.
        let restoredSource = try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://taiyaku.example.com"),
            sourceCredentials: .apiKey("tyk_cached_3")
        )
        #expect(env.credentials(for: restoredSource) == .apiKey("tyk_cached_3"))
        try env.deleteSource(restoredSource)
        #expect(env.authHeader(for: restoredSource.id) == nil)
        #expect(env.credentials(for: restoredSource) == nil)

        // Negative caching: missing item is cached; transient throw is NOT cached and retries on recovery.
        let orphanSource = Source(
            id: "taiyaku-orphan",
            kind: .taiyaku,
            name: "Orphan",
            baseURL: URL(string: "https://orphan.example.com"),
            authRef: "source.taiyaku-orphan"
        )
        creds.resetReadCount()
        #expect(env.credentials(for: orphanSource) == nil)
        #expect(env.credentials(for: orphanSource) == nil)
        #expect(creds.readCount == 1)

        env.reloadFromStore()
        creds.resetReadCount()
        creds.setFailReads(true)
        #expect(env.credentials(for: orphanSource) == nil)
        #expect(creds.readCount == 1)
        creds.setFailReads(false)
        try creds.saveCredentials(.apiKey("tyk_recovered"), for: "source.taiyaku-orphan")
        #expect(env.credentials(for: orphanSource) == .apiKey("tyk_recovered"))
        #expect(creds.readCount == 2)
    }

    @Test("CoverImageCacheKey.authFingerprint matches exact SHA-256 lowercase hex digest")
    func testCoverImageAuthFingerprintMatchesSHA256Vector() {
        let sourceURL = URL(string: "https://a.example/opds")
        // printf 'https://a.example\0abc' | shasum -a 256
        #expect(
            CoverImageCacheKey.authFingerprint(for: SourceAuthorization(headerValue: "abc", sourceURL: sourceURL))
                == "f5d75a76ec6c30b750aff0f2b13c432513df04a52df2159d19c1a90f3c498cdb"
        )
        #expect(CoverImageCacheKey.authFingerprint(for: nil) == "none")
        #expect(
            CoverImageCacheKey.authFingerprint(for: SourceAuthorization(headerValue: "", sourceURL: sourceURL)) == "none"
        )
    }

    // MARK: - EPUB Support Tests

    @Test("reloadFromStore surfaces EPUB series and Continue Reading entries, and openReader preserves EPUB locators")
    @MainActor
    func testEPUBSeriesVisibilityContinueReadingAndOpenReader() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        let source = Source(
            id: "tyk-epub",
            kind: .taiyaku,
            name: "Books",
            baseURL: URL(string: "https://books.example.com")!
        )
        try env.catalogStore.upsertSources([source])

        let epubEd1 = Edition(
            id: "tyk-epub:work:kokoro:epub",
            key: "epub",
            label: "Japanese EPUB",
            pageCount: 201,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "tyk-epub:work:kokoro"
        )
        let epubEd2 = Edition(
            id: "tyk-epub:work:kokoro:en",
            key: "en",
            label: "English EPUB",
            pageCount: 180,
            isDefault: false,
            mediaKind: .epub,
            volumeID: "tyk-epub:work:kokoro"
        )
        let epubVol = Volume(
            id: "tyk-epub:work:kokoro",
            sourceID: source.id,
            seriesID: "tyk-epub:series:soseki",
            title: "Kokoro",
            volumeNumber: 1,
            mediaKind: .epub,
            editions: [epubEd1, epubEd2]
        )
        let epubSeries = Series(
            id: "tyk-epub:series:soseki",
            sourceID: source.id,
            title: "Natsume Soseki",
            volumeCount: 1,
            unreadCount: 1
        )

        let webSyncedVol = Volume(
            id: "tyk-epub:work:botchan",
            sourceID: source.id,
            seriesID: "tyk-epub:series:soseki2",
            title: "Botchan",
            volumeNumber: 1,
            mediaKind: .epub,
            editions: [
                Edition(
                    id: "tyk-epub:work:botchan:epub",
                    key: "epub",
                    label: "EPUB",
                    pageCount: 101,
                    isDefault: true,
                    mediaKind: .epub,
                    volumeID: "tyk-epub:work:botchan"
                ),
            ]
        )
        let webSyncedSeries = Series(
            id: "tyk-epub:series:soseki2",
            sourceID: source.id,
            title: "Botchan",
            volumeCount: 1,
            unreadCount: 1
        )

        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [epubSeries, webSyncedSeries],
            volumes: [epubVol, webSyncedVol],
            editions: epubVol.editions + webSyncedVol.editions
        )

        let savedLocator = BookLocator(chapterIndex: 4, chapterProgress: 0.35, bookProgress: 0.42)
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: epubVol.id,
                editionKey: "epub",
                pageIndex: 84,
                totalPages: 201,
                isCompleted: false,
                updatedAt: Date(timeIntervalSince1970: 2_000),
                bookLocator: savedLocator
            ),
            needsSync: false
        )
        // Web-synced progress without a BookLocator (proportional pageIndex / totalPages).
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: webSyncedVol.id,
                editionKey: "epub",
                pageIndex: 50,
                totalPages: 101,
                isCompleted: false,
                updatedAt: Date(timeIntervalSince1970: 1_500),
                bookLocator: nil
            ),
            needsSync: false
        )

        env.reloadFromStore()

        // 1. Both EPUB-only series and both in-progress EPUB volumes appear.
        #expect(env.series.count == 2)
        #expect(Set(env.series.map(\.id)) == Set([epubSeries.id, webSyncedSeries.id]))
        #expect(env.continueReading.map(\.id) == [epubVol.id, webSyncedVol.id])

        // 2. openReader keeps all .epub editions and resolves saved BookLocator.
        env.openReader(volume: env.continueReading[0])
        let session1 = try #require(env.activeReaderSession)
        #expect(session1.editions.map(\.key) == ["epub", "en"])
        #expect(session1.initialEditionKey == "epub")
        #expect(session1.initialBookLocator == savedLocator)

        // 3. openReader maps proportional pageIndex / totalPages when BookLocator is absent.
        env.openReader(volume: env.continueReading[1])
        let session2 = try #require(env.activeReaderSession)
        let webLocator = try #require(session2.initialBookLocator)
        #expect(abs(webLocator.bookProgress - 0.5) < 1e-9)

        // 4. markVolume(completed: true) populates bookLocator at 1.0, and completed reopen resets locator to nil.
        env.markVolume(epubVol, completed: true)
        let completedProgress = try #require(try env.progressStore.fetchProgress(volumeID: epubVol.id, editionKey: "epub"))
        #expect(completedProgress.isCompleted == true)
        #expect(completedProgress.bookLocator?.bookProgress == 1.0)
        #expect(env.continueReading.map(\.id) == [webSyncedVol.id])

        let completedVol = try #require(try env.catalogStore.fetchVolumes(seriesID: epubSeries.id, includeEPUB: true).first)
        env.openReader(volume: completedVol)
        let reopenedCompleted = try #require(env.activeReaderSession)
        #expect(reopenedCompleted.initialPage == 0)
        #expect(reopenedCompleted.initialBookLocator == nil)

        // 5. markVolume(completed: false) populates bookLocator at 0.0 and restores unread count.
        env.markVolume(completedVol, completed: false)
        let resetProgress = try #require(try env.progressStore.fetchProgress(volumeID: epubVol.id, editionKey: "epub"))
        #expect(resetProgress.isCompleted == false)
        #expect(resetProgress.bookLocator?.bookProgress == 0.0)
    }

    @Test("Local EPUB import extracts metadata title and cover image and launches EPUB reader session")
    @MainActor
    func testLocalEPUBImportExtractsMetadataCoverAndLaunchesReader() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-local-epub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let coverBytes = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
            0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
            0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
            0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
            0x44, 0xAE, 0x42, 0x60, 0x82,
        ])

        let epubWithMetadata = tempRoot.appendingPathComponent("opaque-filename-01.epub")
        try makeMinimalEPUB(
            at: epubWithMetadata,
            title: "光の庭園",
            coverData: coverBytes
        )

        let epubWithoutTitle = tempRoot.appendingPathComponent("無題の本.epub")
        try makeMinimalEPUB(
            at: epubWithoutTitle,
            title: nil,
            coverData: nil
        )

        let db = try DatabaseManager.inMemory()
        let storageDir = tempRoot.appendingPathComponent("LocalStorage", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            localStorageDirectory: storageDir,
            epubCacheDirectory: cacheDir,
            userDefaults: defaults
        )

        let imported = try await env.importLocalEPUBFiles([epubWithMetadata, epubWithoutTitle])
        #expect(imported.importedCount == 2)
        #expect(env.series.count == 2)

        let titledSeries = try #require(env.series.first { $0.title == "光の庭園" })
        let fallbackSeries = try #require(env.series.first { $0.title == "無題の本" })

        let titledCoverURL = try #require(titledSeries.coverURL)
        #expect(titledCoverURL.isFileURL)
        #expect(try Data(contentsOf: titledCoverURL) == coverBytes)
        #expect(fallbackSeries.coverURL == nil)

        let titledVols = try env.catalogStore.fetchVolumes(seriesID: titledSeries.id, includeEPUB: true)
        #expect(titledVols.count == 1)
        let vol = titledVols[0]
        #expect(vol.mediaKind == .epub)
        #expect(vol.title == "光の庭園")
        #expect(vol.coverURL == titledCoverURL)
        #expect(vol.editions.count == 1)
        #expect(vol.editions[0].mediaKind == .epub)
        #expect(vol.editions[0].label == "EPUB")

        // Reader launch + local EPUB resolution without network.
        env.openReader(volume: vol)
        let session = try #require(env.activeReaderSession)
        #expect(session.volume.mediaKind == .epub)
        #expect(session.editions.count == 1)
        let resolvedURL = try await env.resolveLocalEPUBFile(for: session.volume, edition: session.editions[0])
        #expect(resolvedURL == vol.editions[0].remoteURL)
        let parsedArchive = try EPUBArchive(fileURL: resolvedURL)
        #expect(parsedArchive.metadata.title == "光の庭園")

        // Invalid EPUB is reported and leaves no directory behind.
        let badEPUB = tempRoot.appendingPathComponent("corrupt.epub")
        try Data("not-a-zip".utf8).write(to: badEPUB)
        let rejected = try await env.importLocalEPUBFiles([badEPUB])
        #expect(rejected.importedCount == 0)
        #expect(rejected.failures.map(\.fileName) == ["corrupt.epub"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: storageDir.appendingPathComponent("local").path).count == 2)
    }

    @Test("Remote Taiyaku EPUB prepares book editions, caches on open with auth, and syncs book progress")
    @MainActor
    func testRemoteTaiyakuEPUBCacheOnOpenAndProgressSync() async throws {
        let host = "taiyaku-epub-\(UUID().uuidString.lowercased()).local"
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-remote-epub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let jaEPUBURL = tempRoot.appendingPathComponent("ja.epub")
        let enEPUBURL = tempRoot.appendingPathComponent("en.epub")
        try makeMinimalEPUB(at: jaEPUBURL, title: "こころ", coverData: nil)
        try makeMinimalEPUB(at: enEPUBURL, title: "Kokoro", coverData: nil)
        let jaEPUBData = try Data(contentsOf: jaEPUBURL)
        let enEPUBData = try Data(contentsOf: enEPUBURL)
        let jaSHA256 = SHA256.hash(data: jaEPUBData).map { String(format: "%02x", $0) }.joined()
        let enSHA256 = SHA256.hash(data: enEPUBData).map { String(format: "%02x", $0) }.joined()

        let downloadCountJA = AppUITestBox(0)
        let putPayloads = AppUITestBox<[TaiyakuPutProgressRequestDTO]>([])
        let expectedAuth = SourceCredentials.apiKey("tyk_epub_secret").authorizationHeaderValue

        let sidecarJSON = """
        {
          "taiyaku": 1,
          "work": { "title": "Kokoro", "reading": "rtl" },
          "editions": {
            "ja": {
              "label": "Japanese EPUB",
              "members": [{ "path": "kokoro-ja.epub", "sha256": "\(jaSHA256)", "pages": 101 }],
              "spreads": [],
              "book": true
            },
            "en": {
              "label": "English EPUB",
              "members": [{ "path": "kokoro-en.epub", "sha256": "\(enSHA256)", "pages": 201 }],
              "spreads": [],
              "book": true
            }
          },
          "hub": "ja",
          "alignments": []
        }
        """

        let progressJSON = """
        {
          "positions": [
            { "edition": "ja", "slot": 50, "updated": "2099-01-01 00:00:00" }
          ]
        }
        """

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let method = request.httpMethod ?? "GET"
            #expect(request.value(forHTTPHeaderField: "Authorization") == expectedAuth)

            if method == "GET" && url.path == "/api/works/kokoro-novel" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(sidecarJSON.utf8)
                )
            }
            if method == "GET" && url.path == "/api/works/kokoro-novel/progress" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(progressJSON.utf8)
                )
            }
            if method == "GET" && url.path == "/api/works/kokoro-novel/ja/download" {
                downloadCountJA.modify { $0 += 1 }
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/epub+zip"])!,
                    jaEPUBData
                )
            }
            if method == "GET" && url.path == "/api/works/kokoro-novel/en/download" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/epub+zip"])!,
                    enEPUBData
                )
            }
            if method == "PUT" && url.path == "/api/works/kokoro-novel/progress" {
                if let body = AppUITestURLProtocol.readBody(from: request),
                   let dto = try? JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: body)
                {
                    putPayloads.modify { $0.append(dto) }
                }
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let creds = InMemoryCredentialProvider(initial: ["source.tyk-1": .apiKey("tyk_epub_secret")])
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            credentials: creds,
            epubCacheDirectory: cacheDir,
            userDefaults: defaults,
            urlSession: session,
            progressSyncDebounceInterval: .milliseconds(30)
        )
        let source = Source(
            id: "tyk-1",
            kind: .taiyaku,
            name: "Books",
            baseURL: URL(string: "https://\(host)")!,
            authRef: "source.tyk-1"
        )
        try env.catalogStore.upsertSources([source])

        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "kokoro-novel")
        let jaEd = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: "kokoro-novel", key: "ja"),
            key: "ja",
            label: "JA",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: volID
        )
        let vol = Volume(
            id: volID,
            sourceID: source.id,
            seriesID: "tyk-1:series:1",
            title: "Kokoro",
            mediaKind: .epub,
            editions: [jaEd]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "tyk-1:series:1", sourceID: source.id, title: "Soseki", volumeCount: 1, unreadCount: 1)],
            volumes: [vol],
            editions: [jaEd]
        )
        env.reloadFromStore()

        // 1. prepareTaiyakuReader keeps book editions, discovers "en", and adopts remote bookProgress.
        let prep = try await env.prepareTaiyakuReader(for: vol, currentEditions: [jaEd])
        #expect(prep.comicEditions.isEmpty)
        #expect(prep.bookEditions.map(\.key).sorted() == ["en", "ja"])
        #expect(prep.resolvedEditionKey == "ja")
        #expect(prep.didAdoptRemoteProgress == true)
        let adoptedLocator = try #require(prep.resolvedBookLocator)
        #expect(abs(adoptedLocator.bookProgress - 0.5) < 1e-9)

        // 2. resolveLocalEPUBFile downloads with Authorization header, caches atomically, and hits cache on second call.
        let hydratedJA = try #require(prep.bookEditions.first { $0.key == "ja" })
        let cachedJAURL = try await env.resolveLocalEPUBFile(for: vol, edition: hydratedJA)
        #expect(downloadCountJA.get() == 1)
        #expect(
            cachedJAURL.deletingLastPathComponent().standardizedFileURL
                == env.epubCacheDirectory(forSourceID: source.id).standardizedFileURL
        )
        #expect(cachedJAURL.pathExtension == "epub")
        #expect(EPUBArchive.isEPUBArchive(at: cachedJAURL))

        let cachedJAURL2 = try await env.resolveLocalEPUBFile(for: vol, edition: hydratedJA)
        #expect(downloadCountJA.get() == 1)
        #expect(cachedJAURL2 == cachedJAURL)

        // Also resolves second edition on demand (edition switching).
        let hydratedEN = try #require(prep.bookEditions.first { $0.key == "en" })
        let cachedENURL = try await env.resolveLocalEPUBFile(for: vol, edition: hydratedEN)
        #expect(cachedENURL != cachedJAURL)
        #expect(try EPUBArchive(fileURL: cachedENURL).metadata.title == "Kokoro")

        // 3. saveProgress with BookLocator syncs scaled slot + epub end observation.
        env.saveProgress(
            ReadingProgress(
                volumeID: volID,
                editionKey: "ja",
                pageIndex: 600,
                totalPages: 1000,
                isCompleted: false,
                updatedAt: Date(),
                bookLocator: BookLocator(chapterIndex: 1, chapterProgress: 0.25, bookProgress: 0.6)
            ),
            sourceID: source.id,
            seriesID: vol.seriesID,
            refreshUI: false,
            debounceSync: true
        )
        await env.waitForPendingProgressSyncs()
        let syncedMid = try #require(putPayloads.get().last)
        #expect(syncedMid.edition == "ja")
        #expect(syncedMid.slot == 60)
        #expect(syncedMid.end == nil)

        // 4. markVolume(completed: true) sends epub end observation with revision.
        env.markVolume(vol, completed: true)
        await env.waitForPendingProgressSyncs()
        let syncedEnd = try #require(putPayloads.get().last)
        #expect(syncedEnd.slot == 100)
        #expect(syncedEnd.end == TaiyakuEndObservationDTO(kind: "epub", at: nil, revision: "epub-v1:\(jaSHA256):101"))
    }

    @Test("OPDS EPUB supports openOPDSPublication cache-on-open, enqueueOPDSPublicationDownload, and openDownloadedRecord")
    @MainActor
    func testOPDSEPUBOpenDownloadEnqueueAndOpenDownloadedRecord() async throws {
        let host = "opds-epub-\(UUID().uuidString.lowercased()).local"
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-opds-epub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let epubFileURL = tempRoot.appendingPathComponent("opds-book.epub")
        try makeMinimalEPUB(at: epubFileURL, title: "OPDS Novel", coverData: nil)
        let epubData = try Data(contentsOf: epubFileURL)
        let expectedAuth = SourceCredentials.basic(username: "reader", password: "pw").authorizationHeaderValue

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/books/novel-1.epub" {
                #expect(request.value(forHTTPHeaderField: "Authorization") == expectedAuth)
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/epub+zip"])!,
                    epubData
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = CapturingTransport()
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: tempRoot.appendingPathComponent("Downloads", isDirectory: true)
        )
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let creds = InMemoryCredentialProvider(initial: [
            "source.opds-epub": .basic(username: "reader", password: "pw"),
        ])
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            downloadManager: manager,
            credentials: creds,
            epubCacheDirectory: cacheDir,
            userDefaults: defaults,
            urlSession: session
        )
        let opdsSource = Source(
            id: "opds-epub",
            kind: .opds,
            name: "Calibre OPDS",
            baseURL: URL(string: "https://\(host)/opds")!,
            authRef: "source.opds-epub"
        )
        try env.catalogStore.upsertSources([opdsSource])
        env.reloadFromStore()

        let acqURL = URL(string: "https://\(host)/books/novel-1.epub")!
        let epubPub = OPDSPublication(
            id: "novel-1",
            title: "OPDS Novel",
            series: OPDSSeriesInfo(name: "OPDS Novels", identifier: "opds-novels", position: 1),
            links: [
                OPDSLink(
                    href: acqURL,
                    type: "application/epub+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
            ]
        )

        // 1. openOPDSPublication creates a .epub ReaderSession and restores saved BookLocator.
        let opdsVolID = "\(opdsSource.id):vol:\(epubPub.id)"
        let savedLocator = BookLocator(chapterIndex: 1, chapterProgress: 0.5, bookProgress: 0.65)
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: opdsVolID,
                editionKey: "default",
                pageIndex: 650,
                totalPages: 1000,
                isCompleted: false,
                bookLocator: savedLocator
            ),
            needsSync: false
        )

        try await env.openOPDSPublication(epubPub, source: opdsSource)
        let openSession = try #require(env.activeReaderSession)
        #expect(openSession.volume.mediaKind == .epub)
        #expect(openSession.editions.count == 1)
        #expect(openSession.editions[0].mediaKind == .epub)
        #expect(openSession.editions[0].remoteURL == acqURL)
        #expect(openSession.initialBookLocator == savedLocator)

        let cachedURL = try await env.resolveLocalEPUBFile(for: openSession.volume, edition: openSession.editions[0])
        #expect(EPUBArchive.isEPUBArchive(at: cachedURL))

        // 2. enqueueOPDSPublicationDownload persists .epub series/volume/edition and starts .epub download.
        try env.enqueueOPDSPublicationDownload(epubPub, source: opdsSource)
        #expect(transport.startedRequests.count == 1)
        #expect(transport.startedRequests[0].remoteURL == acqURL)
        #expect(transport.startedRequests[0].authHeader?.headerValue == expectedAuth)
        #expect(env.series.contains { $0.title == "OPDS Novels" })
        let indexedVols = try env.catalogStore.fetchVolumes(seriesID: "\(opdsSource.id):series:opds-novels", includeEPUB: true)
        #expect(indexedVols.count == 1)
        #expect(indexedVols[0].mediaKind == .epub)
        #expect(indexedVols[0].editions.first?.mediaKind == .epub)
        #expect(indexedVols[0].editions.first?.label == "EPUB")

        // 3. openDownloadedRecord detects unindexed downloaded EPUB and opens BookReaderView session with locator.
        let orphanEPUB = manager.destinationURL(
            sourceID: "orphan-src",
            volumeID: "orphan-src:vol:dl-book",
            editionKey: "default",
            mediaKind: .epub
        )
        try FileManager.default.createDirectory(at: orphanEPUB.deletingLastPathComponent(), withIntermediateDirectories: true)
        try epubData.write(to: orphanEPUB)
        try downloadStore.enqueue(
            sourceID: "orphan-src",
            volumeID: "orphan-src:vol:dl-book",
            editionKey: "default",
            remoteURL: URL(string: "https://example.com/orphan.epub")!
        )
        try downloadStore.updateState(
            sourceID: "orphan-src",
            volumeID: "orphan-src:vol:dl-book",
            editionKey: "default",
            state: .completed(localPath: orphanEPUB.path, byteSize: Int64(epubData.count))
        )
        let dlManagerReloaded = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: tempRoot.appendingPathComponent("Downloads", isDirectory: true)
        )
        let envReloaded = AppEnvironment(
            database: db,
            downloadManager: dlManagerReloaded,
            epubCacheDirectory: cacheDir,
            userDefaults: defaults
        )
        let orphanLocator = BookLocator(chapterIndex: 1, chapterProgress: 0.2, bookProgress: 0.4)
        try envReloaded.progressStore.saveProgress(
            ReadingProgress(
                volumeID: "orphan-src:vol:dl-book",
                editionKey: "default",
                pageIndex: 400,
                totalPages: 1000,
                isCompleted: false,
                bookLocator: orphanLocator
            ),
            needsSync: false
        )

        let recordID = DownloadManager.downloadID(sourceID: "orphan-src", volumeID: "orphan-src:vol:dl-book", editionKey: "default")
        let record = try #require(dlManagerReloaded.record(for: recordID))
        envReloaded.openDownloadedRecord(record, catalogVolume: nil)
        let dlSession = try #require(envReloaded.activeReaderSession)
        #expect(dlSession.volume.mediaKind == .epub)
        #expect(dlSession.editions.first?.mediaKind == .epub)
        #expect(dlSession.editions.first?.label == "EPUB")
        #expect(dlSession.initialBookLocator == orphanLocator)
        let resolvedOffline = try await envReloaded.resolveLocalEPUBFile(for: dlSession.volume, edition: dlSession.editions[0])
        #expect(resolvedOffline == orphanEPUB)
    }

    @Test("resolveLocalEPUBFile handles corrupt cache recovery, invalid server payloads, file-URL safety, and mixed-edition routing")
    @MainActor
    func testEPUBCacheSafetyMixedEditionsAndPreferencesPersistence() async throws {
        let host = "taiyaku-epub-edge-\(UUID().uuidString.lowercased()).local"
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-epub-edge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let validEPUB = tempRoot.appendingPathComponent("valid.epub")
        try makeMinimalEPUB(at: validEPUB, title: "Valid Book", coverData: nil)
        let validEPUBData = try Data(contentsOf: validEPUB)
        let cbzFile = tempRoot.appendingPathComponent("comic.cbz")
        try makeMinimalCBZ(at: cbzFile)

        let returnValidEPUB = AppUITestBox(false)
        let fetchCount = AppUITestBox(0)

        let mixedSidecarJSON = """
        {
          "taiyaku": 1,
          "work": { "title": "Mixed", "reading": "rtl" },
          "editions": {
            "raw": { "label": "Raw", "members": [{ "path": "raw.cbz", "sha256": "aaaa", "pages": 10 }], "spreads": [] },
            "novel": { "label": "Novel", "members": [{ "path": "novel.epub", "sha256": "bbbb", "pages": 100 }], "spreads": [], "book": true }
          },
          "hub": "raw",
          "alignments": []
        }
        """

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/works/mixed-work" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(mixedSidecarJSON.utf8)
                )
            }
            if url.path == "/api/works/mixed-work/progress" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(#"{"positions":[{"edition":"novel","slot":25,"updated":"2099-01-01 00:00:00"}]}"#.utf8)
                )
            }
            if url.path == "/api/works/mixed-work/novel/download" {
                fetchCount.modify { $0 += 1 }
                let payload = returnValidEPUB.get() ? validEPUBData : Data("<html>Not an EPUB</html>".utf8)
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/epub+zip"])!,
                    payload
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let storageDir = tempRoot.appendingPathComponent("LocalStorage", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            localStorageDirectory: storageDir,
            epubCacheDirectory: cacheDir,
            userDefaults: defaults,
            urlSession: session
        )
        let source = Source(id: "tyk-mix", kind: .taiyaku, name: "Mixed", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "mixed-work")
        let comicEd = Edition(id: "\(volID):raw", key: "raw", label: "Raw", pageCount: 10, isDefault: true, mediaKind: .comic, volumeID: volID)
        let novelEd = Edition(id: "\(volID):novel", key: "novel", label: "Novel", pageCount: 100, isDefault: false, mediaKind: .epub, volumeID: volID)
        let mixedVol = Volume(id: volID, sourceID: source.id, seriesID: "tyk-mix:s:1", title: "Mixed", mediaKind: .comic, editions: [comicEd, novelEd])
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "tyk-mix:s:1", sourceID: source.id, title: "Mixed")],
            volumes: [mixedVol],
            editions: [comicEd, novelEd]
        )
        env.reloadFromStore()

        // 1. Corrupt/non-EPUB server payload throws and writes nothing to EPUBCache.
        await #expect(throws: AppEnvironmentError.self) {
            _ = try await env.resolveLocalEPUBFile(for: mixedVol, edition: novelEd)
        }
        let cacheContentsAfterFail = (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? []
        #expect(cacheContentsAfterFail.isEmpty)

        // 2. Corrupt pre-existing cache file is purged and replaced cleanly on next fetch.
        let expectedCacheURL = env.cachedEPUBURL(for: mixedVol, edition: novelEd)
        try FileManager.default.createDirectory(
            at: expectedCacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("corrupt-cache".utf8).write(to: expectedCacheURL)
        returnValidEPUB.set(true)
        let recoveredURL = try await env.resolveLocalEPUBFile(for: mixedVol, edition: novelEd)
        #expect(recoveredURL == expectedCacheURL)
        #expect(EPUBArchive.isEPUBArchive(at: recoveredURL))
        #expect(fetchCount.get() == 2)

        // 3. Remote source with injected file:// URL is rejected instead of reading local disk.
        let injectedFileEd = Edition(
            id: "\(volID):evil",
            key: "evil",
            label: "Evil",
            pageCount: 1,
            isDefault: false,
            mediaKind: .epub,
            volumeID: volID,
            remoteURL: validEPUB
        )
        let evilSessionVol = Volume(id: volID, sourceID: source.id, seriesID: "tyk-mix:s:1", title: "Mixed", mediaKind: .epub, editions: [injectedFileEd])
        // When remoteURL is file:// on a Taiyaku source, resolvedRemoteDownloadURL constructs the HTTP download URL -> 404 from server rather than reading validEPUB directly.
        await #expect(throws: Error.self) {
            _ = try await env.resolveLocalEPUBFile(for: evilSessionVol, edition: injectedFileEd)
        }

        // 4. Mixed volume: explicit editionKey "novel" opens EPUB session & prepares book target.
        env.openReader(volume: mixedVol, editionKey: "novel")
        let novelSession = try #require(env.activeReaderSession)
        #expect(novelSession.editions.map(\.key) == ["novel"])
        #expect(novelSession.initialEditionKey == "novel")

        let mixedPrep = try await env.prepareTaiyakuReader(for: mixedVol, currentEditions: [comicEd, novelEd], explicitEditionKey: "novel")
        #expect(mixedPrep.isBookTarget == true)
        #expect(mixedPrep.bookEditions.map(\.key) == ["novel"])
        #expect(mixedPrep.resolvedEditionKey == "novel")
        let mixedLocator = try #require(mixedPrep.resolvedBookLocator)
        #expect(abs(mixedLocator.bookProgress - (25.0 / 99.0)) < 1e-9)

        // 5. importLocalArchives imports mixed [CBZ, EPUB] batch cleanly.
        let mixedImportCount = try await env.importLocalArchives([cbzFile, validEPUB])
        #expect(mixedImportCount.importedCount == 2)
        #expect(env.series.contains { $0.title == "Valid Book" })
        #expect(env.series.contains { $0.title == "comic" })

        // 6. BookReaderPreferences persist via AppEnvironment.preferences.bookPreferences.
        var customBookPrefs = BookReaderPreferences.default
        customBookPrefs.theme = .midnight
        customBookPrefs.fontFamily = .newYork
        customBookPrefs.fontSize = 23.0
        customBookPrefs.layoutMode = .scroll
        env.preferences.bookPreferences = customBookPrefs

        let envReloadedPrefs = AppEnvironment(database: db, userDefaults: defaults)
        #expect(envReloadedPrefs.preferences.bookPreferences == customBookPrefs)
    }

    @Test("LibraryMediaClassifier detects mixed libraries, loads CatalogStore kinds, and filters series and Continue Reading")
    @MainActor
    func testLibraryMediaFilterAndClassifier() async throws {
        let db = try DatabaseManager.inMemory()
        let catalogStore = CatalogStore(database: db)
        let source = Source(id: "src-1", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://example.com")!)
        try catalogStore.upsertSources([source])

        let mangaSeries = Series(id: "s-manga", sourceID: source.id, title: "Manga Only", volumeCount: 1, unreadCount: 1)
        let mangaEd = Edition(id: "v-manga:cbz", key: "cbz", label: "CBZ", pageCount: 20, isDefault: true, mediaKind: .comic, volumeID: "v-manga")
        let mangaVol = Volume(id: "v-manga", sourceID: source.id, seriesID: mangaSeries.id, title: "Manga Vol 1", mediaKind: .comic, editions: [mangaEd])

        let bookSeries = Series(id: "s-book", sourceID: source.id, title: "Book Only", volumeCount: 1, unreadCount: 1)
        let bookEd = Edition(id: "v-book:epub", key: "epub", label: "EPUB", pageCount: 0, isDefault: true, mediaKind: .epub, volumeID: "v-book")
        let bookVol = Volume(id: "v-book", sourceID: source.id, seriesID: bookSeries.id, title: "Novel Vol 1", mediaKind: .epub, editions: [bookEd])

        let mixedSeries = Series(id: "s-mixed", sourceID: source.id, title: "Mixed Series", volumeCount: 1, unreadCount: 1)
        let mixedComicEd = Edition(id: "v-mixed:raw", key: "raw", label: "Raw", pageCount: 24, isDefault: true, mediaKind: .comic, volumeID: "v-mixed")
        let mixedBookEd = Edition(id: "v-mixed:novel", key: "novel", label: "Novel", pageCount: 120, isDefault: false, mediaKind: .epub, volumeID: "v-mixed")
        let mixedVol = Volume(
            id: "v-mixed",
            sourceID: source.id,
            seriesID: mixedSeries.id,
            title: "Mixed Vol 1",
            mediaKind: .comic,
            editions: [mixedComicEd, mixedBookEd],
            progress: ReadingProgress(
                volumeID: "v-mixed",
                editionKey: "novel",
                pageIndex: 30,
                totalPages: 120,
                bookLocator: BookLocator(chapterIndex: 1, chapterProgress: 0.2, bookProgress: 0.25)
            )
        )

        let emptySeries = Series(id: "s-empty", sourceID: source.id, title: "Empty Series", volumeCount: 0, unreadCount: 0)

        // Comic-only library does not show dual-media filter.
        try catalogStore.upsertCatalog(sourceID: source.id, series: [mangaSeries], volumes: [mangaVol], editions: [mangaEd])
        let comicOnlyKinds = LibraryMediaClassifier.loadMediaKindsBySeriesID(for: [mangaSeries], catalogStore: catalogStore)
        #expect(!LibraryMediaClassifier.hasBothMediaKinds(for: [mangaSeries], mediaKindsBySeriesID: comicOnlyKinds))

        // Book-only library does not show dual-media filter.
        try catalogStore.upsertCatalog(sourceID: source.id, series: [bookSeries], volumes: [bookVol], editions: [bookEd])
        let bookOnlyKinds = LibraryMediaClassifier.loadMediaKindsBySeriesID(for: [bookSeries], catalogStore: catalogStore)
        #expect(!LibraryMediaClassifier.hasBothMediaKinds(for: [bookSeries], mediaKindsBySeriesID: bookOnlyKinds))

        // Mixed library shows dual-media filter and filters accurately.
        try catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [mangaSeries, bookSeries, mixedSeries, emptySeries],
            volumes: [mangaVol, bookVol, mixedVol],
            editions: [mangaEd, bookEd, mixedComicEd, mixedBookEd]
        )
        let allSeries = [mangaSeries, bookSeries, mixedSeries, emptySeries]
        let allKinds = LibraryMediaClassifier.loadMediaKindsBySeriesID(for: allSeries, catalogStore: catalogStore)
        #expect(LibraryMediaClassifier.hasBothMediaKinds(for: allSeries, mediaKindsBySeriesID: allKinds))

        #expect(allSeries.filter { LibraryMediaClassifier.matches(.all, kinds: allKinds[$0.id] ?? []) }.map(\.id) == ["s-manga", "s-book", "s-mixed", "s-empty"])
        #expect(allSeries.filter { LibraryMediaClassifier.matches(.manga, kinds: allKinds[$0.id] ?? []) }.map(\.id) == ["s-manga", "s-mixed"])
        #expect(allSeries.filter { LibraryMediaClassifier.matches(.books, kinds: allKinds[$0.id] ?? []) }.map(\.id) == ["s-book", "s-mixed"])

        // Continue Reading volume filtering treats mixed volume with active EPUB progress as .epub.
        #expect(LibraryMediaClassifier.effectiveMediaKind(for: mangaVol) == .comic)
        #expect(LibraryMediaClassifier.effectiveMediaKind(for: bookVol) == .epub)
        #expect(LibraryMediaClassifier.effectiveMediaKind(for: mixedVol) == .epub)
        #expect(LibraryMediaClassifier.matches(.books, volume: mixedVol))
        #expect(!LibraryMediaClassifier.matches(.manga, volume: mixedVol))
    }

    @Test("VolumeProgressFormatter renders % captions for EPUBs and page counts for comics")
    func testVolumeProgressFormatter() {
        let epubEd = Edition(id: "e1", key: "default", label: "EPUB", pageCount: 120, isDefault: true, mediaKind: .epub, volumeID: "v1")
        let epubWithLocator = Volume(
            id: "v1",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Book",
            mediaKind: .epub,
            editions: [epubEd],
            progress: ReadingProgress(
                volumeID: "v1",
                editionKey: "default",
                pageIndex: 420,
                totalPages: 1000,
                bookLocator: BookLocator(chapterIndex: 3, chapterProgress: 0.5, bookProgress: 0.42)
            )
        )
        #expect(Self.continueCaption(for: epubWithLocator) == "42%")
        Self.expectLineFraction(0.42, epubWithLocator)
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: epubWithLocator, editions: [epubEd], showProgress: true) == "42%")

        // Fallback when bookLocator is absent on an EPUB volume.
        let epubWithoutLocator = Volume(
            id: "v2",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Book Fallback",
            mediaKind: .epub,
            editions: [epubEd],
            progress: ReadingProgress(volumeID: "v2", editionKey: "default", pageIndex: 420, totalPages: 1000)
        )
        #expect(Self.continueCaption(for: epubWithoutLocator) == "42%")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: epubWithoutLocator, editions: [epubEd], showProgress: true) == "42%")

        // A saved position with no total and no locator has no percent to show.
        var epubWithoutPercent = epubWithoutLocator
        epubWithoutPercent.progress = ReadingProgress(volumeID: "v2", editionKey: "default", pageIndex: 420, totalPages: 0)
        #expect(Self.continueCaption(for: epubWithoutPercent) == "")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: epubWithoutPercent, editions: [epubEd], showProgress: true) == nil)
        epubWithoutPercent.volumeNumber = 3
        #expect(Self.continueCaption(for: epubWithoutPercent) == "Vol. 3")

        // Unread EPUB does not show block count as pages; completed EPUB shows Completed.
        let unreadEPUB = Volume(id: "v3", sourceID: "s1", seriesID: "ser1", title: "Unread Book", mediaKind: .epub, editions: [epubEd])
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: unreadEPUB, editions: [epubEd], showProgress: true) == nil)

        let completedEPUB = Volume(
            id: "v4",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Done Book",
            mediaKind: .epub,
            editions: [epubEd],
            progress: ReadingProgress(volumeID: "v4", editionKey: "default", pageIndex: 999, totalPages: 1000, isCompleted: true)
        )
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: completedEPUB, editions: [epubEd], showProgress: true) == "Completed")
        Self.expectLineFraction(nil, completedEPUB)

        // A started comic says its page; an unread one its page count.
        let comicEd = Edition(id: "e5", key: "default", label: "CBZ", pageCount: 24, isDefault: true, mediaKind: .comic, volumeID: "v5")
        let comicVol = Volume(
            id: "v5",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Manga",
            mediaKind: .comic,
            editions: [comicEd],
            progress: ReadingProgress(volumeID: "v5", editionKey: "default", pageIndex: 4, totalPages: 24)
        )
        #expect(Self.continueCaption(for: comicVol) == "page 5")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: comicVol, editions: [comicEd], showProgress: true) == "page 5")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: comicVol, editions: [comicEd], showProgress: false) == "24 pages")
        var numbered = comicVol
        numbered.volumeNumber = 3
        #expect(Self.continueCaption(for: numbered) == "Vol. 3 · page 5")
        var finishedComic = comicVol
        finishedComic.progress?.isCompleted = true
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: finishedComic, editions: [comicEd], showProgress: false) == "24 pages")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: epubWithLocator, editions: [epubEd], showProgress: false) == nil)
        let unreadComic = Volume(id: "v6", sourceID: "s1", seriesID: "ser1", title: "Manga 2", mediaKind: .comic, editions: [comicEd])
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: unreadComic, editions: [comicEd], showProgress: true) == "24 pages")
    }

    @Test("VolumeProgressFormatter and SeriesVolumeSelector respect serverReadState without local reading_progress")
    func testVolumeProgressFormatterAndSelectorRespectServerReadState() {
        let comicEd = Edition(id: "e1", key: "raw", label: "CBZ", pageCount: 180, isDefault: true, mediaKind: .comic, volumeID: "v1")
        let serverFinished = Volume(
            id: "v1",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Vol 1",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [comicEd],
            progress: nil,
            remoteWorkID: 1,
            serverReadState: .finished
        )
        let serverUnread = Volume(
            id: "v2",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Vol 2",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [comicEd],
            progress: nil,
            remoteWorkID: 2,
            serverReadState: .unread
        )
        let serverInProgress = Volume(
            id: "v3",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Vol 3",
            volumeNumber: 3,
            mediaKind: .comic,
            editions: [comicEd],
            progress: nil,
            remoteWorkID: 3,
            serverReadState: .inProgress
        )

        Self.expectLineFraction(nil, serverFinished)
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: serverFinished, editions: [comicEd], showProgress: true) == "Completed")
        #expect(serverFinished.isFinished && !serverFinished.isInProgress && serverFinished.canMarkUnread)
        #expect(!serverInProgress.isFinished && serverInProgress.isInProgress && serverInProgress.canMarkUnread)
        #expect(!serverUnread.isFinished && !serverUnread.isInProgress && !serverUnread.canMarkUnread)

        let unread = SeriesVolumeSelector.unreadVolumes(in: [serverFinished, serverUnread, serverInProgress])
        #expect(unread.map(\.id) == ["v2", "v3"])

        // Prefers server in-progress Vol 3 over unread Vol 2 while skipping finished Vol 1.
        #expect(SeriesVolumeSelector.nextReadableVolume(in: [serverFinished, serverUnread, serverInProgress])?.id == "v3")
        // Falls back to first unread when none are in progress.
        #expect(SeriesVolumeSelector.nextReadableVolume(in: [serverFinished, serverUnread])?.id == "v2")
        // Falls back to first volume when all are finished.
        #expect(SeriesVolumeSelector.nextReadableVolume(in: [serverFinished])?.id == "v1")

        // Local incomplete progress overrides stale serverReadState == .finished.
        var localResumed = serverFinished
        localResumed.progress = ReadingProgress(volumeID: "v1", editionKey: "raw", pageIndex: 9, totalPages: 180, isCompleted: false)
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: localResumed, editions: [comicEd], showProgress: true) == "page 10")
        #expect(SeriesVolumeSelector.unreadVolumes(in: [localResumed]).map(\.id) == ["v1"])
        #expect(SeriesVolumeSelector.nextReadableVolume(in: [localResumed, serverUnread])?.id == "v1")
    }

    private static func serverPlacedVolume(_ kind: MediaKind, place: ServerPlace?) -> Volume {
        Volume(
            id: "v3",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Vol 3",
            volumeNumber: 3,
            mediaKind: kind,
            editions: [
                Edition(id: "e3", key: "raw", label: "Japanese Edition", pageCount: 48, isDefault: true, mediaKind: kind, volumeID: "v3"),
            ],
            remoteWorkID: 3,
            serverReadState: .inProgress,
            serverPlace: place
        )
    }

    /// All that a Continue card may say of `volume`, before it drops what does not fit.
    private static func continueCaption(for volume: Volume) -> String {
        VolumeProgressFormatter.continueCaptions(for: volume, sourceKind: .taiyaku, showPlace: true).first ?? ""
    }

    /// Checks how far the line on `volume`'s cover reaches, or with nil that it has none.
    private static func expectLineFraction(
        _ expected: Double?,
        _ volume: Volume,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let fraction = VolumeProgressFormatter.lineFraction(for: volume, editions: volume.editions)
        #expect((fraction == nil) == (expected == nil), sourceLocation: sourceLocation)
        #expect(abs((fraction ?? 0) - (expected ?? 0)) < 1e-9, sourceLocation: sourceLocation)
    }

    @Test("A volume read elsewhere shows the server's place")
    func testServerPlaceFillsAVolumeWithNoLocalProgress() {
        let place = ServerPlace(page: 19, percent: 40)
        let comic = Self.serverPlacedVolume(.comic, place: place)
        Self.expectLineFraction(0.4, comic)
        #expect(Self.continueCaption(for: comic) == "Vol. 3 · page 19")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: comic, editions: comic.editions, showProgress: true) == "page 19")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: comic, editions: comic.editions, showProgress: false) == "48 pages")

        let book = Self.serverPlacedVolume(.epub, place: place)
        Self.expectLineFraction(0.4, book)
        #expect(Self.continueCaption(for: book) == "Vol. 3 · 40%")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: book, editions: book.editions, showProgress: true) == "40%")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: book, editions: book.editions, showProgress: false) == nil)

        // A server that sends no place leaves nothing to say about how far it is read.
        let unplaced = Self.serverPlacedVolume(.comic, place: nil)
        Self.expectLineFraction(nil, unplaced)
        #expect(Self.continueCaption(for: unplaced) == "Vol. 3")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: unplaced, editions: unplaced.editions, showProgress: true) == "48 pages")

        // The place counts only while the server calls the volume part-read.
        let otherStates: [(state: ServerReadState?, caption: String, subtitle: String)] = [
            (nil, "Vol. 3 · Up next", "48 pages"),
            (.unread, "Vol. 3 · Up next", "48 pages"),
            (.finished, "Vol. 3", "Completed"),
        ]
        for (state, caption, subtitle) in otherStates {
            var other = comic
            other.serverReadState = state
            Self.expectLineFraction(nil, other)
            #expect(Self.continueCaption(for: other) == caption)
            #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: other, editions: other.editions, showProgress: true) == subtitle)
        }
    }

    @Test("The server's place is worded by the edition the server opens, whatever kind the volume is stored as")
    func testServerPlaceIsWordedByTheEditionItIsIn() {
        func edition(_ key: String, _ kind: MediaKind, isDefault: Bool) -> Edition {
            Edition(id: key, key: key, label: key, pageCount: 48, isDefault: isDefault, mediaKind: kind, volumeID: "v3")
        }
        func expectWords(_ words: String, for volume: Volume, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(
                Self.continueCaption(for: volume) == "Vol. 3 · \(words)",
                sourceLocation: sourceLocation
            )
            #expect(
                VolumeProgressFormatter.seriesVolumeSubtitle(for: volume, editions: volume.editions, showProgress: true) == words,
                sourceLocation: sourceLocation
            )
        }

        for kind in [MediaKind.comic, .epub] {
            var volume = Self.serverPlacedVolume(kind, place: ServerPlace(page: 812, percent: 40))
            volume.editions = [edition("pages", .comic, isDefault: false), edition("text", .epub, isDefault: true)]
            expectWords("40%", for: volume)
            volume.editions = [edition("text", .epub, isDefault: false), edition("pages", .comic, isDefault: true)]
            expectWords("page 812", for: volume)
        }

        // With no edition to go by, the volume's own kind decides.
        var bare = Self.serverPlacedVolume(.comic, place: ServerPlace(page: 19, percent: 40))
        bare.editions = []
        expectWords("page 19", for: bare)
        bare.mediaKind = .epub
        expectWords("40%", for: bare)
    }

    @Test("A percent above 100 fills the line and no more, and one below 0 leaves it empty")
    func testServerPlaceFractionStaysBetweenZeroAndOne() {
        Self.expectLineFraction(1, Self.serverPlacedVolume(.comic, place: ServerPlace(page: 48, percent: 130)))
        Self.expectLineFraction(0, Self.serverPlacedVolume(.comic, place: ServerPlace(page: 1, percent: -30)))
    }

    @Test("The device's place is worded by the edition being read, whatever kind the volume is stored as")
    func testLocalPlaceIsWordedByTheEditionItIsIn() {
        for kind in [MediaKind.comic, .epub] {
            var volume = Self.serverPlacedVolume(kind, place: nil)
            volume.editions = [
                Edition(id: "text", key: "text", label: "Text", pageCount: 0, isDefault: true, mediaKind: .epub, volumeID: "v3"),
                Edition(id: "pages", key: "pages", label: "Pages", pageCount: 48, isDefault: false, mediaKind: .comic, volumeID: "v3"),
            ]
            let places: [(edition: String, page: Int, of: Int, words: String, fraction: Double)] = [
                ("pages", 11, 48, "page 12", 0.25),
                ("text", 5, 11, "50%", 0.5),
            ]
            for (edition, page, pages, words, fraction) in places {
                volume.progress = ReadingProgress(volumeID: "v3", editionKey: edition, pageIndex: page, totalPages: pages)
                #expect(Self.continueCaption(for: volume) == "Vol. 3 · \(words)")
                #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: volume, editions: volume.editions, showProgress: true) == words)
                Self.expectLineFraction(fraction, volume)
            }
        }
    }

    @Test("The device's own position beats the server's place")
    func testLocalProgressBeatsServerPlace() {
        var comic = Self.serverPlacedVolume(.comic, place: ServerPlace(page: 19, percent: 40))
        comic.progress = ReadingProgress(volumeID: "v3", editionKey: "raw", pageIndex: 11, totalPages: 48)
        Self.expectLineFraction(0.25, comic)
        #expect(Self.continueCaption(for: comic) == "Vol. 3 · page 12")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: comic, editions: comic.editions, showProgress: true) == "page 12")

        // A local position with no percent stays wordless instead of borrowing the server's.
        var book = Self.serverPlacedVolume(.epub, place: ServerPlace(page: 19, percent: 40))
        book.progress = ReadingProgress(volumeID: "v3", editionKey: "raw", pageIndex: 420, totalPages: 0)
        Self.expectLineFraction(nil, book)
        #expect(Self.continueCaption(for: book) == "Vol. 3")
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: book, editions: book.editions, showProgress: true) == nil)
    }

    @Test("A Continue caption names every volume the file covers")
    func testContinueReadingCaptionGivesTheVolumeRange() {
        var volume = Self.serverPlacedVolume(.comic, place: nil)
        volume.volumeNumber = 1
        volume.volumeEnd = 3
        volume.progress = ReadingProgress(volumeID: "v3", editionKey: "raw", pageIndex: 2, totalPages: 48)
        #expect(Self.continueCaption(for: volume) == "Vol. 1–3 · page 3")
        volume.volumeEnd = nil
        #expect(Self.continueCaption(for: volume) == "Vol. 1 · page 3")
    }

    @Test("A volume that Continue Reading suggests says Up next, and has no line")
    func aSuggestedVolumeSaysUpNext() {
        func captions(_ state: ServerReadState?, sourceKind: SourceKind = .taiyaku, showPlace: Bool = true) -> [String] {
            var volume = Self.serverPlacedVolume(.comic, place: nil)
            volume.volumeNumber = 2
            volume.serverReadState = state
            Self.expectLineFraction(nil, volume)
            return VolumeProgressFormatter.continueCaptions(for: volume, sourceKind: sourceKind, showPlace: showPlace)
        }

        for state in [ServerReadState.unread, nil] {
            #expect(captions(state) == ["Vol. 2 · Up next", "Up next"])
            #expect(captions(state, sourceKind: .local) == ["Up next"])
            #expect(captions(state, showPlace: false) == ["Vol. 2"])
        }
        // Part-read elsewhere, on a server that gives no place.
        #expect(captions(.inProgress) == ["Vol. 2"])
    }

    @Test("Only a part-read volume with a known figure carries a line, as long as the share read")
    func testLineFractionIsForAPartReadVolumeWithAKnownFigure() {
        /// Every one of these has a server's place too, which the device's own position beats.
        func read(
            _ kind: MediaKind,
            page: Int,
            of pages: Int,
            bookProgress: Double? = nil,
            completed: Bool = false
        ) -> Volume {
            var volume = Self.serverPlacedVolume(kind, place: ServerPlace(page: 19, percent: 40))
            volume.progress = ReadingProgress(
                volumeID: volume.id,
                editionKey: "raw",
                pageIndex: page,
                totalPages: pages,
                isCompleted: completed,
                bookLocator: bookProgress.map { BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: $0) }
            )
            return volume
        }

        Self.expectLineFraction(0.25, read(.comic, page: 11, of: 48))
        Self.expectLineFraction(nil, read(.comic, page: 11, of: 0))
        Self.expectLineFraction(0.62, read(.epub, page: 0, of: 0, bookProgress: 0.62))
        Self.expectLineFraction(0.5, read(.epub, page: 5, of: 11))
        Self.expectLineFraction(nil, read(.epub, page: 420, of: 0))
        // Begun, and known to be at the start: a line, if the shortest.
        Self.expectLineFraction(0, read(.epub, page: 0, of: 0, bookProgress: 0))
        Self.expectLineFraction(0, read(.epub, page: 0, of: 0))
        Self.expectLineFraction(nil, read(.comic, page: 47, of: 48, completed: true))
        Self.expectLineFraction(nil, read(.epub, page: 0, of: 0, bookProgress: 1, completed: true))

        for kind in [MediaKind.comic, .epub] {
            Self.expectLineFraction(0.4, Self.serverPlacedVolume(kind, place: ServerPlace(page: 19, percent: 40)))
            Self.expectLineFraction(0, Self.serverPlacedVolume(kind, place: ServerPlace(page: 1, percent: 0)))
            Self.expectLineFraction(nil, Self.serverPlacedVolume(kind, place: nil))
            for state in [ServerReadState.unread, .finished, nil] {
                var other = Self.serverPlacedVolume(kind, place: ServerPlace(page: 19, percent: 40))
                other.serverReadState = state
                Self.expectLineFraction(nil, other)
            }
        }

        // The edition being read decides how its position counts, not the kind the volume is stored as.
        var both = read(.comic, page: 5, of: 11)
        both.editions = [
            Edition(id: "text", key: "raw", label: "Text", pageCount: 0, isDefault: false, mediaKind: .epub, volumeID: both.id),
            Edition(id: "pages", key: "pages", label: "Pages", pageCount: 48, isDefault: true, mediaKind: .comic, volumeID: both.id),
        ]
        Self.expectLineFraction(0.5, both)
    }

    @Test("A Continue caption that does not fit gives up the volume, never the place")
    func testContinueCaptionsGiveUpTheVolumeFirst() {
        var volume = Self.serverPlacedVolume(.comic, place: nil)
        volume.volumeNumber = 1
        volume.volumeEnd = 3
        #expect(VolumeProgressFormatter.continueCaptions(for: volume, sourceKind: .taiyaku, showPlace: true) == ["Vol. 1–3"])
        volume.progress = ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 187, totalPages: 400)
        #expect(
            VolumeProgressFormatter.continueCaptions(for: volume, sourceKind: .taiyaku, showPlace: true)
                == ["Vol. 1–3 · page 188", "page 188"]
        )
        #expect(VolumeProgressFormatter.continueCaptions(for: volume, sourceKind: .taiyaku, showPlace: false) == ["Vol. 1–3"])

        volume.volumeNumber = nil
        #expect(VolumeProgressFormatter.continueCaptions(for: volume, sourceKind: .taiyaku, showPlace: true) == ["page 188"])
        #expect(VolumeProgressFormatter.continueCaptions(for: volume, sourceKind: .taiyaku, showPlace: false) == [])

        let elsewhere = Self.serverPlacedVolume(.epub, place: ServerPlace(page: 812, percent: 40))
        #expect(VolumeProgressFormatter.continueCaptions(for: elsewhere, sourceKind: .taiyaku, showPlace: true) == ["Vol. 3 · 40%", "40%"])
        #expect(VolumeProgressFormatter.continueCaptions(for: elsewhere, sourceKind: .taiyaku, showPlace: false) == ["Vol. 3"])
    }

    @Test("Continue leaves out the volume number an import was given, and no other")
    @MainActor
    func testContinueCaptionsLeaveOutAnImportsNumber() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-continue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let defaults = EphemeralUserDefaults()
        let env = try AppEnvironment(
            database: .inMemory(),
            localStorageDirectory: tempRoot.appendingPathComponent("LocalStorage", isDirectory: true),
            userDefaults: defaults.defaults
        )

        let cbz = tempRoot.appendingPathComponent("Paper Lanterns v05.cbz")
        try makeMinimalCBZ(at: cbz)
        let epub = tempRoot.appendingPathComponent("Paper Harbour.epub")
        try makeMinimalEPUB(at: epub, title: "Paper Harbour", coverData: nil)
        #expect(try await env.importLocalArchives([cbz, epub]).importedCount == 2)
        for series in env.series {
            for volume in try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true) {
                try env.progressStore.saveProgress(ReadingProgress(
                    volumeID: volume.id,
                    editionKey: volume.editions[0].key,
                    pageIndex: 18,
                    totalPages: 200,
                    bookLocator: volume.mediaKind == .epub ? BookLocator(chapterIndex: 1, chapterProgress: 0, bookProgress: 0.45) : nil
                ))
            }
        }
        env.reloadFromStore()

        func captions(of kind: MediaKind, showPlace: Bool) throws -> [String] {
            let volume = try #require(env.continueReading.first { $0.mediaKind == kind })
            // The order of the volumes in a series reads the number, so it stays stored.
            #expect(volume.volumeNumber == 1)
            let sourceKind = env.source(id: volume.sourceID)?.kind
            return VolumeProgressFormatter.continueCaptions(for: volume, sourceKind: sourceKind, showPlace: showPlace)
        }
        #expect(try captions(of: .comic, showPlace: true) == ["page 19"])
        #expect(try captions(of: .epub, showPlace: true) == ["45%"])
        #expect(try captions(of: .comic, showPlace: false) == [])

        let numbered = Self.serverPlacedVolume(.comic, place: ServerPlace(page: 19, percent: 40))
        for kind in [SourceKind.taiyaku, .opds] {
            let captions = VolumeProgressFormatter.continueCaptions(for: numbered, sourceKind: kind, showPlace: true)
            #expect(captions == ["Vol. 3 · page 19", "page 19"])
        }
    }

    @Test("LocalImportTypes allows ZIP, CBZ, and EPUB container UTTypes without duplicates")
    func testLocalImportAllowedContentTypes() {
        let types = LocalImportTypes.allowedContentTypes
        #expect(types.contains(.zip))
        if let cbz = UTType(filenameExtension: "cbz") {
            #expect(types.contains(cbz))
        }
        if let epubExt = UTType(filenameExtension: "epub") {
            #expect(types.contains(epubExt))
        }
        if let epubContainer = UTType("org.idpf.epub-container") {
            #expect(types.contains(epubContainer))
        }
        #expect(Set(types).count == types.count)
    }

    @Test("OPDSPublicationActions enables Read and Download for EPUB and streaming/acquisition comics")
    func testOPDSPublicationActionAvailability() {
        let epubAcqOnly = OPDSPublication(
            id: "epub-1",
            title: "Book 1",
            links: [
                OPDSLink(
                    href: URL(string: "https://opds.example.com/books/1.epub")!,
                    type: "application/epub+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
            ]
        )
        #expect(OPDSPublicationActions.canOpenForReading(epubAcqOnly))
        #expect(OPDSPublicationActions.canDownload(epubAcqOnly))

        let epubDirectLinkNoAcqRel = OPDSPublication(
            id: "epub-2",
            title: "Book 2",
            links: [
                OPDSLink(
                    href: URL(string: "https://opds.example.com/books/2.epub")!,
                    type: "application/epub+zip",
                    rels: ["alternate"]
                ),
            ]
        )
        #expect(OPDSPublicationActions.canOpenForReading(epubDirectLinkNoAcqRel))
        #expect(!OPDSPublicationActions.canDownload(epubDirectLinkNoAcqRel))

        let comicAcqOnly = OPDSPublication(
            id: "comic-1",
            title: "Comic 1",
            links: [
                OPDSLink(
                    href: URL(string: "https://opds.example.com/comics/1.cbz")!,
                    type: "application/vnd.comicbook+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
            ]
        )
        #expect(!OPDSPublicationActions.canOpenForReading(comicAcqOnly))
        #expect(OPDSPublicationActions.canDownload(comicAcqOnly))

        let comicStreamable = OPDSPublication(
            id: "comic-2",
            title: "Comic 2",
            links: [
                OPDSLink(
                    href: URL(string: "https://opds.example.com/comics/2.cbz")!,
                    type: "application/vnd.comicbook+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
                OPDSLink(
                    href: URL(string: "https://opds.example.com/comics/2/manifest")!,
                    type: "application/divina+json",
                    rels: ["self"]
                ),
            ]
        )
        #expect(OPDSPublicationActions.canOpenForReading(comicStreamable))
        #expect(OPDSPublicationActions.canDownload(comicStreamable))
    }

    @Test("prepareTaiyakuReader preserves .epub classification for .zip-named EPUBs when sidecar omits book field")
    @MainActor
    func testPrepareTaiyakuReaderPreservesZipNamedEPUB() async throws {
        let host = "taiyaku-zip-epub-\(UUID().uuidString.lowercased()).local"
        // Server grid knows this is a book (`book: true`), but the sidecar omits `"book"` and uses `.zip`.
        let sidecarJSON = """
        {
          "taiyaku": 1,
          "work": { "title": "Zip EPUB", "reading": "ltr" },
          "editions": {
            "default": {
              "label": "EPUB in ZIP",
              "members": [{ "path": "novel.zip", "sha256": "ziphash", "pages": 101 }],
              "spreads": []
            }
          },
          "hub": "default",
          "alignments": []
        }
        """
        let progressJSON = """
        {
          "positions": [
            { "edition": "default", "slot": 25, "updated": "2099-01-01 00:00:00" }
          ]
        }
        """

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/works/zip-epub" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(sidecarJSON.utf8)
                )
            }
            if url.path == "/api/works/zip-epub/progress" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(progressJSON.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let source = Source(id: "tyk-zip", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "zip-epub")
        let epubEdition = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: "zip-epub", key: "default"),
            key: "default",
            label: "EPUB",
            pageCount: 101,
            isDefault: true,
            mediaKind: .epub,
            volumeID: volID
        )
        let vol = Volume(
            id: volID,
            sourceID: source.id,
            seriesID: "tyk-zip:series:1",
            title: "Zip EPUB",
            mediaKind: .epub,
            editions: [epubEdition]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "tyk-zip:series:1", sourceID: source.id, title: "Zip EPUB", volumeCount: 1, unreadCount: 1)],
            volumes: [vol],
            editions: [epubEdition]
        )
        env.reloadFromStore()

        let prep = try await env.prepareTaiyakuReader(for: vol, currentEditions: [epubEdition])
        #expect(prep.isBookTarget == true)
        #expect(prep.comicEditions.isEmpty)
        #expect(prep.bookEditions.map(\.key) == ["default"])
        #expect(prep.bookEditions.first?.mediaKind == .epub)
        let locator = try #require(prep.resolvedBookLocator)
        #expect(abs(locator.bookProgress - 0.25) < 1e-9)
    }

    @Test(arguments: ["Library Author" as String?, nil]) @MainActor
    func testPrepareTaiyakuReaderPreservesSharedAuthorWhenHydratingScopedEPUB(scopedAuthor: String?) async throws {
        let host = "taiyaku-scoped-reader-\(UUID().uuidString.lowercased()).local"
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/works/scoped-book" {
                let sidecar = """
                {
                  "taiyaku": 1,
                  "work": { "title": "Scoped Book", "reading": "ltr" },
                  "editions": {
                    "raw": {
                      "label": "Novel", "book": true,
                      "members": [{ "path": "novel.epub", "sha256": "bookhash", "pages": 101 }],
                      "spreads": []
                    }
                  },
                  "hub": "raw", "alignments": []
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(sidecar.utf8))
            }
            let status = url.path == "/api/works/scoped-book/progress" ? 204 : 404
            return (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let env = AppEnvironment(
            database: try DatabaseManager.inMemory(), userDefaults: defaults, urlSession: URLSession(configuration: config)
        )
        let source = Source(id: "src", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(host)"))
        let series = Series(id: "src:series:1", sourceID: source.id, title: "Series")
        let library = TaiyakuLibrary(id: "src:library:1", sourceID: source.id, remoteID: 1, name: "Books", scanned: true, sortOrder: 0)
        let volumeID = "src:work:scoped-book"
        let staleEdition = Edition(
            id: "src:work:scoped-book:raw", key: "raw", label: "raw", pageCount: 1,
            isDefault: true, mediaKind: .comic, volumeID: volumeID
        )
        let shared = Volume(
            id: volumeID, sourceID: source.id, seriesID: series.id, title: "Scoped Book",
            mediaKind: .comic, editions: [staleEdition], author: "Global Author"
        )
        try env.catalogStore.upsertSources([source])
        try env.catalogStore.upsertCatalog(sourceID: source.id, series: [series], volumes: [shared])
        try env.catalogStore.upsertTaiyakuLibraries(
            sourceID: source.id, libraries: [library], seriesMemberships: [], volumeMemberships: []
        )
        var scopedDetail = shared
        scopedDetail.author = scopedAuthor
        try env.catalogStore.upsertSeriesDetail(
            sourceID: source.id, series: series, volumes: [scopedDetail], taiyakuLibraryID: library.id
        )
        env.reloadFromStore()

        let scoped = try #require(try env.catalogStore.fetchVolumes(seriesID: series.id, taiyakuLibraryID: library.id).first)
        #expect(scoped.author == scopedAuthor)
        let prep = try await env.prepareTaiyakuReader(for: scoped, currentEditions: scoped.editions)
        #expect(prep.isBookTarget)

        let hydrated = try #require(try env.catalogStore.fetchVolume(id: volumeID))
        #expect(hydrated.author == "Global Author")
        #expect(hydrated.mediaKind == .epub)
        #expect(hydrated.editions.map(\.mediaKind) == [.epub])
        #expect(hydrated.editions.map(\.label) == ["Novel"])
        #expect(hydrated.editions.map(\.pageCount) == [101])
        let hydratedScoped = try env.catalogStore.fetchVolumes(
            seriesID: series.id, taiyakuLibraryID: library.id, includeEPUB: true
        )
        #expect(hydratedScoped.map(\.author) == [scopedAuthor])
    }

    @Test("resolveLocalEPUBFile deduplicates concurrent callers and propagates caller cancellation cleanly")
    @MainActor
    func testResolveLocalEPUBFileDeduplicationAndCancellation() async throws {
        let host = "taiyaku-epub-cancel-\(UUID().uuidString.lowercased()).local"
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-epub-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let epubFile = tempRoot.appendingPathComponent("book.epub")
        try makeMinimalEPUB(at: epubFile, title: "Cancelable Book", coverData: nil)
        let epubData = try Data(contentsOf: epubFile)

        CancellableEPUBURLProtocol.register(host: host)
        defer { CancellableEPUBURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CancellableEPUBURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            epubCacheDirectory: cacheDir,
            userDefaults: defaults,
            urlSession: session
        )
        let source = Source(id: "tyk-cancel", kind: .taiyaku, name: "Slow", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "slow-book")
        let edA = Edition(
            id: "\(volID):a",
            key: "a",
            label: "Edition A",
            pageCount: 100,
            isDefault: true,
            mediaKind: .epub,
            volumeID: volID,
            remoteURL: URL(string: "https://\(host)/api/works/slow-book/a/download")!
        )
        let edB = Edition(
            id: "\(volID):b",
            key: "b",
            label: "Edition B",
            pageCount: 100,
            isDefault: false,
            mediaKind: .epub,
            volumeID: volID,
            remoteURL: URL(string: "https://\(host)/api/works/slow-book/b/download")!
        )
        let vol = Volume(
            id: volID,
            sourceID: source.id,
            seriesID: "tyk-cancel:s:1",
            title: "Slow Book",
            mediaKind: .epub,
            editions: [edA, edB]
        )

        // 1. Two concurrent callers for edition A deduplicate to 1 network request; cancelling caller 1
        //    unblocks caller 1 immediately with CancellationError while keeping the transfer alive for caller 2.
        var startIter = CancellableEPUBURLProtocol.startStream(host: host).makeAsyncIterator()
        var stopIter = CancellableEPUBURLProtocol.stopStream(host: host).makeAsyncIterator()

        let waiter1 = Task { @MainActor in
            try await env.resolveLocalEPUBFile(for: vol, edition: edA)
        }
        _ = await startIter.next()
        #expect(CancellableEPUBURLProtocol.requestCount(host: host) == 1)

        let waiter2 = Task { @MainActor in
            try await env.resolveLocalEPUBFile(for: vol, edition: edA)
        }
        while env.activeEPUBCacheWaiterCount(for: vol, edition: edA) < 2 {
            await Task.yield()
        }
        #expect(CancellableEPUBURLProtocol.requestCount(host: host) == 1)

        waiter1.cancel()
        do {
            _ = try await waiter1.value
            Issue.record("Expected waiter1 to throw CancellationError")
        } catch is CancellationError {
            // Expected immediate cancellation.
        } catch {
            Issue.record("Unexpected error for cancelled waiter1: \(error)")
        }

        #expect(CancellableEPUBURLProtocol.stopCount(host: host) == 0)

        CancellableEPUBURLProtocol.completeNext(host: host, data: epubData)
        let resolved2 = try await waiter2.value
        #expect(EPUBArchive.isEPUBArchive(at: resolved2))
        #expect(CancellableEPUBURLProtocol.requestCount(host: host) == 1)

        // 2. Cancelling the sole/last waiter for edition B cancels the underlying URLSession task
        //    and leaves a subsequent non-cancelled fetch free to start cleanly.
        let soleWaiter = Task { @MainActor in
            try await env.resolveLocalEPUBFile(for: vol, edition: edB)
        }
        _ = await startIter.next()
        #expect(CancellableEPUBURLProtocol.requestCount(host: host) == 2)

        soleWaiter.cancel()
        do {
            _ = try await soleWaiter.value
            Issue.record("Expected soleWaiter to throw CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch let urlError as URLError where urlError.code == .cancelled {
            // Also acceptable cancellation surface.
        }

        _ = await stopIter.next()
        #expect(CancellableEPUBURLProtocol.stopCount(host: host) == 1)
        #expect(!FileManager.default.fileExists(atPath: env.cachedEPUBURL(for: vol, edition: edB).path))

        // Fresh retry succeeds via a new transfer.
        let retryTask = Task { @MainActor in
            try await env.resolveLocalEPUBFile(for: vol, edition: edB)
        }
        _ = await startIter.next()
        #expect(CancellableEPUBURLProtocol.requestCount(host: host) == 3)
        CancellableEPUBURLProtocol.completeNext(host: host, data: epubData)
        let retriedURL = try await retryTask.value
        #expect(EPUBArchive.isEPUBArchive(at: retriedURL))
    }

    @Test("openDownloadedRecord resolves empty localPath via .epub destination fallback")
    @MainActor
    func testOpenDownloadedRecordEmptyLocalPathEPUBFallback() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-empty-localpath-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = CapturingTransport()
        let downloadsDir = tempRoot.appendingPathComponent("Downloads", isDirectory: true)
        let manager = DownloadManager(
            downloadStore: downloadStore,
            transport: transport,
            downloadsDirectory: downloadsDir
        )
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, downloadManager: manager, userDefaults: defaults)

        let sourceID = "src-empty-path"
        let volumeID = "src-empty-path:vol:b1"
        let editionKey = "default"
        let epubDest = manager.destinationURL(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            mediaKind: .epub
        )
        try FileManager.default.createDirectory(at: epubDest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try makeMinimalEPUB(at: epubDest, title: "Fallback EPUB", coverData: nil)
        let byteSize = Int64((try Data(contentsOf: epubDest)).count)

        let savedLocator = BookLocator(chapterIndex: 1, chapterProgress: 0.4, bookProgress: 0.72)
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: volumeID,
                editionKey: editionKey,
                pageIndex: 720,
                totalPages: 1000,
                isCompleted: false,
                bookLocator: savedLocator
            ),
            needsSync: false
        )

        let record = DownloadRecord(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey,
            remoteURL: URL(string: "https://example.com/fallback.epub"),
            state: .completed(localPath: "", byteSize: byteSize)
        )

        env.openDownloadedRecord(record, catalogVolume: nil)
        let session = try #require(env.activeReaderSession)
        #expect(session.volume.mediaKind == .epub)
        #expect(session.editions.first?.mediaKind == .epub)
        #expect(session.editions.first?.label == "EPUB")
        #expect(session.editions.first?.downloadState.localPath == epubDest.path)
        #expect(session.initialBookLocator == savedLocator)
    }

    @Test("openReader and prepareTaiyakuReader fall back to savedProgress.totalPages when edition.pageCount is 0")
    @MainActor
    func testZeroPageCountFallsBackToSavedProgressTotalPages() async throws {
        let host = "taiyaku-zero-total-\(UUID().uuidString.lowercased()).local"
        let sidecarJSON = """
        {
          "taiyaku": 1,
          "work": { "title": "Zero PageCount Book", "reading": "ltr" },
          "editions": {
            "default": {
              "label": "EPUB",
              "members": [{ "path": "book.epub", "sha256": "abc", "pages": 0 }],
              "spreads": [],
              "book": true
            }
          },
          "hub": "default",
          "alignments": []
        }
        """

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/works/zero-total" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(sidecarJSON.utf8)
                )
            }
            if url.path == "/api/works/zero-total/progress" {
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let source = Source(id: "tyk-z", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "zero-total")
        let edition = Edition(
            id: "\(volID):default",
            key: "default",
            label: "EPUB",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: volID
        )
        let vol = Volume(
            id: volID,
            sourceID: source.id,
            seriesID: "tyk-z:s:1",
            title: "Zero PageCount Book",
            mediaKind: .epub,
            editions: [edition]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "tyk-z:s:1", sourceID: source.id, title: "Zero PageCount Book", volumeCount: 1, unreadCount: 1)],
            volumes: [vol],
            editions: [edition]
        )
        // Saved progress has totalPages = 101 and pageIndex = 25 (no bookLocator);
        // mark unsynced so the server's 204 response does not clear it as a web unread mark.
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: volID,
                editionKey: "default",
                pageIndex: 25,
                totalPages: 101,
                isCompleted: false,
                updatedAt: Date(),
                bookLocator: nil
            ),
            needsSync: true
        )
        env.reloadFromStore()

        // 1. openReader with explicit page when edition.pageCount == 0 falls back to savedProgress.totalPages.
        env.openReader(volume: vol, editionKey: "default", page: 25)
        let explicitSession = try #require(env.activeReaderSession)
        let explicitLocator = try #require(explicitSession.initialBookLocator)
        #expect(abs(explicitLocator.bookProgress - 0.25) < 1e-9)

        // 2. openReader without explicit page also resolves proportional bookProgress = 0.25.
        env.openReader(volume: vol, editionKey: "default", page: nil)
        let resumedSession = try #require(env.activeReaderSession)
        let resumedLocator = try #require(resumedSession.initialBookLocator)
        #expect(abs(resumedLocator.bookProgress - 0.25) < 1e-9)

        // 3. prepareTaiyakuReader with explicitPage when sidecar/edition pageCount == 0 falls back to saved.totalPages.
        let prep = try await env.prepareTaiyakuReader(
            for: vol,
            currentEditions: [edition],
            explicitEditionKey: "default",
            explicitPage: 50
        )
        let prepLocator = try #require(prep.resolvedBookLocator)
        #expect(abs(prepLocator.bookProgress - 0.50) < 1e-9)
    }

    @Test("importLocalArchives preserves series cover when a subsequent file in the same batch has no cover")
    @MainActor
    func testImportLocalArchivesPreservesSeriesCoverAcrossBatch() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-batch-cover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let coverBytes = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
            0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
            0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
            0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
            0x44, 0xAE, 0x42, 0x60, 0x82,
        ])

        let firstFile = tempRoot.appendingPathComponent("vol1.epub")
        let secondFile = tempRoot.appendingPathComponent("vol2.epub")
        // Both share the same OPF <dc:title>, so they map to the same Local Imports seriesID.
        try makeMinimalEPUB(at: firstFile, title: "Shared Anthology", coverData: coverBytes)
        try makeMinimalEPUB(at: secondFile, title: "Shared Anthology", coverData: nil)

        let db = try DatabaseManager.inMemory()
        let storageDir = tempRoot.appendingPathComponent("LocalStorage", isDirectory: true)
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            localStorageDirectory: storageDir,
            userDefaults: defaults
        )

        let imported = try await env.importLocalArchives([firstFile, secondFile])
        #expect(imported.importedCount == 2)
        #expect(env.series.count == 1)

        let series = try #require(env.series.first)
        #expect(series.title == "Shared Anthology")
        #expect(series.volumeCount == 2)
        let preservedCoverURL = try #require(series.coverURL)
        #expect(try Data(contentsOf: preservedCoverURL) == coverBytes)
    }

    private func makeMinimalEPUB(
        at url: URL,
        title: String?,
        coverData: Data?,
        creatorsXML: String = ""
    ) throws {
        let titleElement = title.map { "<dc:title>\($0)</dc:title>" } ?? ""
        let coverManifest = coverData != nil
            ? #"<item id="cover-img" href="Images/cover.png" media-type="image/png" properties="cover-image"/>"#
            : ""
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" xmlns:opf="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            \(titleElement)
            \(creatorsXML)
            <dc:language>ja</dc:language>
            <dc:identifier id="uid">urn:uuid:\(UUID().uuidString)</dc:identifier>
          </metadata>
          <manifest>
            \(coverManifest)
            <item id="ch1" href="Text/ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="Text/ch2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="ch1"/>
            <itemref idref="ch2"/>
          </spine>
        </package>
        """
        let container = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        var entries: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/Text/ch1.xhtml", Data("<html><body><p>Chapter 1</p></body></html>".utf8)),
            ("OEBPS/Text/ch2.xhtml", Data("<html><body><p>Chapter 2</p></body></html>".utf8)),
        ]
        if let coverData {
            entries.append(("OEBPS/Images/cover.png", coverData))
        }
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                provider: { position, size in
                    data.subdata(in: Int(position)..<Int(position) + size)
                }
            )
        }
    }

    @Test("clearImageCache removes cached streamed EPUB files without deleting explicit downloads")
    @MainActor
    func testClearImageCacheEvictsCachedEPUBFiles() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-clear-epub-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let downloadsDir = tempRoot.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)

        let cachedEPUB = cacheDir.appendingPathComponent("abc123.epub")
        let inFlightTemp = cacheDir.appendingPathComponent("in-flight.tmp")
        let downloadedEPUB = downloadsDir.appendingPathComponent("kept.epub")
        try Data("cached".utf8).write(to: cachedEPUB)
        try Data("inflight".utf8).write(to: inFlightTemp)
        try Data("downloaded".utf8).write(to: downloadedEPUB)

        let db = try DatabaseManager.inMemory()
        let env = AppEnvironment(
            database: db,
            localStorageDirectory: downloadsDir,
            epubCacheDirectory: cacheDir,
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test")
        )

        env.clearImageCache()

        #expect(!FileManager.default.fileExists(atPath: cachedEPUB.path))
        #expect(FileManager.default.fileExists(atPath: inFlightTemp.path))
        #expect(FileManager.default.fileExists(atPath: downloadedEPUB.path))
    }

    // MARK: - Connect Deep-Link Tests

    @Test("handleIncomingURL prepares add-source request without auto-saving or clobbering existing draft")
    @MainActor
    func testHandleIncomingConnectURLPreparesAddWithoutAutoSavingOrClobberingDraft() throws {
        let db = try DatabaseManager.inMemory()
        let creds = RecordingCredentialProvider()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, credentials: creds, userDefaults: defaults)
        let manualDraft = SourceEditorDraft(
            name: "Manual Draft",
            urlText: "https://manual.example.com",
            authMode: .basic,
            username: "alice",
            password: "secret",
            deviceKeyName: "My iPad"
        )
        env.saveSourceEditorDraft(manualDraft, for: .taiyaku)

        let url = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_deep_01")!
        let handled = env.handleIncomingURL(url)

        #expect(handled == true)
        #expect(env.selectedTab == .sources)
        #expect(env.sources.isEmpty)
        #expect(creds.savedEntries.isEmpty)
        #expect(env.lastErrorMessage == nil)
        #expect(env.sourceEditorDraft(for: .taiyaku) == manualDraft)

        let request = try #require(env.pendingConnectRequest)
        #expect(request.existingSource == nil)
        #expect(request.payload.apiKey == "tyk_deep_01")
        #expect(request.payload.serverURL?.absoluteString == "https://taiyaku.example.com")
        #expect(request.draft.name == "taiyaku.example.com")
        #expect(request.draft.urlText == "https://taiyaku.example.com")
        #expect(request.draft.authMode == .apiKey)
        #expect(request.draft.apiKey == "tyk_deep_01")
    }

    @Test("handleIncomingURL matches existing Taiyaku source by normalized server URL")
    @MainActor
    func testHandleIncomingConnectURLMatchesExistingTaiyakuSourceByNormalizedURL() async throws {
        let db = try DatabaseManager.inMemory()
        let creds = RecordingCredentialProvider()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, credentials: creds, userDefaults: defaults)

        _ = try await env.saveSource(
            kind: .opds,
            name: "OPDS Mirror",
            baseURL: URL(string: "https://taiyaku.example.com")!,
            sourceCredentials: nil
        )
        _ = try await env.saveSource(
            kind: .taiyaku,
            name: "Alt Port",
            baseURL: URL(string: "https://taiyaku.example.com:8080")!,
            sourceCredentials: .apiKey("tyk_port_8080")
        )
        _ = try await env.saveSource(
            kind: .taiyaku,
            name: "Subpath",
            baseURL: URL(string: "https://taiyaku.example.com/sub")!,
            sourceCredentials: .apiKey("tyk_subpath")
        )
        let homeSource = try await env.saveSource(
            kind: .taiyaku,
            name: "Home Server",
            baseURL: URL(string: "https://taiyaku.example.com/")!,
            sourceCredentials: .apiKey("tyk_old_key")
        )
        let savedCountBefore = creds.savedEntries.count

        let url = URL(string: "taiyaku://connect?url=HTTPS%3A%2F%2FTAIYAKU.EXAMPLE.COM%3A443%2F&key=tyk_rotate_02")!
        let handled = env.handleIncomingURL(url)

        #expect(handled == true)
        let request = try #require(env.pendingConnectRequest)
        #expect(request.existingSource?.id == homeSource.id)
        #expect(request.draft.name == "Home Server")
        #expect(request.draft.urlText == "https://taiyaku.example.com/")
        #expect(request.draft.authMode == .apiKey)
        #expect(request.draft.apiKey == "tyk_rotate_02")
        #expect(request.payload.apiKey == "tyk_rotate_02")
        #expect(env.credentials(for: homeSource) == .apiKey("tyk_old_key"))
        #expect(creds.savedEntries.count == savedCountBefore)

        // Default HTTP port 80 and non-default port 8080 normalization checks.
        #expect(
            AppEnvironment.normalizedServerURLKey(URL(string: "http://lan.local:80/")!)
                == AppEnvironment.normalizedServerURLKey(URL(string: "http://lan.local")!)
        )
        #expect(
            AppEnvironment.normalizedServerURLKey(URL(string: "https://taiyaku.example.com:8080")!)
                != AppEnvironment.normalizedServerURLKey(URL(string: "https://taiyaku.example.com")!)
        )
        let lanSource = try await env.saveSource(
            kind: .taiyaku,
            name: "LAN Server",
            baseURL: URL(string: "http://lan.local")!,
            sourceCredentials: .apiKey("tyk_lan")
        )
        #expect(env.matchingTaiyakuSource(for: URL(string: "http://lan.local:80/")!)?.id == lanSource.id)
        #expect(env.matchingTaiyakuSource(for: URL(string: "https://taiyaku.example.com:8080")!)?.id != homeSource.id)
    }

    @Test("handleIncomingURL ignores non-taiyaku schemes and reports malformed taiyaku URLs")
    @MainActor
    func testHandleIncomingURLIgnoresNonTaiyakuSchemeAndReportsMalformedTaiyakuURLs() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)

        let webURL = URL(string: "https://taiyaku.example.com")!
        #expect(env.handleIncomingURL(webURL) == false)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.lastErrorMessage == nil)

        let malformedURLs = [
            "taiyaku://unknown",
            "taiyaku://connect?key=tyk_abc",
            "taiyaku://connect?url=ftp%3A%2F%2Fexample.com&key=tyk_abc",
            "taiyaku://connect?url=https%3A%2F%2Fexample.com&key=bad",
        ]
        for raw in malformedURLs {
            env.lastErrorMessage = nil
            let url = try #require(URL(string: raw))
            #expect(env.handleIncomingURL(url) == true)
            #expect(env.pendingConnectRequest == nil)
            #expect(env.lastErrorMessage != nil)
        }
    }

    @Test("handleIncomingURL defers presentation while reader session is open")
    @MainActor
    func testHandleIncomingConnectURLDefersPresentationWhileReaderIsOpen() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        let edition = Edition(id: "v1:jp", key: "jp", label: "JP", pageCount: 10, isDefault: true, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "local-1", seriesID: "s1", title: "Vol 1", editions: [edition])
        env.activeReaderSession = ReaderSession(volume: volume, editions: [edition])
        env.selectedTab = .library

        let validURL = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_reader_01")!
        #expect(env.handleIncomingURL(validURL) == true)
        #expect(env.selectedTab == .sources)
        #expect(env.activeReaderSession == nil)
        #expect(env.isAwaitingReaderDismiss == true)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest != nil)

        // Calling presentDeferredConnectRequestIfNeeded directly while UIKit dismissal is still in-flight must not promote prematurely.
        env.presentDeferredConnectRequestIfNeeded()
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest != nil)

        env.didDismissReaderSession()
        #expect(env.isAwaitingReaderDismiss == false)
        #expect(env.deferredConnectRequest == nil)
        #expect(env.pendingConnectRequest?.payload.apiKey == "tyk_reader_01")
    }

    @Test("Child modal registration defers connect presentation, bumps dismiss generation, and promotes on unregister")
    @MainActor
    func testChildModalRegistrationDefersConnectPresentationAndBumpsDismissGeneration() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        #expect(env.selectedTab == .library)
        let modalID1 = UUID()
        let modalID2 = UUID()
        env.registerChildModal(modalID1)
        env.registerChildModal(modalID2)
        #expect(env.activeChildModalIDs == Set([modalID1, modalID2]))

        let genBefore = env.modalDismissGeneration
        let url = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_child_01")!
        #expect(env.handleIncomingURL(url) == true)
        // Stay on the current tab while child modals dismiss so SwiftUI does not tear down the presenting view prematurely.
        #expect(env.selectedTab == .library)
        #expect(env.modalDismissGeneration == genBefore + 1)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest?.payload.apiKey == "tyk_child_01")

        env.presentDeferredConnectRequestIfNeeded()
        #expect(env.selectedTab == .library)
        #expect(env.pendingConnectRequest == nil)

        env.unregisterChildModal(modalID1)
        #expect(env.activeChildModalIDs == Set([modalID2]))
        #expect(env.selectedTab == .library)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest != nil)

        env.unregisterChildModal(modalID2)
        #expect(env.activeChildModalIDs.isEmpty)
        #expect(env.selectedTab == .sources)
        #expect(env.deferredConnectRequest == nil)
        #expect(env.pendingConnectRequest?.payload.apiKey == "tyk_child_01")
    }

    @Test("Malformed taiyaku URL dismisses active modals, gates root alert until dismissal finishes, and valid link clears prior error")
    @MainActor
    func testMalformedTaiyakuURLDismissesActiveModalsAndGatesRootAlert() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        let edition = Edition(id: "v1:jp", key: "jp", label: "JP", pageCount: 10, isDefault: true, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "local-1", seriesID: "s1", title: "Vol 1", editions: [edition])
        let validURL = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_valid_01")!
        let malformedURL = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=bad")!

        // 1. Reader open: malformed link dismisses reader, clears any deferred request, and gates root alert until didDismissReaderSession().
        env.activeReaderSession = ReaderSession(volume: volume, editions: [edition])
        #expect(env.handleIncomingURL(validURL) == true)
        #expect(env.deferredConnectRequest != nil)
        env.activeReaderSession = ReaderSession(volume: volume, editions: [edition])

        #expect(env.handleIncomingURL(malformedURL) == true)
        #expect(env.activeReaderSession == nil)
        #expect(env.isAwaitingReaderDismiss == true)
        #expect(env.deferredConnectRequest == nil)
        #expect(env.lastErrorMessage != nil)
        #expect(env.canPresentRootAlert == false)

        env.didDismissReaderSession()
        #expect(env.isAwaitingReaderDismiss == false)
        #expect(env.canPresentRootAlert == true)

        // Valid link while root alert is actively showing clears lastErrorMessage and defers connect sheet
        // until UIAlertController dismissal finishes (preventing a UIKit presentation collision).
        #expect(env.handleIncomingURL(validURL) == true)
        #expect(env.lastErrorMessage == nil)
        #expect(env.canPresentRootAlert == false)
        #expect(env.isAwaitingRootAlertDismiss == true)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest?.payload.apiKey == "tyk_valid_01")

        env.didDismissRootAlert()
        #expect(env.isAwaitingRootAlertDismiss == false)
        #expect(env.deferredConnectRequest == nil)
        #expect(env.pendingConnectRequest != nil)

        // 2. Connect sheet open: malformed link dismisses sheet and gates root alert until didDismissConnectSheet().
        #expect(env.handleIncomingURL(malformedURL) == true)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.isAwaitingConnectSheetDismiss == true)
        #expect(env.lastErrorMessage != nil)
        #expect(env.canPresentRootAlert == false)

        env.didDismissConnectSheet()
        #expect(env.isAwaitingConnectSheetDismiss == false)
        #expect(env.canPresentRootAlert == true)

        // 3. Child modal open: malformed link bumps dismiss generation and gates root alert until unregisterChildModal(_:).
        env.lastErrorMessage = nil
        let childID = UUID()
        env.registerChildModal(childID)
        let genBefore = env.modalDismissGeneration

        #expect(env.handleIncomingURL(malformedURL) == true)
        #expect(env.modalDismissGeneration == genBefore + 1)
        #expect(env.lastErrorMessage != nil)
        #expect(env.canPresentRootAlert == false)

        env.unregisterChildModal(childID)
        #expect(env.activeChildModalIDs.isEmpty)
        #expect(env.canPresentRootAlert == true)

        // Valid link while reader is open also clears prior lastErrorMessage before deferring.
        env.activeReaderSession = ReaderSession(volume: volume, editions: [edition])
        #expect(env.handleIncomingURL(validURL) == true)
        #expect(env.lastErrorMessage == nil)
        #expect(env.deferredConnectRequest != nil)
    }

    @Test("Mid-dismissal second link replaces deferredConnectRequest without premature promotion")
    @MainActor
    func testMidDismissalSecondLinkReplacesDeferredWithoutPrematurePromotion() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        let edition = Edition(id: "v1:jp", key: "jp", label: "JP", pageCount: 10, isDefault: true, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "local-1", seriesID: "s1", title: "Vol 1", editions: [edition])
        env.activeReaderSession = ReaderSession(volume: volume, editions: [edition])

        let url1 = URL(string: "taiyaku://connect?url=https%3A%2F%2Fone.example.com&key=tyk_first_reader")!
        let url2 = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftwo.example.com&key=tyk_second_reader")!

        #expect(env.handleIncomingURL(url1) == true)
        #expect(env.activeReaderSession == nil)
        #expect(env.isAwaitingReaderDismiss == true)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest?.payload.apiKey == "tyk_first_reader")

        // Second link arrives during UIKit dismissal window (activeReaderSession == nil, isAwaitingReaderDismiss == true).
        #expect(env.handleIncomingURL(url2) == true)
        #expect(env.isAwaitingReaderDismiss == true)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest?.payload.apiKey == "tyk_second_reader")

        env.presentDeferredConnectRequestIfNeeded()
        #expect(env.pendingConnectRequest == nil)

        env.didDismissReaderSession()
        #expect(env.isAwaitingReaderDismiss == false)
        #expect(env.deferredConnectRequest == nil)
        #expect(env.pendingConnectRequest?.payload.apiKey == "tyk_second_reader")

        // Also verify mid-connect-sheet-dismissal window after a malformed link.
        let malformedURL = URL(string: "taiyaku://unknown")!
        #expect(env.handleIncomingURL(malformedURL) == true)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.isAwaitingConnectSheetDismiss == true)

        let url3 = URL(string: "taiyaku://connect?url=https%3A%2F%2Fthree.example.com&key=tyk_after_malformed")!
        #expect(env.handleIncomingURL(url3) == true)
        #expect(env.lastErrorMessage == nil)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest?.payload.apiKey == "tyk_after_malformed")

        env.didDismissConnectSheet()
        #expect(env.isAwaitingConnectSheetDismiss == false)
        #expect(env.deferredConnectRequest == nil)
        #expect(env.pendingConnectRequest?.payload.apiKey == "tyk_after_malformed")
    }

    @Test("presentDeferredConnectRequestIfNeeded is a no-op while activeReaderSession is non-nil")
    @MainActor
    func testPresentDeferredConnectRequestIsNoOpWhileReaderIsActive() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        let edition = Edition(id: "v1:jp", key: "jp", label: "JP", pageCount: 10, isDefault: true, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "local-1", seriesID: "s1", title: "Vol 1", editions: [edition])
        env.activeReaderSession = ReaderSession(volume: volume, editions: [edition])

        let url = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_reader_active")!
        #expect(env.handleIncomingURL(url) == true)
        #expect(env.deferredConnectRequest != nil)

        // Simulate a new reader session opening before deferred request promotes.
        env.activeReaderSession = ReaderSession(volume: volume, editions: [edition])
        env.didDismissReaderSession()
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest != nil)

        env.presentDeferredConnectRequestIfNeeded()
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest != nil)
    }

    @Test("User-initiated sheet and reader dismissals gate root alerts and deep links until onDismiss fires")
    @MainActor
    func testUserInitiatedDismissalsGateRootAlertsAndDeepLinksUntilOnDismiss() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        let url1 = URL(string: "taiyaku://connect?url=https%3A%2F%2Fone.example.com&key=tyk_u1")!
        let url2 = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftwo.example.com&key=tyk_u2")!
        let url3 = URL(string: "taiyaku://connect?url=https%3A%2F%2Fthree.example.com&key=tyk_u3")!

        // 1. Connect sheet presented via RootNavigationView arms dismissal tracking while keeping back-to-back replacement working.
        #expect(env.handleIncomingURL(url1) == true)
        let first = try #require(env.pendingConnectRequest)
        env.didPresentConnectSheet()
        #expect(env.isAwaitingConnectSheetDismiss == true)

        #expect(env.handleIncomingURL(url2) == true)
        let second = try #require(env.pendingConnectRequest)
        #expect(second.id != first.id)
        #expect(second.payload.apiKey == "tyk_u2")

        // User taps Save/Cancel -> pendingConnectRequest becomes nil while UIKit dismissal animates.
        env.pendingConnectRequest = nil
        env.lastErrorMessage = "Connection refused"
        #expect(env.canPresentRootAlert == false)

        // A deep link arriving mid-dismissal stays deferred until didDismissConnectSheet().
        #expect(env.handleIncomingURL(url3) == true)
        #expect(env.lastErrorMessage == nil)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest?.payload.apiKey == "tyk_u3")

        env.didDismissConnectSheet()
        #expect(env.isAwaitingConnectSheetDismiss == false)
        #expect(env.deferredConnectRequest == nil)
        #expect(env.pendingConnectRequest?.payload.apiKey == "tyk_u3")
        env.pendingConnectRequest = nil
        env.didDismissConnectSheet()

        // 2. User closes reader -> fast error or deep link waits until didDismissReaderSession().
        let edition = Edition(id: "v1:jp", key: "jp", label: "JP", pageCount: 10, isDefault: true, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "local-1", seriesID: "s1", title: "Vol 1", editions: [edition])
        env.activeReaderSession = ReaderSession(volume: volume, editions: [edition])
        env.didPresentReaderSession()
        env.activeReaderSession = nil
        env.lastErrorMessage = "Sync failed"
        #expect(env.canPresentRootAlert == false)

        env.didDismissReaderSession()
        #expect(env.canPresentRootAlert == true)
    }

    @Test("normalizedServerURLKey is callable off MainActor and preserves query components")
    func testNormalizedServerURLKeyOffMainActor() {
        let url = URL(string: "HTTPS://TAIYAKU.EXAMPLE.COM:443/app/?tenant=alpha")!
        #expect(AppEnvironment.normalizedServerURLKey(url) == "https://taiyaku.example.com/app?tenant=alpha")
    }

    @Test("normalizedServerURLKey preserves query components")
    @MainActor
    func testNormalizedServerURLKeyPreservesQueryComponents() async throws {
        let alpha = URL(string: "https://taiyaku.example.com/app?tenant=alpha")!
        let beta = URL(string: "https://taiyaku.example.com/app?tenant=beta")!
        let alphaUpperPortSlash = URL(string: "HTTPS://TAIYAKU.EXAMPLE.COM:443/app/?tenant=alpha")!
        let rootWithoutQuery = URL(string: "https://taiyaku.example.com")!
        let rootWithQuery = URL(string: "https://taiyaku.example.com/?tenant=alpha")!

        #expect(AppEnvironment.normalizedServerURLKey(alpha) == "https://taiyaku.example.com/app?tenant=alpha")
        #expect(AppEnvironment.normalizedServerURLKey(alpha) == AppEnvironment.normalizedServerURLKey(alphaUpperPortSlash))
        #expect(AppEnvironment.normalizedServerURLKey(alpha) != AppEnvironment.normalizedServerURLKey(beta))
        #expect(AppEnvironment.normalizedServerURLKey(rootWithQuery) != AppEnvironment.normalizedServerURLKey(rootWithoutQuery))

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        let sourceAlpha = try await env.saveSource(kind: .taiyaku, name: "Alpha", baseURL: alpha, sourceCredentials: .apiKey("tyk_a"))
        _ = try await env.saveSource(kind: .taiyaku, name: "Beta", baseURL: beta, sourceCredentials: .apiKey("tyk_b"))

        #expect(env.matchingTaiyakuSource(for: alphaUpperPortSlash)?.id == sourceAlpha.id)
        #expect(env.matchingTaiyakuSource(for: URL(string: "https://taiyaku.example.com/app")!) == nil)
    }

    @Test("SourceEditorInitialState resolves add with non-empty initialDraft and incoming connect payload")
    func testSourceEditorInitialStateAddWithNonEmptyDraftAndIncomingConnectPayload() {
        let payload = TaiyakuConnectPayload(
            serverURL: URL(string: "https://new.example.com:8443"),
            apiKey: "tyk_fresh_999"
        )
        let nonEmptyDraft = SourceEditorDraft(
            name: "Custom Label",
            urlText: "https://old.example.com",
            authMode: .basic,
            apiKey: "tyk_old",
            username: "alice",
            password: "secret",
            deviceKeyName: "My iPad"
        )

        let state = SourceEditorInitialState.resolve(
            kind: .taiyaku,
            existingSource: nil,
            initialDraft: nonEmptyDraft,
            incomingConnectPayload: payload
        )

        #expect(state.name == "Custom Label")
        #expect(state.urlText == "https://new.example.com:8443")
        #expect(state.authMode == .apiKey)
        #expect(state.apiKey == "tyk_fresh_999")
        #expect(state.username == "alice")
        #expect(state.password == "")
        #expect(state.deviceKeyName == "My iPad")
        #expect(state.shouldPrefillExistingCredentials == false)
        #expect(state.shouldAutoTestOnAppear == true)

        let blankNameDraft = SourceEditorDraft(
            name: "   ",
            urlText: "https://old.example.com",
            authMode: .basic,
            username: "alice",
            password: "secret"
        )
        let blankNameState = SourceEditorInitialState.resolve(
            kind: .taiyaku,
            existingSource: nil,
            initialDraft: blankNameDraft,
            incomingConnectPayload: payload
        )
        #expect(blankNameState.name == "new.example.com")
        #expect(blankNameState.password == "")
        #expect(blankNameState.authMode == .apiKey)
        #expect(blankNameState.apiKey == "tyk_fresh_999")
        #expect(blankNameState.shouldAutoTestOnAppear == true)
    }

    @Test("Back-to-back handleIncomingURL calls replace pending request with distinct IDs")
    @MainActor
    func testBackToBackIncomingConnectURLsReplaceRequestWithDistinctID() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        let url1 = URL(string: "taiyaku://connect?url=https%3A%2F%2Fone.example.com&key=tyk_first")!
        let url2 = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftwo.example.com&key=tyk_second")!

        #expect(env.handleIncomingURL(url1) == true)
        let first = try #require(env.pendingConnectRequest)

        #expect(env.handleIncomingURL(url2) == true)
        let second = try #require(env.pendingConnectRequest)

        #expect(second.id != first.id)
        #expect(second.payload.apiKey == "tyk_second")
    }

    @Test("SourceEditorInitialState resolves edit with incoming connect payload")
    func testSourceEditorInitialStateEditWithIncomingConnectPayload() {
        let existingSource = Source(
            id: "src-1",
            kind: .taiyaku,
            name: "Home Server",
            baseURL: URL(string: "https://taiyaku.example.com/"),
            authRef: "source.src-1"
        )
        let payload = TaiyakuConnectPayload(
            serverURL: URL(string: "https://taiyaku.example.com"),
            apiKey: "tyk_rotated_123"
        )

        let state = SourceEditorInitialState.resolve(
            kind: .taiyaku,
            existingSource: existingSource,
            initialDraft: nil,
            incomingConnectPayload: payload
        )

        #expect(state.name == "Home Server")
        #expect(state.urlText == "https://taiyaku.example.com/")
        #expect(state.authMode == .apiKey)
        #expect(state.apiKey == "tyk_rotated_123")
        #expect(state.username == "")
        #expect(state.password == "")
        #expect(state.deviceKeyName == "")
        #expect(state.shouldPrefillExistingCredentials == false)
        #expect(state.shouldAutoTestOnAppear == true)

        let sourceWithoutBaseURL = Source(
            id: "src-2",
            kind: .taiyaku,
            name: "Fallback Name",
            baseURL: nil,
            authRef: "source.src-2"
        )
        let fallbackState = SourceEditorInitialState.resolve(
            kind: .taiyaku,
            existingSource: sourceWithoutBaseURL,
            initialDraft: nil,
            incomingConnectPayload: payload
        )
        #expect(fallbackState.name == "Fallback Name")
        #expect(fallbackState.urlText == "https://taiyaku.example.com")
        #expect(fallbackState.shouldPrefillExistingCredentials == false)
        #expect(fallbackState.shouldAutoTestOnAppear == true)
    }

    @Test("SourceEditorInitialState resolves add with incoming connect payload")
    func testSourceEditorInitialStateAddWithIncomingConnectPayload() {
        let payload = TaiyakuConnectPayload(
            serverURL: URL(string: "https://manga.local:8443"),
            apiKey: "tyk_new_456"
        )

        let state = SourceEditorInitialState.resolve(
            kind: .taiyaku,
            existingSource: nil,
            initialDraft: nil,
            incomingConnectPayload: payload
        )

        #expect(state.name == "manga.local")
        #expect(state.urlText == "https://manga.local:8443")
        #expect(state.authMode == .apiKey)
        #expect(state.apiKey == "tyk_new_456")
        #expect(state.username == "")
        #expect(state.password == "")
        #expect(state.deviceKeyName == "")
        #expect(state.shouldPrefillExistingCredentials == false)
        #expect(state.shouldAutoTestOnAppear == true)
    }

    @Test("SourceEditorInitialState preserves normal edit and add behavior without payload")
    func testSourceEditorInitialStateNormalEditAndAddWithoutPayload() {
        let existingSource = Source(
            id: "src-opds",
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://komga.example.com/opds"),
            authRef: "source.src-opds"
        )
        let editState = SourceEditorInitialState.resolve(
            kind: .opds,
            existingSource: existingSource,
            initialDraft: nil,
            incomingConnectPayload: nil
        )
        #expect(editState.name == "Komga")
        #expect(editState.urlText == "https://komga.example.com/opds")
        #expect(editState.authMode == .none)
        #expect(editState.apiKey == "")
        #expect(editState.username == "")
        #expect(editState.password == "")
        #expect(editState.deviceKeyName == "")
        #expect(editState.shouldPrefillExistingCredentials == true)
        #expect(editState.shouldAutoTestOnAppear == false)

        let draft = SourceEditorDraft(
            name: "Draft Server",
            urlText: "https://draft.example.com",
            authMode: .basic,
            apiKey: "",
            username: "alice",
            password: "secret",
            deviceKeyName: "iPad"
        )
        let addWithDraftState = SourceEditorInitialState.resolve(
            kind: .taiyaku,
            existingSource: nil,
            initialDraft: draft,
            incomingConnectPayload: nil
        )
        #expect(addWithDraftState.name == "Draft Server")
        #expect(addWithDraftState.urlText == "https://draft.example.com")
        #expect(addWithDraftState.authMode == .basic)
        #expect(addWithDraftState.username == "alice")
        #expect(addWithDraftState.password == "secret")
        #expect(addWithDraftState.deviceKeyName == "iPad")
        #expect(addWithDraftState.shouldPrefillExistingCredentials == false)
        #expect(addWithDraftState.shouldAutoTestOnAppear == false)

        let addEmptyState = SourceEditorInitialState.resolve(
            kind: .taiyaku,
            existingSource: nil,
            initialDraft: nil,
            incomingConnectPayload: nil
        )
        #expect(addEmptyState.name == "")
        #expect(addEmptyState.urlText == "")
        #expect(addEmptyState.authMode == .apiKey)
        #expect(addEmptyState.shouldPrefillExistingCredentials == false)
        #expect(addEmptyState.shouldAutoTestOnAppear == false)
    }

    @Test("Navigation destination, library scope, and selectedTab stay synchronized and reset stale selections")
    @MainActor
    func testNavigationDestinationScopeAndSelectedTabSynchronization() throws {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults)
        let taiyakuSource = Source(
            id: "tyk-nav",
            kind: .taiyaku,
            name: "Taiyaku",
            baseURL: URL(string: "https://taiyaku.example")!
        )
        let opdsSource = Source(
            id: "opds-nav",
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://komga.example/opds")!
        )
        try env.catalogStore.upsertSources([taiyakuSource, opdsSource])

        let libManga = TaiyakuLibrary(
            id: TaiyakuClient.libraryID(sourceID: taiyakuSource.id, remoteID: 1),
            sourceID: taiyakuSource.id,
            remoteID: 1,
            name: "Manga",
            scanned: true,
            sortOrder: 0
        )
        let libBooks = TaiyakuLibrary(
            id: TaiyakuClient.libraryID(sourceID: taiyakuSource.id, remoteID: 2),
            sourceID: taiyakuSource.id,
            remoteID: 2,
            name: "Books",
            scanned: true,
            sortOrder: 1
        )
        let mangaSeries = Series(
            id: "tyk-nav:series:1",
            sourceID: taiyakuSource.id,
            title: "Manga One",
            volumeCount: 2,
            unreadCount: 2,
            updatedAt: Date()
        )
        let opdsSeries = Series(
            id: "opds-nav:series:1",
            sourceID: opdsSource.id,
            title: "Komga One",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date()
        )
        let mangaVol = Volume(
            id: "tyk-nav:work:m1",
            sourceID: taiyakuSource.id,
            seriesID: mangaSeries.id,
            title: "Manga Vol 1",
            editions: [Edition(id: "tyk-nav:work:m1:raw", key: "raw", label: "Raw", pageCount: 20, isDefault: true, volumeID: "tyk-nav:work:m1")]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: taiyakuSource.id,
            series: [mangaSeries],
            volumes: [mangaVol],
            editions: mangaVol.editions
        )
        try env.catalogStore.upsertCatalog(
            sourceID: opdsSource.id,
            series: [opdsSeries],
            volumes: []
        )
        try env.catalogStore.upsertTaiyakuLibraries(
            sourceID: taiyakuSource.id,
            libraries: [libManga, libBooks],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(
                    libraryID: libManga.id,
                    seriesID: mangaSeries.id,
                    sourceID: taiyakuSource.id,
                    volumeCount: 2,
                    editionCount: 1,
                    unreadCount: 2,
                    sortOrder: 0
                ),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: libManga.id, volumeID: mangaVol.id, sourceID: taiyakuSource.id),
            ]
        )
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: mangaVol.id, editionKey: "raw", pageIndex: 5, totalPages: 20)
        )
        env.reloadFromStore()

        #expect(env.taiyakuLibraries.count == 2)
        #expect(env.taiyakuLibraries(for: taiyakuSource.id).map(\.name) == ["Manga", "Books"])
        #expect(env.taiyakuLibrary(id: libBooks.id)?.name == "Books")
        #expect(env.scopedSeries(for: .taiyakuLibrary(sourceID: taiyakuSource.id, libraryID: libManga.id)).map(\.id) == [mangaSeries.id])
        #expect(env.scopedSeries(for: .source(sourceID: opdsSource.id)).map(\.id) == [opdsSeries.id])
        #expect(env.scopedContinueReading(for: .taiyakuLibrary(sourceID: taiyakuSource.id, libraryID: libManga.id)).map(\.id) == [mangaVol.id])
        #expect(env.scopedContinueReading(for: .source(sourceID: opdsSource.id)).isEmpty)

        // Switching destination updates scope & tab.
        let mangaScope = LibraryScope.taiyakuLibrary(sourceID: taiyakuSource.id, libraryID: libManga.id)
        env.selectedDestination = .library(mangaScope)
        #expect(env.selectedLibraryScope == mangaScope)
        #expect(env.selectedTab == .library)

        // Navigating away to .sources preserves selectedLibraryScope, and returning via selectedTab restores it.
        env.selectedTab = .sources
        #expect(env.selectedDestination == .sources)
        #expect(env.selectedLibraryScope == mangaScope)
        env.selectedTab = .library
        #expect(env.selectedDestination == .library(mangaScope))
        #expect(env.selectedLibraryScope == mangaScope)

        // Mutating selectedLibraryScope while on .library updates selectedDestination.
        env.selectedLibraryScope = .source(sourceID: opdsSource.id)
        #expect(env.selectedDestination == .library(.source(sourceID: opdsSource.id)))

        // Deleting the selected source resets stale selectedLibraryScope & selectedDestination to .all.
        env.librarySearchText = "Komga One"
        try env.deleteSource(opdsSource)
        #expect(env.selectedLibraryScope == .all)
        #expect(env.selectedDestination == .library(.all))
        #expect(env.librarySearchText.isEmpty)

        // Removing the selected Taiyaku library from SQLite resets stale selectedLibraryScope to .all inside reloadFromStore().
        env.selectedDestination = .library(.taiyakuLibrary(sourceID: taiyakuSource.id, libraryID: libBooks.id))
        env.librarySearchText = "Manga"
        try env.catalogStore.upsertTaiyakuLibraries(
            sourceID: taiyakuSource.id,
            libraries: [libManga],
            seriesMemberships: [],
            volumeMemberships: []
        )
        env.reloadFromStore()
        #expect(env.selectedLibraryScope == .all)
        #expect(env.selectedDestination == .library(.all))
        #expect(env.librarySearchText.isEmpty)
    }

    @Test("Scoped refresh hits only target source, clears workDetailCache, and propagates renamed titles")
    @MainActor
    func testScopedRefreshOnlyHitsTargetSourceAndClearsWorkDetailCache() async throws {
        let tykHost = "scoped-tyk-\(UUID().uuidString.lowercased()).local"
        let opdsHost = "scoped-opds-\(UUID().uuidString.lowercased()).local"
        let opdsHits = AppUITestBox(0)
        let currentTitle = AppUITestBox("Original Title")
        let failWorkDetail = AppUITestBox(false)

        AppUITestURLProtocol.register(host: tykHost) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                let json = """
                { "libraries": [{ "id": 1, "name": "Manga", "scanned": true }], "restricted": false }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            if url.path == "/api/library/series" {
                let title = currentTitle.get()
                let json = """
                {
                  "series": [
                    { "id": 10, "title": "\(title)", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 }
                  ],
                  "unfiled": [
                    {
                      "id": 50, "slug": "cached-book", "title": "Cached Book",
                      "aligned": false, "pages": 12, "opens": "raw", "unread": true,
                      "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 12, "missing": 0 }]
                    }
                  ]
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            if url.path == "/api/works/cached-book" {
                if failWorkDetail.get() {
                    return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
                }
                let json = """
                {
                  "taiyaku": 1,
                  "work": { "title": "Cached Book", "reading": "rtl" },
                  "editions": {
                    "raw": { "label": "Raw", "members": [{ "path": "raw.cbz", "sha256": "deadbeef", "pages": 12 }], "spreads": [] }
                  },
                  "hub": "raw",
                  "alignments": []
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            if url.path == "/api/works/cached-book/progress" {
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        AppUITestURLProtocol.register(host: opdsHost) { request in
            let url = try #require(request.url)
            opdsHits.modify { $0 += 1 }
            let feed = #"{"metadata":{"title":"Komga"},"publications":[]}"#
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!, Data(feed.utf8))
        }
        defer {
            AppUITestURLProtocol.unregister(host: tykHost)
            AppUITestURLProtocol.unregister(host: opdsHost)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let tykSource = Source(id: "tyk-scoped", kind: .taiyaku, name: "Taiyaku", baseURL: URL(string: "https://\(tykHost)")!)
        let opdsSource = Source(id: "opds-scoped", kind: .opds, name: "Komga", baseURL: URL(string: "https://\(opdsHost)/opds")!)
        try env.catalogStore.upsertSources([tykSource, opdsSource])
        env.reloadFromStore()

        let libraryID = TaiyakuClient.libraryID(sourceID: tykSource.id, remoteID: 1)
        await env.refresh(scope: .taiyakuLibrary(sourceID: tykSource.id, libraryID: libraryID))
        #expect(opdsHits.get() == 0)
        #expect(env.series.first(where: { $0.id == "tyk-scoped:series:10" })?.title == "Original Title")

        // Warm workDetailCache for the unfiled book.
        let cachedVol = try #require(try env.catalogStore.fetchVolume(id: "tyk-scoped:work:cached-book", includeEPUB: true))
        let prePrep = try await env.prepareTaiyakuReader(for: cachedVol, currentEditions: cachedVol.editions)
        #expect(prePrep.detail != nil)

        // Rename title on server and make /api/works/cached-book fail to prove cache was evicted.
        currentTitle.set("Renamed Title")
        failWorkDetail.set(true)
        env.selectedLibraryScope = .taiyakuLibrary(sourceID: tykSource.id, libraryID: libraryID)
        await env.refreshCurrentScope()

        #expect(opdsHits.get() == 0)
        #expect(env.series.first(where: { $0.id == "tyk-scoped:series:10" })?.title == "Renamed Title")
        #expect(env.scopedSeries(for: .taiyakuLibrary(sourceID: tykSource.id, libraryID: libraryID)).first(where: { $0.id == "tyk-scoped:series:10" })?.title == "Renamed Title")

        // Because workDetailCache was cleared on refresh and server returns 500, detail falls back to nil (not stale cache).
        let postPrep = try await env.prepareTaiyakuReader(for: cachedVol, currentEditions: cachedVol.editions)
        #expect(postPrep.detail == nil)
    }

    @Test(arguments: [true, false]) @MainActor
    func testUnfiledSnapshotKeepsLibraryAuthorsOnStandaloneTilesAndContinueReading(inGlobalGrid: Bool) async throws {
        let host = "unfiled-authors-\(UUID().uuidString.lowercased()).local"
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let author: String
            switch (url.path, url.query) {
            case ("/api/library/status", _):
                let status = """
                {"libraries":[{"id":1,"name":"First","scanned":true},{"id":2,"name":"Second","scanned":true}],"restricted":false}
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(status.utf8))
            case ("/api/library/series", "library=1"): author = "\"Library Author\""
            case ("/api/library/series", "library=2"): author = "null"
            case ("/api/library/series", nil):
                guard inGlobalGrid else {
                    return (
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"series":[],"unfiled":[]}"#.utf8)
                    )
                }
                author = "\"Global Author\""
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let grid = """
            {"series":[],"unfiled":[{
              "id":1,"slug":"shared","title":"Shared","aligned":false,"pages":10,"opens":"raw","unread":true,
              "editions":[{"key":"raw","label":"Raw","members":1,"pages":10,"missing":0,"author":\(author)}]
            }]}
            """
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(grid.utf8))
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: URLSession(configuration: config))
        let source = Source(id: "src", kind: .taiyaku, name: "Taiyaku", baseURL: URL(string: "https://\(host)"))
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()
        await env.refresh(scope: .source(sourceID: source.id))

        try ProgressStore(database: db).saveProgress(
            ReadingProgress(
                volumeID: "src:work:shared", editionKey: "raw", pageIndex: 1, totalPages: 10,
                isCompleted: false, updatedAt: Date()
            ),
            needsSync: false
        )
        let offline = AppEnvironment(database: db, userDefaults: defaults)
        for (remoteID, author) in [(1, "Library Author" as String?), (2, nil)] {
            let libraryID = TaiyakuClient.libraryID(sourceID: source.id, remoteID: remoteID)
            let scope = LibraryScope.taiyakuLibrary(sourceID: source.id, libraryID: libraryID)
            #expect(offline.scopedSeries(for: scope).filter { $0.itemKind == .book }.map(\.author) == [author])
            #expect(offline.scopedContinueReading(for: scope).map(\.author) == [author])
        }
        let globalAuthor = inGlobalGrid ? "Global Author" : "Library Author"
        #expect(offline.scopedSeries(for: .source(sourceID: source.id)).map(\.author) == [globalAuthor])
        #expect(offline.scopedContinueReading(for: .source(sourceID: source.id)).map(\.author) == [globalAuthor])
    }

    @Test("refreshAllSources runs remote sources in parallel and reloads incrementally as each source finishes")
    @MainActor
    func testRefreshAllSourcesRunsInParallelAndReloadsIncrementally() async throws {
        let tykHost = "par-tyk-\(UUID().uuidString.lowercased()).local"
        let opdsHost = "par-opds-\(UUID().uuidString.lowercased()).local"
        let (tykStartedStream, tykStartedCont) = AsyncStream<Void>.makeStream()
        let (opdsStartedStream, opdsStartedCont) = AsyncStream<Void>.makeStream()
        let allowTykFinish = DispatchSemaphore(value: 0)
        let allowOPDSFinish = DispatchSemaphore(value: 0)

        AppUITestURLProtocol.register(host: tykHost) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path == "/api/library/series" {
                tykStartedCont.yield()
                _ = allowTykFinish.wait(timeout: .now() + 5)
                let json = """
                {
                  "series": [
                    { "id": 1, "title": "Fast Taiyaku", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 }
                  ],
                  "unfiled": []
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        AppUITestURLProtocol.register(host: opdsHost) { request in
            let url = try #require(request.url)
            opdsStartedCont.yield()
            _ = allowOPDSFinish.wait(timeout: .now() + 5)
            let feed = """
            {
              "metadata": { "title": "Slow Komga" },
              "publications": [
                {
                  "metadata": { "title": "Slow Book", "identifier": "slow-1", "numberOfPages": 10 },
                  "links": [{ "rel": "http://opds-spec.org/acquisition", "href": "/slow.cbz", "type": "application/vnd.comicbook+zip" }]
                }
              ]
            }
            """
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!, Data(feed.utf8))
        }
        defer {
            tykStartedCont.finish()
            opdsStartedCont.finish()
            allowTykFinish.signal()
            allowOPDSFinish.signal()
            AppUITestURLProtocol.unregister(host: tykHost)
            AppUITestURLProtocol.unregister(host: opdsHost)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let tykSource = Source(id: "tyk-par", kind: .taiyaku, name: "Taiyaku", baseURL: URL(string: "https://\(tykHost)")!)
        let opdsSource = Source(id: "opds-par", kind: .opds, name: "Komga", baseURL: URL(string: "https://\(opdsHost)/opds")!)
        try env.catalogStore.upsertSources([tykSource, opdsSource])
        env.reloadFromStore()

        let initialVersion = env.dataVersion
        var tykIter = tykStartedStream.makeAsyncIterator()
        var opdsIter = opdsStartedStream.makeAsyncIterator()

        let refreshTask = Task { @MainActor in
            await env.refreshAllSources()
        }

        // Both remote sources must start concurrently before either finishes.
        _ = await tykIter.next()
        _ = await opdsIter.next()

        // Release fast Taiyaku while OPDS remains blocked; verify incremental reload.
        allowTykFinish.signal()
        for _ in 0..<200 where env.dataVersion == initialVersion {
            try await Task.sleep(for: .milliseconds(5))
        }
        let versionAfterTaiyaku = env.dataVersion
        #expect(versionAfterTaiyaku > initialVersion)
        #expect(env.series.contains { $0.id == "tyk-par:series:1" })
        #expect(!env.series.contains { $0.sourceID == opdsSource.id })

        // Now release slow OPDS and wait for full completion.
        allowOPDSFinish.signal()
        await refreshTask.value
        #expect(env.dataVersion > versionAfterTaiyaku)
        #expect(env.series.contains { $0.sourceID == opdsSource.id })
        #expect(env.isRefreshing == false)
    }

    @Test("Foreground auto-refresh enforces 60s cooldown and silently ignores failures without advancing timestamp")
    @MainActor
    func testForegroundAutoRefreshCooldownAndSilentFailure() async throws {
        let host = "auto-refresh-\(UUID().uuidString.lowercased()).local"
        let requestCount = AppUITestBox(0)
        let shouldFail = AppUITestBox(false)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            if url.path == "/api/library/series" {
                requestCount.modify { $0 += 1 }
                if shouldFail.get() {
                    throw URLError(.notConnectedToInternet)
                }
                let json = #"{"series":[],"unfiled":[]}"#
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let source = Source(id: "tyk-auto", kind: .taiyaku, name: "Taiyaku", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()

        #expect(env.autoRefreshCooldown == 60)
        #expect(env.lastAutoRefreshDate == nil)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        await env.refreshOnForegroundIfNeeded(now: t0)
        #expect(requestCount.get() == 1)
        #expect(env.lastAutoRefreshDate == t0)
        #expect(env.lastErrorMessage == nil)

        // Within 60s cooldown: no-op.
        await env.refreshOnForegroundIfNeeded(now: t0.addingTimeInterval(30))
        #expect(requestCount.get() == 1)
        #expect(env.lastAutoRefreshDate == t0)

        // Past 60s cooldown: refreshes again.
        let t61 = t0.addingTimeInterval(61)
        await env.refreshOnForegroundIfNeeded(now: t61)
        #expect(requestCount.get() == 2)
        #expect(env.lastAutoRefreshDate == t61)

        // Failure on background auto-refresh: silent (no lastErrorMessage) and does NOT update lastAutoRefreshDate.
        shouldFail.set(true)
        await env.refreshOnForegroundIfNeeded(now: t0.addingTimeInterval(130))
        #expect(requestCount.get() == 3)
        #expect(env.lastErrorMessage == nil)
        #expect(env.lastAutoRefreshDate == t61)

        // Manual refreshAllSources still reports errors via lastErrorMessage.
        await env.refreshAllSources()
        #expect(env.lastErrorMessage != nil)
        #expect(env.lastAutoRefreshDate == t61)
    }

    @Test("refreshSeriesDetail hydrates volumes on demand and openStandaloneBook launches reader directly")
    @MainActor
    func testRefreshSeriesDetailHydratesVolumesAndOpenStandaloneBookLaunchesReader() async throws {
        let host = "hydrate-detail-\(UUID().uuidString.lowercased()).local"
        let detailRequestedQuery = AppUITestBox<String?>(nil)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/status" {
                let json = """
                { "libraries": [{ "id": 1, "name": "Manga", "scanned": true }], "restricted": false }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            if url.path == "/api/library/series" {
                let json = """
                {
                  "series": [
                    { "id": 10, "title": "Dragon Tale", "works": 2, "editions": 2, "aligned": 0, "added": 100, "unread": 2 }
                  ],
                  "unfiled": [
                    {
                      "id": 20, "slug": "solo-book", "title": "Solo Book",
                      "aligned": false, "pages": 120, "opens": "raw", "unread": true,
                      "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 120, "missing": 0 }]
                    }
                  ]
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            if url.path == "/api/library/series/10" {
                detailRequestedQuery.set(url.query)
                let json = """
                {
                  "series": { "id": 10, "title": "Dragon Tale", "works": 2, "editions": 2, "aligned": 0, "added": 100, "unread": 2 },
                  "works": [
                    {
                      "id": 101, "slug": "dragon-v1", "title": "Dragon Tale Vol 1", "volume": 1,
                      "aligned": false, "pages": 180, "opens": "raw", "unread": true,
                      "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 180, "missing": 0 }]
                    },
                    {
                      "id": 102, "slug": "dragon-v2", "title": "Dragon Tale Vol 2", "volume": 2,
                      "aligned": false, "pages": 190, "opens": "raw", "unread": true,
                      "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 190, "missing": 0 }]
                    }
                  ]
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let source = Source(id: "tyk-hyd", kind: .taiyaku, name: "Taiyaku", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()

        try await env.refreshSource(source)
        let libraryID = TaiyakuClient.libraryID(sourceID: source.id, remoteID: 1)

        // Grid-only refresh stores series card without eagerly fetching its volumes.
        let seriesCard = try #require(env.series.first { $0.id == "tyk-hyd:series:10" })
        #expect(try env.catalogStore.fetchVolumes(seriesID: seriesCard.id, taiyakuLibraryID: libraryID, includeEPUB: true).isEmpty)

        // On-demand detail hydration populates volumes & library memberships into SQLite.
        let beforeHydration = env.librarySearchRequest
        await env.refreshSeriesDetail(series: seriesCard, taiyakuLibraryID: libraryID)
        let afterHydration = env.librarySearchRequest
        #expect(afterHydration.dataVersion != beforeHydration.dataVersion)
        #expect(afterHydration.membershipVersion == beforeHydration.membershipVersion)
        #expect(detailRequestedQuery.get() == "library=1")
        let hydratedVolumes = try env.catalogStore.fetchVolumes(seriesID: seriesCard.id, taiyakuLibraryID: libraryID, includeEPUB: true)
        #expect(hydratedVolumes.map(\.id) == ["tyk-hyd:work:dragon-v1", "tyk-hyd:work:dragon-v2"])

        // Standalone unfiled .book launches straight into the reader.
        let book = try #require(env.series.first { $0.id == "tyk-hyd:unfiled:solo-book" })
        #expect(book.itemKind == .book)
        #expect(book.standaloneVolumeID == "tyk-hyd:work:solo-book")
        env.openStandaloneBook(series: book)
        #expect(env.activeReaderSession?.volume.id == book.standaloneVolumeID)
    }

    @Test func testScopedSeriesDetailWithoutAuthorPreservesLibraryAuthor() async throws {
        let host = "detail-author-\(UUID().uuidString.lowercased()).local"
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            guard url.path == "/api/library/series/10", url.query == "library=1" else {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            let json = """
            {
              "series": {
                "id": 10, "title": "Collected Stories", "works": 1, "editions": 1,
                "aligned": 0, "added": 20, "unread": 1, "cover": null
              },
              "works": [
                {
                  "id": 20, "slug": "collected-stories-v1", "title": "Volume One",
                  "volume": 1, "volume_end": null, "aligned": false, "pages": 100,
                  "opens": "epub", "unread": true, "author": "Author B",
                  "editions": [
                    {
                      "key": "epub", "label": "EPUB", "members": 1, "pages": 100,
                      "missing": 0, "book": true, "cover": null, "author": "Author B"
                    }
                  ]
                }
              ]
            }
            """
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(json.utf8)
            )
        }
        defer { AppUITestURLProtocol.unregister(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let baseURL = try #require(URL(string: "https://\(host)"))
        let source = Source(id: "tyk-author", kind: .taiyaku, name: "Taiyaku", baseURL: baseURL)
        let series = Series(
            id: "tyk-author:series:10", sourceID: source.id, title: "Collected Stories",
            volumeCount: 1, unreadCount: 1, updatedAt: Date(timeIntervalSince1970: 20)
        )
        let library = TaiyakuLibrary(
            id: "tyk-author:lib:1", sourceID: source.id, remoteID: 1, name: "Books", scanned: true, sortOrder: 0
        )
        let catalog = CatalogStore(database: try DatabaseManager.inMemory())
        try catalog.upsertSources([source])
        try catalog.upsertCatalog(sourceID: source.id, series: [series], volumes: [])
        try catalog.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: [library],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(
                    libraryID: library.id, seriesID: series.id, sourceID: source.id,
                    volumeCount: 1, editionCount: 1, unreadCount: 1, sortOrder: 0, author: "Author A"
                ),
            ],
            volumeMemberships: []
        )

        let client = TaiyakuClient(baseURL: baseURL, session: session)
        let detail = try #require(try await client.fetchSeriesVolumes(
            sourceID: source.id, remoteSeriesID: 10, libraryRemoteID: library.remoteID
        ))
        try catalog.upsertSeriesDetail(
            sourceID: source.id, series: detail.series, volumes: detail.volumes,
            editions: detail.editions, taiyakuLibraryID: library.id
        )

        let scopedSeries = try catalog.fetchSeries(
            sourceID: source.id, taiyakuLibraryID: library.id, includeEPUBOnly: true
        )
        let scopedVolumes = try catalog.fetchVolumes(seriesID: series.id, taiyakuLibraryID: library.id, includeEPUB: true)
        #expect(scopedVolumes.map(\.author) == ["Author B"])
        let refreshedSeries = try #require(scopedSeries.first { $0.id == series.id })
        #expect(refreshedSeries.author == "Author A")
    }

    @Test("prepareTaiyakuReader preserves hand-edited edition labels while upgrading raw edition keys")
    @MainActor
    func testPrepareTaiyakuReaderPreservesHandEditedEditionLabel() async throws {
        let host = "hand-label-\(UUID().uuidString.lowercased()).local"
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/works/labeled-work" {
                let json = """
                {
                  "taiyaku": 1,
                  "work": { "title": "Labeled Work", "reading": "rtl" },
                  "editions": {
                    "jp": { "label": "Raw", "members": [{ "path": "jp.cbz", "sha256": "aaa", "pages": 24 }], "spreads": [] },
                    "en": { "label": "English", "members": [{ "path": "en.cbz", "sha256": "bbb", "pages": 24 }], "spreads": [] }
                  },
                  "hub": "jp",
                  "alignments": []
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(json.utf8))
            }
            if url.path == "/api/works/labeled-work/progress" {
                return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let source = Source(id: "tyk-lbl", kind: .taiyaku, name: "Taiyaku", baseURL: URL(string: "https://\(host)")!)
        let series = Series(id: "tyk-lbl:series:1", sourceID: source.id, title: "Labeled Series")
        let volID = "tyk-lbl:work:labeled-work"
        let jpEdition = Edition(
            id: "\(volID):jp",
            key: "jp",
            label: "Collector's Japanese",
            pageCount: 24,
            isDefault: true,
            volumeID: volID
        )
        let enEdition = Edition(
            id: "\(volID):en",
            key: "en",
            label: "en",
            pageCount: 24,
            isDefault: false,
            volumeID: volID
        )
        let volume = Volume(
            id: volID,
            sourceID: source.id,
            seriesID: series.id,
            title: "Labeled Work",
            editions: [jpEdition, enEdition]
        )
        try env.catalogStore.upsertSources([source])
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: [jpEdition, enEdition]
        )
        env.reloadFromStore()

        let prep = try await env.prepareTaiyakuReader(for: volume, currentEditions: [jpEdition, enEdition])
        let labelsByKey = Dictionary(uniqueKeysWithValues: prep.comicEditions.map { ($0.key, $0.label) })
        #expect(labelsByKey["jp"] == "Collector's Japanese")
        #expect(labelsByKey["en"] == "English")
    }

    @Test("Local archive import classifies single volume as .book, promotes second volume to .series, and standalone OPDS download uses .book")
    @MainActor
    func testLocalImportBookClassificationAndPromotionToSeries() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-book-promo-\(UUID().uuidString)", isDirectory: true)
        let localDir = tempRoot.appendingPathComponent("Local", isDirectory: true)
        let batch1Dir = tempRoot.appendingPathComponent("batch1", isDirectory: true)
        let batch2Dir = tempRoot.appendingPathComponent("batch2", isDirectory: true)
        let downloadsDir = tempRoot.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: batch1Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: batch2Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cbz1 = batch1Dir.appendingPathComponent("Solo Tale.cbz")
        let cbz2 = batch2Dir.appendingPathComponent("Solo Tale.cbz")
        try makeMinimalCBZ(at: cbz1)
        try makeMinimalCBZ(at: cbz2, names: ["001.png", "002.png"])

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = CapturingTransport()
        let manager = DownloadManager(downloadStore: downloadStore, transport: transport, downloadsDirectory: downloadsDir)
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            downloadManager: manager,
            localStorageDirectory: localDir,
            userDefaults: defaults
        )

        // First import -> standalone .book with standaloneVolumeID == volume.id.
        let firstCount = try await env.importLocalArchives([cbz1])
        #expect(firstCount.importedCount == 1)
        let firstSeries = try #require(env.series.first { $0.title == "Solo Tale" })
        let firstVolumes = try env.catalogStore.fetchVolumes(seriesID: firstSeries.id, includeEPUB: true)
        #expect(firstVolumes.count == 1)
        #expect(firstSeries.itemKind == .book)
        #expect(firstSeries.volumeCount == 1)
        #expect(firstSeries.editionCount == 1)
        #expect(firstSeries.standaloneVolumeID == firstVolumes[0].id)

        // Second import with same title -> promotes to .series with standaloneVolumeID == nil.
        let secondCount = try await env.importLocalArchives([cbz2])
        #expect(secondCount.importedCount == 1)
        let promotedSeries = try #require(env.series.first { $0.id == firstSeries.id })
        let promotedVolumes = try env.catalogStore.fetchVolumes(seriesID: firstSeries.id, includeEPUB: true)
        #expect(promotedVolumes.count == 2)
        #expect(promotedSeries.itemKind == .series)
        #expect(promotedSeries.volumeCount == 2)
        #expect(promotedSeries.standaloneVolumeID == nil)

        // Standalone OPDS publication download (series == nil) uses :standalone: ID and .book metadata.
        let opdsSource = Source(
            id: "opds-standalone",
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://komga.example/opds")!
        )
        try env.catalogStore.upsertSources([opdsSource])
        env.reloadFromStore()
        let standalonePub = OPDSPublication(
            id: "pub-solo-42",
            title: "One Shot Comic",
            links: [
                OPDSLink(
                    href: URL(string: "https://komga.example/books/42.cbz")!,
                    type: "application/vnd.comicbook+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
            ]
        )
        try env.enqueueOPDSPublicationDownload(standalonePub, source: opdsSource)
        let opdsBook = try #require(env.series.first { $0.id == "opds-standalone:standalone:pub-solo-42" })
        #expect(opdsBook.itemKind == .book)
        #expect(opdsBook.editionCount == 1)
        #expect(opdsBook.standaloneVolumeID == "opds-standalone:vol:pub-solo-42")
    }

    private struct PlaceWordsContract: Decodable {
        struct Vector: Decodable {
            let book: Bool
            let percent: Int?
            let page: Int?
            let upNext: Bool?
            let expected: String?
        }

        let placeWords: [Vector]
    }

    private struct ContinueCaptionsContract: Decodable {
        struct Vector: Decodable {
            let volume: Double?
            let end: Double?
            let words: String?
            let expected: String
        }

        let continueCaptions: [Vector]
    }

    private struct SeriesReadCountsContract: Decodable {
        struct Vector: Decodable {
            let count: Int
            let finished: Int
            let showRead: Bool?
            let expected: String
        }

        let seriesReadCounts: [Vector]
    }

    @Test("Place words match docs/contracts/browse-terminology.json")
    func testPlaceWordsMatchCrossClientContract() throws {
        let contract = try loadAppUIContract("browse-terminology", as: PlaceWordsContract.self)
        #expect(!contract.placeWords.isEmpty)
        for vector in contract.placeWords {
            let words = VolumeProgressFormatter.placeWords(
                page: vector.page,
                percent: vector.percent,
                isBook: vector.book,
                upNext: vector.upNext ?? false
            )
            #expect(words == vector.expected, "\(vector)")
        }
    }

    @Test("Continue captions match docs/contracts/browse-terminology.json")
    func testContinueCaptionsMatchCrossClientContract() throws {
        let contract = try loadAppUIContract("browse-terminology", as: ContinueCaptionsContract.self)
        #expect(!contract.continueCaptions.isEmpty)
        for vector in contract.continueCaptions {
            let caption = VolumeProgressFormatter.continueCaption(
                volume: vector.volume,
                end: vector.end,
                words: vector.words
            )
            #expect(caption == vector.expected, "\(vector)")
        }
    }

    @Test("Series read counts match docs/contracts/browse-terminology.json")
    func testSeriesReadCountsMatchCrossClientContract() throws {
        let contract = try loadAppUIContract("browse-terminology", as: SeriesReadCountsContract.self)
        #expect(!contract.seriesReadCounts.isEmpty)
        for vector in contract.seriesReadCounts {
            let series = Series(
                id: "series-\(vector.count)",
                sourceID: "src-1",
                title: "Series",
                volumeCount: vector.count,
                unreadCount: vector.count - vector.finished,
                itemKind: .series
            )
            let subtitle = BrowseLabelFormatter.tileSubtitle(for: series, showReadCount: vector.showRead ?? true)
            #expect(subtitle == vector.expected, "\(vector)")
        }
    }

    private struct BrowseTerminologyContract: Decodable {
        struct CountVector: Decodable {
            let count: Int
            let expected: String
        }

        struct VolumeNumberVector: Decodable {
            let volume: Double
            let end: Double?
            let expected: String
        }

        let sidebarHeading: String
        let seriesVolumeCounts: [CountVector]
        let bookEditionCounts: [CountVector]
        let volumeNumbers: [VolumeNumberVector]
    }

    @MainActor
    @Test("Cached library search matches docs/contracts/library-search.json")
    func testCachedLibrarySearchMatchesCrossClientContract() async throws {
        struct Vector: Decodable {
            let title: String
            let query: String
            let matches: Bool
        }

        let vectors = try loadAppUIContract("library-search", as: [Vector].self)
        let catalog = CatalogStore(database: try DatabaseManager.inMemory())
        let source = Source(id: "contract", kind: .taiyaku, name: "Contract")
        try catalog.upsertSources([source])
        let scope = LibraryScope.source(sourceID: source.id)
        let search = LibrarySearch(debounce: .zero)

        for (version, vector) in vectors.enumerated() {
            let titleID = "contract:series:1"
            let authorID = "contract:series:2"
            let volumeTitleID = "contract:series:3"
            let volumeAuthorID = "contract:series:4"
            try catalog.upsertCatalog(sourceID: source.id, series: [
                Series(id: titleID, sourceID: source.id, title: vector.title),
                Series(id: authorID, sourceID: source.id, title: "🦉", author: vector.title),
                Series(id: volumeTitleID, sourceID: source.id, title: "🦉"),
                Series(id: volumeAuthorID, sourceID: source.id, title: "🦉"),
            ], volumes: [
                Volume(id: "title", sourceID: source.id, seriesID: volumeTitleID, title: vector.title),
                Volume(id: "author", sourceID: source.id, seriesID: volumeAuthorID, title: "🦉", author: vector.title),
            ])
            let request = LibrarySearch.Request(query: vector.query, scope: scope, dataVersion: version)
            await search.run(request, load: {
                try LibrarySearchLookup(scope: scope, sources: [source], libraries: [], catalog: catalog)
            }) { _, _ in nil }

            let expected: Set<String> = vector.matches ? [titleID, authorID, volumeTitleID, volumeAuthorID] : []
            #expect(Set(search.presentation(for: request).items.map(\.id)) == expected,
                    "\(vector.title.debugDescription) queried with \(vector.query.debugDescription)")
        }
    }

    @MainActor
    @Test("Cached library search ranking and wire order match docs/contracts/library-search-ranking.json")
    func testCachedLibrarySearchRankingMatchesCrossClientContract() async throws {
        struct Candidate: Decodable {
            let id: String
            let title: String
            let kind: String?
            let volumes: [String]?
            let authors: [String]?
        }

        struct RankingVector: Decodable {
            let name: String
            let query: String
            let requiresAliases: Bool?
            let candidates: [Candidate]
            let expectedOrder: [String]
        }

        struct WireSeries: Decodable {
            let id: Int
            let title: String
        }

        struct WireUnfiled: Decodable {
            let id: Int
            let slug: String
            let title: String
        }

        struct WireOrderVector: Decodable {
            let name: String
            let series: [WireSeries]
            let unfiled: [WireUnfiled]
            let order: [TaiyakuSearchHitRefDTO]?
            let expected: [String]
        }

        struct RankingContract: Decodable {
            let ranking: [RankingVector]
            let wireOrder: [WireOrderVector]
        }

        let contract = try loadAppUIContract("library-search-ranking", as: RankingContract.self)
        let catalog = CatalogStore(database: try DatabaseManager.inMemory())
        let source = Source(id: "contract", kind: .taiyaku, name: "Contract")
        try catalog.upsertSources([source])
        let scope = LibraryScope.source(sourceID: source.id)
        let search = LibrarySearch(debounce: .zero)

        for (version, vector) in contract.ranking.enumerated() where vector.requiresAliases != true {
            // Give the highest-ranked expected item the oldest timestamp so updatedAt DESC cannot pass by accident.
            let rankByID = Dictionary(uniqueKeysWithValues: vector.expectedOrder.enumerated().map { ($0.element, $0.offset) })
            var seriesList: [Series] = []
            var volumeList: [Volume] = []
            for candidate in vector.candidates {
                let rankPos = rankByID[candidate.id] ?? 0
                let updatedAt = Date(timeIntervalSince1970: Double(rankPos + 1))
                let authors = candidate.authors ?? []
                seriesList.append(Series(
                    id: candidate.id,
                    sourceID: source.id,
                    title: candidate.title,
                    updatedAt: updatedAt,
                    itemKind: candidate.kind == "unfiled" ? .book : .series,
                    author: authors.first
                ))
                for (index, volumeTitle) in (candidate.volumes ?? []).enumerated() {
                    volumeList.append(Volume(
                        id: "\(candidate.id):vol:\(index)",
                        sourceID: source.id,
                        seriesID: candidate.id,
                        title: volumeTitle
                    ))
                }
                for (index, author) in authors.dropFirst().enumerated() {
                    volumeList.append(Volume(
                        id: "\(candidate.id):author:\(index)",
                        sourceID: source.id,
                        seriesID: candidate.id,
                        title: "",
                        author: author
                    ))
                }
            }
            try catalog.upsertCatalog(sourceID: source.id, series: seriesList, volumes: volumeList)
            let request = LibrarySearch.Request(query: vector.query, scope: scope, dataVersion: version)
            await search.run(request, load: {
                try LibrarySearchLookup(scope: scope, sources: [source], libraries: [], catalog: catalog)
            }) { _, _ in nil }

            #expect(
                search.presentation(for: request).items.map(\.id) == vector.expectedOrder,
                "\(vector.name)"
            )
        }

        let target = LibrarySearchLookup.Target(sourceID: source.id, libraryID: nil)
        for vector in contract.wireOrder {
            let grid = TaiyakuLibraryGridDTO(
                series: vector.series.map {
                    TaiyakuSeriesCardDTO(id: $0.id, title: $0.title, works: 1, editions: 1, aligned: 0, added: 0, unread: 0)
                },
                unfiled: vector.unfiled.map {
                    TaiyakuWorkCardDTO(id: $0.id, slug: $0.slug, title: $0.title, aligned: false, pages: 1, opens: "jp", unread: true, editions: [])
                },
                searchVersion: 2,
                order: vector.order
            )
            let expected = try vector.expected.map { entry -> String in
                if let rawID = entry.split(separator: ":", maxSplits: 1).last, entry.hasPrefix("series:") {
                    let remoteID = try #require(Int(rawID))
                    return TaiyakuClient.seriesID(sourceID: source.id, remoteID: remoteID)
                }
                if let slug = entry.split(separator: ":", maxSplits: 1).last, entry.hasPrefix("unfiled:") {
                    return TaiyakuClient.unfiledSeriesID(sourceID: source.id, slug: String(slug))
                }
                Issue.record("Unexpected wireOrder entry: \(entry)")
                return entry
            }
            #expect(target.matches(in: grid) == expected, "\(vector.name)")
        }
    }

    @Test("Browse terminology matches docs/contracts/browse-terminology.json")
    func testBrowseTerminologyMatchesCrossClientContract() throws {
        let contract = try loadAppUIContract("browse-terminology", as: BrowseTerminologyContract.self)

        #expect(BrowseLabelFormatter.sidebarHeading == contract.sidebarHeading)

        for vector in contract.seriesVolumeCounts {
            let series = Series(
                id: "series-\(vector.count)",
                sourceID: "src-1",
                title: "Series \(vector.count)",
                volumeCount: vector.count,
                unreadCount: vector.count,
                itemKind: .series
            )
            #expect(BrowseLabelFormatter.tileSubtitle(for: series, showReadCount: true) == vector.expected)
        }

        for vector in contract.bookEditionCounts {
            let book = Series(
                id: "book-\(vector.count)",
                sourceID: "src-1",
                title: "Book \(vector.count)",
                volumeCount: 1,
                itemKind: .book,
                editionCount: vector.count,
                standaloneVolumeID: "vol-\(vector.count)"
            )
            #expect(BrowseLabelFormatter.tileSubtitle(for: book, showReadCount: true) == vector.expected)
        }

        for vector in contract.volumeNumbers {
            #expect(
                TaiyakuFormatters.volumeNumberText(vector.volume, end: vector.end) == vector.expected
            )
        }
    }

    @Test("BrowseLabelFormatter handles zero-volume, grid count summaries, and detail loading states")
    func testBrowseLabelFormatterEdgeCases() {
        let zeroSeries = Series(id: "s0", sourceID: "src", title: "Empty Series", volumeCount: 0, itemKind: .series)
        let negativeSeries = Series(id: "sneg", sourceID: "src", title: "Bad Series", volumeCount: -2, itemKind: .series)
        #expect(BrowseLabelFormatter.tileSubtitle(for: zeroSeries, showReadCount: true) == nil)
        #expect(BrowseLabelFormatter.tileSubtitle(for: negativeSeries, showReadCount: true) == nil)

        let oneSeries = Series(id: "s1", sourceID: "src", title: "Series 1", volumeCount: 1, itemKind: .series)
        let twoSeries = Series(id: "s2", sourceID: "src", title: "Series 2", volumeCount: 4, itemKind: .series)
        let book1 = Series(id: "b1", sourceID: "src", title: "Book 1", volumeCount: 1, itemKind: .book, editionCount: 1, standaloneVolumeID: "v1")
        let book2 = Series(id: "b2", sourceID: "src", title: "Book 2", volumeCount: 1, itemKind: .book, editionCount: 2, standaloneVolumeID: "v2")
        let book3 = Series(id: "b3", sourceID: "src", title: "Book 3", volumeCount: 1, itemKind: .book, editionCount: 1, standaloneVolumeID: "v3")

        #expect(BrowseLabelFormatter.gridCountSummary(for: []) == "")
        #expect(BrowseLabelFormatter.gridCountSummary(for: [book1]) == "1 book")
        #expect(BrowseLabelFormatter.gridCountSummary(for: [book1, book2, book3]) == "3 books")
        #expect(BrowseLabelFormatter.gridCountSummary(for: [oneSeries, twoSeries]) == "2 series")
        #expect(BrowseLabelFormatter.gridCountSummary(for: [oneSeries, book1]) == "2 items")

        #expect(
            BrowseLabelFormatter.seriesDetailVolumeCountText(loadedCount: 0, fallbackCount: 5, isLoading: true)
                == "5 volumes"
        )
        #expect(
            BrowseLabelFormatter.seriesDetailVolumeCountText(loadedCount: 0, fallbackCount: 1, isLoading: true)
                == "1 volume"
        )
        #expect(
            BrowseLabelFormatter.seriesDetailVolumeCountText(loadedCount: 1, fallbackCount: 5, isLoading: false)
                == "1 volume"
        )
        #expect(
            BrowseLabelFormatter.seriesDetailVolumeCountText(loadedCount: 0, fallbackCount: 0, isLoading: true)
                == nil
        )
        #expect(
            BrowseLabelFormatter.seriesDetailVolumeCountText(loadedCount: 0, fallbackCount: 0, isLoading: false)
                == nil
        )
        #expect(
            BrowseLabelFormatter.seriesDetailVolumeCountText(loadedCount: 0, fallbackCount: 5, isLoading: false)
                == nil
        )

        #expect(TaiyakuFormatters.volumeNumberText(10.5) == "Vol. 10.5")
        #expect(TaiyakuFormatters.volumeNumberText(10.5, end: 12) == "Vol. 10.5–12")
        #expect(TaiyakuFormatters.volumeNumberText(10.25) == "Vol. 10.25")
    }

    @Test("LibraryEmptyState shows empty-library state for empty scopes and filter state only for search or media filters")
    func testLibraryEmptyStateDistinguishesEmptyScopeFromActiveFilters() {
        let scopedLibrary: LibraryScope = .taiyakuLibrary(sourceID: "src-1", libraryID: "src-1:lib:1")
        let scopedLocalSource: LibraryScope = .source(sourceID: "local")

        let emptyScoped = LibraryEmptyState.resolve(
            searchText: "",
            activeScope: scopedLibrary,
            showMediaFilterChips: false,
            selectedMediaFilter: .all,
            canRefreshScope: true
        )
        #expect(emptyScoped == .emptyScope(isAllLibraries: false, canRefresh: true))
        #expect(emptyScoped.title == "No Items Yet")
        #expect(emptyScoped.systemImage == "book.closed")
        #expect(emptyScoped.message == "This library has no readable items yet. Pull down to refresh.")

        let emptyLocal = LibraryEmptyState.resolve(
            searchText: "",
            activeScope: scopedLocalSource,
            showMediaFilterChips: false,
            selectedMediaFilter: .all,
            canRefreshScope: false
        )
        #expect(emptyLocal == .emptyScope(isAllLibraries: false, canRefresh: false))
        #expect(emptyLocal.title == "No Items Yet")
        #expect(emptyLocal.systemImage == "book.closed")
        #expect(emptyLocal.message == "This library has no readable items yet.")

        let emptyAll = LibraryEmptyState.resolve(
            searchText: "",
            activeScope: .all,
            showMediaFilterChips: false,
            selectedMediaFilter: .all,
            canRefreshScope: true
        )
        #expect(emptyAll == .emptyScope(isAllLibraries: true, canRefresh: true))
        #expect(emptyAll.title == "No Items Yet")
        #expect(emptyAll.systemImage == "book.closed")

        let activeSearch = LibraryEmptyState.resolve(
            searchText: "Kokoro",
            activeScope: scopedLibrary,
            showMediaFilterChips: true,
            selectedMediaFilter: .books,
            canRefreshScope: true
        )
        #expect(activeSearch == .searchNoMatches(query: "Kokoro"))
        #expect(activeSearch.title == "No Matching Items")
        #expect(activeSearch.systemImage == "magnifyingglass")

        let activeMediaFilter = LibraryEmptyState.resolve(
            searchText: "",
            activeScope: scopedLibrary,
            showMediaFilterChips: true,
            selectedMediaFilter: .books,
            canRefreshScope: true
        )
        #expect(activeMediaFilter == .mediaFilterNoMatches)
        #expect(activeMediaFilter.title == "No Matching Items")
        #expect(activeMediaFilter.systemImage == "magnifyingglass")

        // When media filter chips are hidden, a stale non-.all selection does not mask an empty library.
        let hiddenChipsEmptyScope = LibraryEmptyState.resolve(
            searchText: "",
            activeScope: scopedLibrary,
            showMediaFilterChips: false,
            selectedMediaFilter: .books,
            canRefreshScope: true
        )
        #expect(hiddenChipsEmptyScope == .emptyScope(isAllLibraries: false, canRefresh: true))

        let readingOne = emptyAll.whileReading(["Stump"])
        #expect(readingOne == .readingSources(names: ["Stump"]))
        #expect(readingOne.title == "Reading “Stump”")
        #expect(readingOne.systemImage == "book.closed")
        // The lines of the sources stand in its place.
        #expect(readingOne.message == nil)
        #expect(!readingOne.showsClearFiltersAction)

        let readingTwo = emptyScoped.whileReading(["Komga", "Stump"])
        #expect(readingTwo.title == "Reading “Komga” and “Stump”")
        #expect(readingTwo.message == nil)

        let emptyGroup = LibraryEmptyState.emptyScope(isAllLibraries: false, canRefresh: true, isGroup: true)
        #expect(emptyGroup.whileReading(["Stump"]) == readingOne)

        #expect(emptyAll.whileReading([]) == emptyAll)
        // The person can change a search or a filter that finds nothing, also while a source is read.
        let otherStates: [LibraryEmptyState] = [
            activeSearch, .searchUnavailable(query: "Kokoro"), .searchNeedsRefresh,
            activeMediaFilter, .statusFilterNoMatches,
        ]
        for state in otherStates {
            #expect(state.whileReading(["Stump"]) == state)
        }

        #expect(readingOne.announcement(after: emptyAll) == "Reading “Stump”")
        #expect(emptyAll.announcement(after: readingOne) == "No Items Yet")
        #expect(readingTwo.announcement(after: readingOne) == nil)
        #expect(emptyAll.announcement(after: activeSearch) == nil)
    }

    @Test("The row of a source says when it was synced as its reader writes a time, with the day unless that is today")
    func testSourceResultText() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        func date(day: Int, hour: Int, minute: Int) throws -> Date {
            try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute)))
        }
        func text(at hour: Int, _ minute: Int, now: Date, _ locale: Locale) throws -> String {
            try SourceResult.synced(date(day: 22, hour: hour, minute: minute))
                .text(now: now, calendar: calendar, locale: locale)
                .replacingOccurrences(of: "\u{202F}", with: " ")
        }
        let (british, american) = (Locale(identifier: "en_GB"), Locale(identifier: "en_US"))
        var components = Locale.Components(locale: american)
        components.hourCycle = .zeroToTwentyThree
        let americanWith24Hours = Locale(components: components)

        // The day begins in this time zone while it is still the day before in Greenwich.
        let today = try date(day: 22, hour: 23, minute: 59)
        #expect(try text(at: 14, 5, now: today, british) == "Synced at 14:05")
        #expect(try text(at: 0, 0, now: today, british) == "Synced at 00:00")
        #expect(try text(at: 14, 5, now: today, american) == "Synced at 2:05 PM")
        #expect(try text(at: 14, 5, now: today, americanWith24Hours) == "Synced at 14:05")

        // Less than a day later, and on the same day of another month.
        let tomorrow = try date(day: 23, hour: 0, minute: 0)
        let nextMonth = try #require(calendar.date(byAdding: .month, value: 1, to: today))
        for later in [tomorrow, nextMonth] {
            #expect(try text(at: 14, 5, now: later, british) == "Synced on 22 Dec at 14:05")
            #expect(try text(at: 14, 5, now: later, american) == "Synced on Dec 22 at 2:05 PM")
        }

        for (extent, suffix) in [(OPDSRefreshRecord.Extent.quick, "Quick refresh"), (.some, "Checked some series")] {
            let result = try SourceResult.synced(date(day: 22, hour: 14, minute: 5), extent)
            #expect(result.text(now: today, calendar: calendar, locale: british) == "Synced at 14:05 · \(suffix)")
            #expect(result.text(now: tomorrow, calendar: calendar, locale: british) == "Synced on 22 Dec at 14:05 · \(suffix)")
        }

        let message = SourceResult.message("Connected")
        #expect(message.text(now: today, calendar: calendar, locale: british) == "Connected")
    }

    @Test("The row of a source says that it is read, or else that its connection is tested, or else what came of both")
    func testSourceRowStates() {
        let source = Source(id: "stump", kind: .opds, name: "Stump", baseURL: nil)
        let synced = SourceResult.synced(Date(timeIntervalSinceReferenceDate: 788_000_000))
        func state(isBeingRead: Bool, isTested: Bool) -> SourceRowState {
            SourceRowState(
                source: source,
                isBeingRead: isBeingRead,
                isTested: isTested,
                result: synced,
                problem: SourceRefreshNotice(source: source, problem: .init(kind: .failed, reason: "It gave no answer.")),
                remark: "The last try got no answer."
            )
        }

        for isTested in [false, true] {
            let beingRead = state(isBeingRead: true, isTested: isTested)
            #expect(beingRead.text == nil)
            #expect(beingRead.problem == nil)
            #expect(beingRead.remark == nil)
            #expect(beingRead.showsSpinner)
            #expect(beingRead.spinnerLabel == nil)
        }

        let tested = state(isBeingRead: false, isTested: true)
        #expect(tested.text == nil)
        #expect(tested.problem == nil)
        #expect(tested.remark == nil)
        #expect(tested.showsSpinner)
        #expect(tested.spinnerLabel == "Testing the connection to Stump")

        let idle = state(isBeingRead: false, isTested: false)
        #expect(idle.text == synced.text())
        #expect(
            idle.problem
                == "“Stump” could not be refreshed. The library shown may be out of date. It gave no answer."
        )
        #expect(idle.remark == "The last try got no answer.")
        #expect(!idle.showsSpinner)
        #expect(idle.spinnerLabel == nil)

        let new = SourceRowState(
            source: source, isBeingRead: false, isTested: false, result: nil, problem: nil, remark: nil
        )
        #expect(new == .idle(result: nil, problem: nil, remark: nil))
        #expect(new.text == nil)
        #expect(new.problem == nil)
        #expect(new.remark == nil)
    }

    @Test("The time of the last sync and the remark make one line, and the result of a connection test makes none")
    func testSourceRowLine() {
        let synced = SourceResult.synced(Date(timeIntervalSinceReferenceDate: 788_000_000), .quick)
        let remark = "The last try got no answer."
        func line(_ result: SourceResult?, _ remark: String?) -> String? {
            SourceRowState.idle(result: result, problem: "It failed.", remark: remark).line
        }
        #expect(line(synced, remark) == "\(synced.text()) · The last try got no answer.")
        #expect(line(synced, nil) == nil)
        #expect(line(nil, remark) == nil)
        #expect(line(.message("Connection failed: It gave no answer."), remark) == nil)
        #expect(SourceRowState.beingRead.line == nil)
    }

    @Test("Media filter chips stay hidden whenever any scoped series is unhydrated")
    func testMediaFilterChipsHiddenWhenAnyScopedSeriesIsUnhydrated() {
        let comicSeries = Series(id: "comic-1", sourceID: "src", title: "Comic", volumeCount: 3, itemKind: .series)
        let epubBook = Series(id: "book-1", sourceID: "src", title: "Novel", volumeCount: 1, itemKind: .book, standaloneVolumeID: "v-book-1")
        let unhydratedSeries = Series(id: "unhydrated-1", sourceID: "src", title: "Unopened", volumeCount: 12, itemKind: .series)

        let hydratedKinds: [String: Set<MediaKind>] = [
            comicSeries.id: [.comic],
            epubBook.id: [.epub],
        ]
        #expect(
            LibraryMediaClassifier.shouldShowMediaFilterChips(
                for: [comicSeries, epubBook],
                mediaKindsBySeriesID: hydratedKinds
            )
        )

        var withEmptyUnhydrated = hydratedKinds
        withEmptyUnhydrated[unhydratedSeries.id] = []
        #expect(
            !LibraryMediaClassifier.shouldShowMediaFilterChips(
                for: [comicSeries, epubBook, unhydratedSeries],
                mediaKindsBySeriesID: withEmptyUnhydrated
            )
        )

        #expect(
            !LibraryMediaClassifier.shouldShowMediaFilterChips(
                for: [comicSeries, epubBook, unhydratedSeries],
                mediaKindsBySeriesID: hydratedKinds
            )
        )

        #expect(
            !LibraryMediaClassifier.shouldShowMediaFilterChips(
                for: [],
                mediaKindsBySeriesID: hydratedKinds
            )
        )
    }

    @Test("CoverPlaceholderContent normalizes title/author and hides author below minimum width")
    func testCoverPlaceholderContentWithAndWithoutAuthor() {
        #expect(CoverPlaceholderContent.minimumAuthorWidth == 64)

        let full = CoverPlaceholderContent.make(
            title: "Finding Time Again",
            author: "Marcel Proust",
            width: 120
        )
        #expect(full.title == "Finding Time Again")
        #expect(full.author == "Marcel Proust")
        #expect(full.showsDivider == true)

        let nilAuthor = CoverPlaceholderContent.make(
            title: "Finding Time Again",
            author: nil,
            width: 120
        )
        #expect(nilAuthor.title == "Finding Time Again")
        #expect(nilAuthor.author == nil)
        #expect(nilAuthor.showsDivider == false)

        let blankAuthor = CoverPlaceholderContent.make(
            title: "Finding Time Again",
            author: "   \n ",
            width: 120
        )
        #expect(blankAuthor.title == "Finding Time Again")
        #expect(blankAuthor.author == nil)
        #expect(blankAuthor.showsDivider == false)

        let compact = CoverPlaceholderContent.make(
            title: "Finding Time Again",
            author: "Marcel Proust",
            width: 40
        )
        #expect(compact.title == "Finding Time Again")
        #expect(compact.author == nil)
        #expect(compact.showsDivider == false)

        let boundaryAtMinWidth = CoverPlaceholderContent.make(
            title: "Finding Time Again",
            author: "  Marcel Proust  ",
            width: 64
        )
        #expect(boundaryAtMinWidth.author == "Marcel Proust")
        #expect(boundaryAtMinWidth.showsDivider == true)

        let defaultWidth = CoverPlaceholderContent.make(
            title: "Finding Time Again",
            author: "Marcel Proust"
        )
        #expect(defaultWidth.author == "Marcel Proust")
        #expect(defaultWidth.showsDivider == true)

        let blankTitle = CoverPlaceholderContent.make(
            title: "   ",
            author: "Marcel Proust",
            width: 120
        )
        #expect(blankTitle.title == nil)
        #expect(blankTitle.author == "Marcel Proust")
        #expect(blankTitle.showsDivider == false)
    }

    @Test("Local EPUB import extracts aut-first primaryAuthor and persists it on Series and Volume")
    @MainActor
    func testLocalEPUBImportPersistsPrimaryAuthorOnSeriesAndVolume() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-epub-author-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let epubURL = tempRoot.appendingPathComponent("kokoro.epub")
        try makeMinimalEPUB(
            at: epubURL,
            title: "こころ",
            coverData: nil,
            creatorsXML: """
            <dc:creator opf:role="ill">Artist</dc:creator>
            <dc:creator opf:role="aut">Natsume Soseki</dc:creator>
            """
        )

        let db = try DatabaseManager.inMemory()
        let storageDir = tempRoot.appendingPathComponent("LocalStorage", isDirectory: true)
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            localStorageDirectory: storageDir,
            epubCacheDirectory: cacheDir,
            userDefaults: defaults
        )

        let imported = try await env.importLocalEPUBFiles([epubURL])
        #expect(imported.importedCount == 1)
        #expect(env.series.count == 1)

        let importedSeries = try #require(env.series.first)
        #expect(importedSeries.coverURL == nil)
        #expect(importedSeries.author == "Natsume Soseki")

        let persistedSeries = try env.catalogStore.fetchSeries(sourceID: importedSeries.sourceID, includeEPUBOnly: true)
        #expect(persistedSeries.first?.author == "Natsume Soseki")

        let volumes = try env.catalogStore.fetchVolumes(seriesID: importedSeries.id, includeEPUB: true)
        #expect(volumes.count == 1)
        #expect(volumes[0].author == "Natsume Soseki")
    }

    @Test @MainActor
    func testSparseOPDSDownloadPreservesOnlyTheExactIndexedVolumeAuthor() async throws {
        let host = "opds-sparse-author-\(UUID().uuidString.lowercased()).local"
        let feedURL = try #require(URL(string: "https://\(host)/feed"))
        func entry(id: String, position: Int, authorJSON: String) -> String {
            """
            {
              "metadata": {
                "identifier": "\(id)", "title": "Book \(position)", "author": \(authorJSON),
                "belongsTo": {"series":{"name":"Series","identifier":"series","position":\(position)}}
              },
              "links": [{"rel":"http://opds-spec.org/acquisition","href":"/\(id).epub","type":"application/epub+zip"}]
            }
            """
        }
        let entries = [
            entry(id: "shared", position: 1, authorJSON: "null"),
            entry(id: "shared", position: 1, authorJSON: #"[{"name":"Indexed Author"}]"#),
            entry(id: "shared", position: 1, authorJSON: #"[{"name":"Explicit Author"}]"#),
            entry(id: "sibling", position: 2, authorJSON: "null"),
        ].joined(separator: ",")
        let feedJSON = """
        {"metadata":{"title":"OPDS"},"publications":[\(entries)]}
        """
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                Data(feedJSON.utf8)
            )
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-opds-sparse-author-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let db = try DatabaseManager.inMemory()
        let manager = DownloadManager(downloadStore: DownloadStore(database: db), transport: CapturingTransport(), downloadsDirectory: tempRoot)
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let env = AppEnvironment(database: db, downloadManager: manager, userDefaults: defaults, urlSession: session)
        let source = Source(id: "opds", kind: .opds, name: "OPDS", baseURL: feedURL)
        try env.catalogStore.upsertSources([source])
        try await env.refreshSource(source)
        #expect(try env.catalogStore.fetchVolume(id: "opds:vol:shared")?.author == "Indexed Author")

        let feed = try await OPDSAdapter(session: session).detectAndFetchFeed(url: feedURL, authHeader: nil).feed
        let sparseDuplicate = try #require(feed.publications.first { $0.id == "shared" && $0.primaryAuthor == nil })
        try env.enqueueOPDSPublicationDownload(sparseDuplicate, source: source)
        #expect(try env.catalogStore.fetchVolume(id: "opds:vol:shared")?.author == "Indexed Author")

        let sibling = try #require(feed.publications.first { $0.id == "sibling" })
        try env.enqueueOPDSPublicationDownload(sibling, source: source)
        let downloadedSibling = try #require(try env.catalogStore.fetchVolume(id: "opds:vol:sibling"))
        #expect(downloadedSibling.author == nil)

        let explicitDuplicate = try #require(feed.publications.first { $0.primaryAuthor == "Explicit Author" })
        try env.enqueueOPDSPublicationDownload(explicitDuplicate, source: source)
        #expect(try env.catalogStore.fetchVolume(id: "opds:vol:shared")?.author == "Explicit Author")
        #expect(env.series.first { $0.id == "opds:series:series" }?.author == "Indexed Author")
    }

    @Test("OPDS publication download persists author and preserves existing series author")
    @MainActor
    func testEnqueueOPDSPublicationDownloadPreservesAndPersistsAuthor() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-appui-opds-author-\(UUID().uuidString)", isDirectory: true)
        let downloadsDir = tempRoot.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let db = try DatabaseManager.inMemory()
        let downloadStore = DownloadStore(database: db)
        let transport = CapturingTransport()
        let manager = DownloadManager(downloadStore: downloadStore, transport: transport, downloadsDirectory: downloadsDir)
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            downloadManager: manager,
            userDefaults: defaults
        )
        let source = Source(
            id: "opds-author",
            kind: .opds,
            name: "OPDS",
            baseURL: URL(string: "https://opds.example/feed")!
        )
        let existingSeries = Series(
            id: "opds-author:series:series-1",
            sourceID: source.id,
            title: "Series One",
            volumeCount: 1,
            unreadCount: 1,
            author: "Existing Series Author"
        )
        try env.catalogStore.upsertSources([source])
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [existingSeries],
            volumes: [],
            editions: [],
            pruneMissing: false
        )
        env.reloadFromStore()

        let standalonePub = OPDSPublication(
            id: "solo-book",
            title: "Solo Book",
            authors: ["  Marcel Proust  "],
            links: [
                OPDSLink(
                    href: URL(string: "https://opds.example/solo.epub")!,
                    type: "application/epub+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
            ]
        )
        try env.enqueueOPDSPublicationDownload(standalonePub, source: source)

        let standaloneSeries = try #require(env.series.first { $0.id == "opds-author:standalone:solo-book" })
        #expect(standaloneSeries.author == "Marcel Proust")
        let standaloneVolumes = try env.catalogStore.fetchVolumes(seriesID: standaloneSeries.id, includeEPUB: true)
        #expect(standaloneVolumes.first?.author == "Marcel Proust")

        for authors in [["  Revised   Byline  "], []] {
            let update = OPDSPublication(
                id: standalonePub.id, title: standalonePub.title, authors: authors, links: standalonePub.links
            )
            try env.enqueueOPDSPublicationDownload(update, source: source)
            let tile = try #require(env.scopedSeries(for: .source(sourceID: source.id)).first { $0.id == standaloneSeries.id })
            #expect(tile.itemKind == .book)
            #expect(tile.author == "Revised Byline")
            let saved = try #require(try env.catalogStore.fetchVolume(id: "opds-author:vol:solo-book"))
            #expect(saved.author == "Revised Byline")
        }

        let volumeWithoutAuthor = OPDSPublication(
            id: "vol-2",
            title: "Series One Vol. 2",
            authors: [],
            series: OPDSSeriesInfo(name: "Series One", identifier: "series-1", position: 2),
            links: [
                OPDSLink(
                    href: URL(string: "https://opds.example/vol2.epub")!,
                    type: "application/epub+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
            ]
        )
        try env.enqueueOPDSPublicationDownload(volumeWithoutAuthor, source: source)

        let updatedSeries = try #require(env.series.first { $0.id == existingSeries.id })
        #expect(updatedSeries.author == "Existing Series Author")

        // Out-of-band persisted series (not yet loaded into env.series) also preserves its author.
        let uncachedSeries = Series(
            id: "opds-author:series:series-2",
            sourceID: source.id,
            title: "Series Two",
            volumeCount: 1,
            unreadCount: 1,
            author: "Persisted Store Author"
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [uncachedSeries],
            volumes: [],
            editions: [],
            pruneMissing: false
        )
        let uncachedVolumeWithoutAuthor = OPDSPublication(
            id: "vol-2b",
            title: "Series Two Vol. 2",
            authors: [],
            series: OPDSSeriesInfo(name: "Series Two", identifier: "series-2", position: 2),
            links: [
                OPDSLink(
                    href: URL(string: "https://opds.example/vol2b.epub")!,
                    type: "application/epub+zip",
                    rels: ["http://opds-spec.org/acquisition"]
                ),
            ]
        )
        try env.enqueueOPDSPublicationDownload(uncachedVolumeWithoutAuthor, source: source)

        let persistedUncachedSeries = try #require(
            env.catalogStore.fetchSeries(sourceID: source.id, includeEPUBOnly: true).first { $0.id == uncachedSeries.id }
        )
        #expect(persistedUncachedSeries.author == "Persisted Store Author")
    }

    @Test("OPDS testConnection and OPDS EPUB cache requests allow in-memory cookies for authed and unauthed sources")
    @MainActor
    func testOPDSTestConnectionAndEPUBCacheCookiePolicies() async throws {
        let host = "opds-cookie-policy-\(UUID().uuidString.lowercased()).local"
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-opds-epub-cookie-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let epubURL = tempRoot.appendingPathComponent("sample.epub")
        try makeMinimalEPUB(at: epubURL, title: "Sample", coverData: nil)
        let epubBytes = try Data(contentsOf: epubURL)

        struct Captured: Sendable {
            let path: String
            let shouldHandleCookies: Bool
            let cachePolicy: URLRequest.CachePolicy
        }
        final class CapturedList: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [Captured] = []
            func append(_ item: Captured) {
                lock.withLock { items.append(item) }
            }
            var snapshot: [Captured] {
                lock.withLock { items }
            }
        }
        let captured = CapturedList()

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            captured.append(
                Captured(
                    path: url.path,
                    shouldHandleCookies: request.httpShouldHandleCookies,
                    cachePolicy: request.cachePolicy
                )
            )
            if url.path == "/opds/v2/catalog" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/opds+json"])!,
                    Data(#"{"metadata":{"title":"Komga"}}"#.utf8)
                )
            }
            if url.path.hasPrefix("/books/") {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/epub+zip"])!,
                    epubBytes
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let session = URLSession(configuration: config)

        let db = try DatabaseManager.inMemory()
        let creds = InMemoryCredentialProvider()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            credentials: creds,
            localStorageDirectory: tempRoot.appendingPathComponent("Local", isDirectory: true),
            epubCacheDirectory: tempRoot.appendingPathComponent("EPUBCache", isDirectory: true),
            userDefaults: defaults,
            urlSession: session
        )

        let catalogURL = URL(string: "https://\(host)/opds/v2/catalog")!
        _ = try await env.testConnection(
            kind: .opds,
            baseURL: catalogURL,
            sourceCredentials: .basic(username: "u", password: "p")
        )
        _ = try await env.testConnection(
            kind: .opds,
            baseURL: catalogURL,
            sourceCredentials: nil
        )

        let authedSource = try await env.saveSource(
            kind: .opds,
            name: "Komga Authed",
            baseURL: catalogURL,
            sourceCredentials: .basic(username: "u", password: "p")
        )
        let unauthedSource = try await env.saveSource(
            kind: .opds,
            name: "Komga Public",
            baseURL: catalogURL,
            sourceCredentials: nil
        )

        let authedEd = Edition(
            id: "ed-authed",
            key: "default",
            label: "EPUB",
            pageCount: 10,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "vol-authed",
            remoteURL: URL(string: "https://\(host)/books/authed.epub")!
        )
        let authedVol = Volume(
            id: "vol-authed",
            sourceID: authedSource.id,
            seriesID: "ser-authed",
            title: "Authed Book",
            mediaKind: .epub,
            editions: [authedEd]
        )

        let unauthedEd = Edition(
            id: "ed-unauthed",
            key: "default",
            label: "EPUB",
            pageCount: 10,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "vol-unauthed",
            remoteURL: URL(string: "https://\(host)/books/unauthed.epub")!
        )
        let unauthedVol = Volume(
            id: "vol-unauthed",
            sourceID: unauthedSource.id,
            seriesID: "ser-unauthed",
            title: "Public Book",
            mediaKind: .epub,
            editions: [unauthedEd]
        )

        _ = try await env.resolveLocalEPUBFile(for: authedVol, edition: authedEd)
        _ = try await env.resolveLocalEPUBFile(for: unauthedVol, edition: unauthedEd)

        let snapshot = captured.snapshot

        try #require(snapshot.count == 4)
        #expect(snapshot[0].path == "/opds/v2/catalog")
        #expect(snapshot[0].shouldHandleCookies == true)
        #expect(snapshot[1].path == "/opds/v2/catalog")
        #expect(snapshot[1].shouldHandleCookies == true)
        #expect(snapshot[2].path == "/books/authed.epub")
        #expect(snapshot[2].shouldHandleCookies == true)
        #expect(snapshot[2].cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(snapshot[3].path == "/books/unauthed.epub")
        #expect(snapshot[3].shouldHandleCookies == true)
        #expect(snapshot[3].cachePolicy == .reloadIgnoringLocalCacheData)
    }

    @Test("saveSource and deleteSource invalidate previous credential-scoped ephemeral sessions")
    @MainActor
    func testSaveAndDeleteSourceInvalidateCredentialSessionPool() async throws {
        let db = try DatabaseManager.inMemory()
        let creds = InMemoryCredentialProvider()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, credentials: creds, userDefaults: defaults)
        let initialCreds = SourceCredentials.basic(username: "alice", password: "old-\(UUID().uuidString)")
        let updatedCreds = SourceCredentials.basic(username: "alice", password: "new-\(UUID().uuidString)")
        let komgaURL = URL(string: "https://komga.example/opds/v2/catalog")!
        let initialAuth = SourceAuthorization(
            headerValue: initialCreds.authorizationHeaderValue,
            sourceURL: komgaURL
        )
        let updatedAuth = SourceAuthorization(
            headerValue: updatedCreds.authorizationHeaderValue,
            sourceURL: komgaURL
        )
        defer {
            AuthenticatedSessionPool.shared.invalidate(authHeader: initialAuth)
            AuthenticatedSessionPool.shared.invalidate(authHeader: updatedAuth)
        }

        let source = try await env.saveSource(
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://komga.example/opds/v2/catalog")!,
            sourceCredentials: initialCreds
        )
        let sessionBeforeEdit = AuthenticatedSessionPool.shared.session(for: initialAuth)

        // Updating credentials invalidates the old credential session.
        let edited = try await env.saveSource(
            existingID: source.id,
            kind: .opds,
            name: "Komga",
            baseURL: source.baseURL,
            sourceCredentials: updatedCreds,
            replaceCredentials: true
        )
        let sessionAfterEdit = AuthenticatedSessionPool.shared.session(for: initialAuth)
        #expect(sessionAfterEdit !== sessionBeforeEdit)

        // Deleting the source invalidates its current credential session.
        let updatedSessionBeforeDelete = AuthenticatedSessionPool.shared.session(for: updatedAuth)
        try env.deleteSource(edited)
        let updatedSessionAfterDelete = AuthenticatedSessionPool.shared.session(for: updatedAuth)
        #expect(updatedSessionAfterDelete !== updatedSessionBeforeDelete)
    }

    @Test("Unauthenticated OPDS and Taiyaku sources keep cookies in authHeader and download authHeaderProvider")
    @MainActor
    func testUnauthenticatedRemoteSourcesKeepCookies() async throws {
        let db = try DatabaseManager.inMemory()
        let creds = InMemoryCredentialProvider()
        let suiteName = "taiyaku.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, credentials: creds, userDefaults: defaults)
        let opdsURL = URL(string: "https://opds.example/catalog")!
        let taiyakuURL = URL(string: "https://taiyaku.example")!

        let opdsSource = try await env.saveSource(
            kind: .opds,
            name: "Public OPDS",
            baseURL: opdsURL,
            sourceCredentials: nil
        )
        let taiyakuSource = try await env.saveSource(
            kind: .taiyaku,
            name: "Public Taiyaku",
            baseURL: taiyakuURL,
            sourceCredentials: nil
        )
        let localSource = try await env.saveSource(
            kind: .local,
            name: "Local",
            baseURL: nil,
            sourceCredentials: nil
        )

        let opdsAuth = try #require(env.authHeader(for: opdsSource))
        #expect(opdsAuth.headerValue == nil)
        #expect(opdsAuth.keepsCookies == true)
        #expect(AuthenticatedSessionPool.authFingerprint(for: opdsAuth) != "none")

        let taiyakuAuth = try #require(env.authHeader(for: taiyakuSource))
        #expect(taiyakuAuth.headerValue == nil)
        #expect(taiyakuAuth.keepsCookies == true)

        #expect(env.authHeader(for: localSource) == nil)
    }
}

private final class RecordingCredentialProvider: CredentialProvider, @unchecked Sendable {
    private struct TransientReadError: Error {}

    private let lock = NSLock()
    private var storage: [String: SourceCredentials] = [:]
    private var _savedEntries: [(String, SourceCredentials)] = []
    private var _readCount: Int = 0
    private var _failReads: Bool = false

    var savedEntries: [(String, SourceCredentials)] {
        lock.withLock { _savedEntries }
    }

    var readCount: Int {
        lock.withLock { _readCount }
    }

    func resetReadCount() {
        lock.withLock { _readCount = 0 }
    }

    func setFailReads(_ shouldFail: Bool) {
        lock.withLock { _failReads = shouldFail }
    }

    func credentials(for authRef: String) throws -> SourceCredentials? {
        try lock.withLock {
            _readCount += 1
            if _failReads {
                throw TransientReadError()
            }
            return storage[authRef]
        }
    }

    func saveCredentials(_ credentials: SourceCredentials, for authRef: String) throws {
        lock.withLock {
            storage[authRef] = credentials
            _savedEntries.append((authRef, credentials))
        }
    }

    func deleteCredentials(for authRef: String) throws {
        lock.withLock {
            _ = storage.removeValue(forKey: authRef)
        }
    }
}

final class AppUITestBox<Value>: @unchecked Sendable {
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

    func modify(_ body: (inout Value) -> Void) {
        lock.withLock { body(&value) }
    }
}

final class AppUITestURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static nonisolated(unsafe) var handlers: [String: Handler] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler }
    }

    static func unregister(host: String) {
        lock.withLock { _ = handlers.removeValue(forKey: host) }
    }

    static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.lock.withLock({ Self.handlers[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let request = self.request
        DispatchQueue.global().async { [self] in
            do {
                let (response, data) = try handler(request)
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

@MainActor
private final class FakeAppIconController: AppIconControlling {
    var supportsAlternateIcons: Bool
    var currentAlternateIconName: String?
    var requestedIconNames: [String?] = []
    var errorToThrow: (any Error)?

    init(supportsAlternateIcons: Bool = true, currentAlternateIconName: String? = nil) {
        self.supportsAlternateIcons = supportsAlternateIcons
        self.currentAlternateIconName = currentAlternateIconName
    }

    func setAlternateIconName(_ iconName: String?) async throws {
        requestedIconNames.append(iconName)
        if let errorToThrow {
            throw errorToThrow
        }
        currentAlternateIconName = iconName
    }
}

private struct FakeAppIconError: LocalizedError {
    var errorDescription: String? { "Icon change failed" }
}

@MainActor
private final class SuspendingAppIconController: AppIconControlling {
    var supportsAlternateIcons = true
    var currentAlternateIconName: String?
    var requestedIconNames: [String?] = []
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var continuation: CheckedContinuation<Void, Never>?

    func setAlternateIconName(_ iconName: String?) async throws {
        requestedIconNames.append(iconName)
        started = true
        startWaiter?.resume()
        startWaiter = nil
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
        currentAlternateIconName = iconName
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { waiter in
            self.startWaiter = waiter
        }
    }

    func resumePending() {
        continuation?.resume()
        continuation = nil
    }
}

@Suite("AppIconPicker")
struct AppIconPickerTests {
    @Test("Maps alternate icon names to curated options with safe default fallback")
    func mapsAlternateIconNames() {
        #expect(AppIconOption.from(alternateIconName: nil) == .shubun)
        #expect(AppIconOption.from(alternateIconName: "AppIconShubunLight") == .shubunLight)
        #expect(AppIconOption.from(alternateIconName: "AppIconShubunDark") == .shubunDark)
        #expect(AppIconOption.from(alternateIconName: "AppIconHakubun") == .hakubun)
        #expect(AppIconOption.from(alternateIconName: "AppIconHakubunLight") == .hakubunLight)
        #expect(AppIconOption.from(alternateIconName: "AppIconHakubunDark") == .hakubunDark)
        #expect(AppIconOption.from(alternateIconName: "AppIconShuhaku") == .shuhaku)
        #expect(AppIconOption.from(alternateIconName: "AppIconShuhakuLight") == .shuhakuLight)
        #expect(AppIconOption.from(alternateIconName: "AppIconShuhakuDark") == .shuhakuDark)
        #expect(AppIconOption.from(alternateIconName: "AppIconBookplate") == .bookplate)
        #expect(AppIconOption.from(alternateIconName: "AppIconBookplateLight") == .bookplateLight)
        #expect(AppIconOption.from(alternateIconName: "AppIconBookplateDark") == .bookplateDark)
        #expect(AppIconOption.from(alternateIconName: "UnknownIcon") == .shubun)

        let groupedOptions = AppIconStyle.allCases.flatMap(\.options)
        #expect(groupedOptions == AppIconOption.allCases)
        #expect(AppIconOption.allCases.count == AppIconStyle.allCases.count * AppIconAppearance.allCases.count)

        let uniqueNames = Set(AppIconOption.allCases.compactMap(\.alternateIconName))
        #expect(uniqueNames.count == AppIconOption.allCases.count - 1)

        for style in AppIconStyle.allCases {
            #expect(!style.displayName.isEmpty)
            #expect(!style.styleDescription.isEmpty)
            for appearance in AppIconAppearance.allCases {
                let option = AppIconOption.option(style: style, appearance: appearance)
                #expect(option.style == style)
                #expect(option.appearance == appearance)
                #expect(AppIconOption.from(alternateIconName: option.alternateIconName) == option)
                #expect(option.previewImageName == "AppIconPreview-\(option.rawValue)")
                #expect(!option.displayName.isEmpty)
                #expect(!option.subtitle.isEmpty)
            }
        }
    }

    @Test("Selecting an alternate icon updates selection and skips redundant requests")
    @MainActor
    func selectsAlternateAndPrimaryIcons() async {
        let controller = FakeAppIconController()
        let model = AppIconPickerModel(controller: controller)
        #expect(model.selectedIcon == .shubun)

        await model.select(.shubun)
        #expect(controller.requestedIconNames.isEmpty)

        await model.select(.hakubun)
        #expect(model.selectedIcon == .hakubun)
        #expect(controller.requestedIconNames == ["AppIconHakubun"])
        #expect(model.errorMessage == nil)

        await model.select(.shubun)
        #expect(model.selectedIcon == .shubun)
        #expect(controller.requestedIconNames == ["AppIconHakubun", nil])
    }

    @Test("Failed icon switch preserves active icon and clears error on next success")
    @MainActor
    func handlesSwitchError() async {
        let controller = FakeAppIconController(currentAlternateIconName: "AppIconShuhaku")
        controller.errorToThrow = FakeAppIconError()
        let model = AppIconPickerModel(controller: controller)
        #expect(model.selectedIcon == .shuhaku)

        await model.select(.bookplate)
        #expect(model.selectedIcon == .shuhaku)
        #expect(model.isUpdating == false)
        #expect(model.errorMessage == "Icon change failed")

        // Subsequent successful switch clears errorMessage.
        controller.errorToThrow = nil
        await model.select(.bookplateDark)
        #expect(model.selectedIcon == .bookplateDark)
        #expect(model.isUpdating == false)
        #expect(model.errorMessage == nil)
    }

    @Test("Concurrent select calls while an icon change is in flight are ignored")
    @MainActor
    func dropsReentrantSelectWhileUpdating() async {
        let controller = SuspendingAppIconController()
        let model = AppIconPickerModel(controller: controller)

        let first = Task { await model.select(.hakubunLight) }
        await controller.waitUntilStarted()
        #expect(model.isUpdating == true)

        await model.select(.bookplate)
        #expect(controller.requestedIconNames == ["AppIconHakubunLight"])

        controller.resumePending()
        await first.value
        #expect(model.isUpdating == false)
        #expect(model.selectedIcon == .hakubunLight)
    }

    @Test("No-ops when device does not support alternate icons and refreshes external changes")
    @MainActor
    func unsupportedAndRefresh() async {
        let controller = FakeAppIconController(supportsAlternateIcons: false)
        let model = AppIconPickerModel(controller: controller)

        await model.select(.bookplate)
        #expect(controller.requestedIconNames.isEmpty)
        #expect(model.selectedIcon == .shubun)

        controller.currentAlternateIconName = "AppIconBookplate"
        model.refresh()
        #expect(model.selectedIcon == .bookplate)
    }
}

private final class CancellableEPUBURLProtocol: URLProtocol, @unchecked Sendable {
    private final class ActiveTransfer: @unchecked Sendable {
        weak var proto: CancellableEPUBURLProtocol?
        let url: URL
        var isCancelled = false
        var isCompleted = false

        init(proto: CancellableEPUBURLProtocol, url: URL) {
            self.proto = proto
            self.url = url
        }
    }

    private final class HostState: @unchecked Sendable {
        var requestCount = 0
        var stopCount = 0
        var activeTransfers: [ActiveTransfer] = []
        let startStream: AsyncStream<Void>
        let startCont: AsyncStream<Void>.Continuation
        let stopStream: AsyncStream<Void>
        let stopCont: AsyncStream<Void>.Continuation

        init() {
            let (sStream, sCont) = AsyncStream<Void>.makeStream()
            let (tStream, tCont) = AsyncStream<Void>.makeStream()
            self.startStream = sStream
            self.startCont = sCont
            self.stopStream = tStream
            self.stopCont = tCont
        }
    }

    private static let lock = NSLock()
    private static nonisolated(unsafe) var states: [String: HostState] = [:]

    private var currentHost: String?
    private var activeTransfer: ActiveTransfer?

    static func register(host: String) {
        lock.withLock {
            states[host] = HostState()
        }
    }

    static func unregister(host: String) {
        let removed = lock.withLock { states.removeValue(forKey: host) }
        removed?.startCont.finish()
        removed?.stopCont.finish()
    }

    static func startStream(host: String) -> AsyncStream<Void> {
        lock.withLock { states[host]?.startStream } ?? AsyncStream { $0.finish() }
    }

    static func stopStream(host: String) -> AsyncStream<Void> {
        lock.withLock { states[host]?.stopStream } ?? AsyncStream { $0.finish() }
    }

    static func requestCount(host: String) -> Int {
        lock.withLock { states[host]?.requestCount ?? 0 }
    }

    static func stopCount(host: String) -> Int {
        lock.withLock { states[host]?.stopCount ?? 0 }
    }

    static func completeNext(host: String, data: Data) {
        let transfer: ActiveTransfer? = lock.withLock {
            guard let state = states[host], !state.activeTransfers.isEmpty else { return nil }
            let next = state.activeTransfers.removeFirst()
            next.isCompleted = true
            return next
        }
        guard let transfer, !transfer.isCancelled, let proto = transfer.proto else { return }
        DispatchQueue.global().async {
            guard !transfer.isCancelled else { return }
            let response = HTTPURLResponse(
                url: transfer.url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/epub+zip"]
            )!
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            proto.client?.urlProtocol(proto, didLoad: data)
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let transfer = ActiveTransfer(proto: self, url: url)
        self.currentHost = host
        self.activeTransfer = transfer
        let cont: AsyncStream<Void>.Continuation? = Self.lock.withLock {
            guard let state = Self.states[host] else { return nil }
            state.requestCount += 1
            state.activeTransfers.append(transfer)
            return state.startCont
        }
        cont?.yield()
    }

    override func stopLoading() {
        guard let host = currentHost, let transfer = activeTransfer else { return }
        let cont: AsyncStream<Void>.Continuation? = Self.lock.withLock {
            guard !transfer.isCompleted else { return nil }
            transfer.isCancelled = true
            guard let state = Self.states[host] else { return nil }
            state.activeTransfers.removeAll { $0 === transfer }
            state.stopCount += 1
            return state.stopCont
        }
        cont?.yield()
    }
}
