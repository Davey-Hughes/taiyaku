import Foundation
import Testing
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
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            database: db,
            localStorageDirectory: storageDir,
            userDefaults: defaults
        )

        let imported = try await env.importLocalCBZFiles([cbz1, cbz2])
        #expect(imported == 2)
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        #expect(transport.startedRequests[0].authHeader == SourceCredentials.apiKey("tyk_test_secret").authorizationHeaderValue)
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let authA = SourceCredentials.apiKey("tyk_secret_alpha").authorizationHeaderValue
        let authB = SourceCredentials.apiKey("tyk_secret_beta").authorizationHeaderValue

        let idNone = CoverImageCacheKey.taskIdentifier(url: url, authHeader: nil)
        let idA = CoverImageCacheKey.taskIdentifier(url: url, authHeader: authA)
        let idB = CoverImageCacheKey.taskIdentifier(url: url, authHeader: authB)

        #expect(idNone != idA)
        #expect(idA != idB)
        #expect(!idA.contains("tyk_secret_alpha"))
        #expect(!idA.contains(authA))

        let keyA = CoverImageCacheKey.cacheKey(url: url, authHeader: authA)
        let keyB = CoverImageCacheKey.cacheKey(url: url, authHeader: authB)
        #expect(keyA != nil)
        #expect(keyA != keyB)
        #expect(CoverImageCacheKey.cacheKey(url: nil, authHeader: authA) == nil)
    }

    @Test("CoverImageRequestBuilder bypasses URLCache and attaches Authorization header only when non-empty")
    func testCoverImageRequestBuilderBypassesURLCacheAndSetsAuthHeader() {
        let url = URL(string: "https://taiyaku.example.com/api/cover/42")!
        let auth = SourceCredentials.apiKey("tyk_cover_secret").authorizationHeaderValue

        let authed = CoverImageRequestBuilder.makeRequest(url: url, authHeader: auth)
        #expect(authed.url == url)
        #expect(authed.httpMethod == "GET")
        #expect(authed.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(authed.value(forHTTPHeaderField: "Authorization") == auth)

        let unauthed = CoverImageRequestBuilder.makeRequest(url: url, authHeader: nil)
        #expect(unauthed.httpMethod == "GET")
        #expect(unauthed.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(unauthed.value(forHTTPHeaderField: "Authorization") == nil)

        let emptyAuth = CoverImageRequestBuilder.makeRequest(url: url, authHeader: "")
        #expect(emptyAuth.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(emptyAuth.value(forHTTPHeaderField: "Authorization") == nil)

        #expect(CoverImageRequestBuilder.session.configuration.urlCache == nil)
        #expect(CoverImageRequestBuilder.session.configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let opdsSource = Source(id: "opds-1", kind: .opds, name: "Komga", baseURL: URL(string: "https://\(host)/opds")!)
        try env.catalogStore.upsertSources([opdsSource])

        // Mark b1 completed BEFORE refreshing OPDS; refresh should set volumeCount=2, unreadCount=1 (not 0!).
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: "opds-1:vol:b1", editionKey: "default", pageIndex: 10, totalPages: 10, isCompleted: true),
            needsSync: false
        )
        try await env.refreshSource(opdsSource)
        #expect(env.series.count == 1)
        #expect(env.series[0].volumeCount == 2)
        #expect(env.series[0].unreadCount == 1)

        // Second refresh where b2 was deleted on server prunes b2 locally.
        feedBody.set(opdsFeedV2)
        try await env.refreshSource(opdsSource)
        let remainingVols = try env.catalogStore.fetchVolumes(seriesID: env.series[0].id, includeEPUB: false)
        #expect(remainingVols.map(\.id) == ["opds-1:vol:b1"])

        // Offline initial sync failure surfaces on lastErrorMessage via refreshSourceReportingError.
        shouldFail.set(true)
        await env.refreshSourceReportingError(opdsSource)
        #expect(env.lastErrorMessage?.contains("Komga") == true)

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

    private func makeMinimalCBZ(at url: URL) throws {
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
        try archive.addEntry(
            with: "001.png",
            type: .file,
            uncompressedSize: Int64(pngBytes.count),
            provider: { position, size in
                pngBytes.subdata(in: Int(position)..<Int(position) + size)
            }
        )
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
            slowStartedCont.yield()
            _ = allowSlowFinish.wait(timeout: .now() + 5)
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                emptyCatalogJSON
            )
        }
        AppUITestURLProtocol.register(host: hostFast) { request in
            let url = try #require(request.url)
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
        let defaults = UserDefaults(suiteName: suiteName)!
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

    @Test("Taiyaku testConnection reports comic series count and hidden EPUB series count")
    @MainActor
    func testTaiyakuTestConnectionReportsComicAndHiddenEPUBCounts() async throws {
        let host = "taiyaku-conn-\(UUID().uuidString.lowercased()).local"
        let includeEPUB = AppUITestBox(true)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/library/series" {
                let seriesArray: String
                if includeEPUB.get() {
                    seriesArray = """
                    [
                      { "id": 1, "title": "Manga Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 },
                      { "id": 2, "title": "Light Novel Series", "works": 1, "editions": 1, "aligned": 0, "added": 101, "unread": 1 },
                      { "id": 3, "title": "Mixed Series", "works": 2, "editions": 2, "aligned": 0, "added": 102, "unread": 2 }
                    ]
                    """
                } else {
                    seriesArray = """
                    [
                      { "id": 1, "title": "Manga Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 },
                      { "id": 3, "title": "Mixed Series", "works": 1, "editions": 1, "aligned": 0, "added": 102, "unread": 1 }
                    ]
                    """
                }
                let json = """
                { "series": \(seriesArray), "unfiled": [] }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            if url.path == "/api/library/series/1" {
                let json = """
                {
                  "series": { "id": 1, "title": "Manga Series", "works": 1, "editions": 1, "aligned": 0, "added": 100, "unread": 1 },
                  "works": [
                    {
                      "id": 10, "slug": "manga-1", "title": "Manga 1", "volume": 1,
                      "aligned": false, "pages": 20, "opens": "raw", "unread": true,
                      "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 20, "missing": 0 }]
                    }
                  ]
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            if url.path == "/api/library/series/2" {
                let json = """
                {
                  "series": { "id": 2, "title": "Light Novel Series", "works": 1, "editions": 1, "aligned": 0, "added": 101, "unread": 1 },
                  "works": [
                    {
                      "id": 20, "slug": "novel-1", "title": "Novel 1", "volume": 1,
                      "aligned": false, "pages": 300, "opens": "epub", "unread": true,
                      "editions": [{ "key": "epub", "label": "EPUB", "members": 1, "pages": 300, "missing": 0, "book": true }]
                    }
                  ]
                }
                """
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(json.utf8)
                )
            }
            if url.path == "/api/library/series/3" {
                let worksJSON: String
                if includeEPUB.get() {
                    worksJSON = """
                    [
                      {
                        "id": 30, "slug": "mixed-manga", "title": "Mixed Comic", "volume": 1,
                        "aligned": false, "pages": 25, "opens": "raw", "unread": true,
                        "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 25, "missing": 0 }]
                      },
                      {
                        "id": 31, "slug": "mixed-novel", "title": "Mixed Novel", "volume": 2,
                        "aligned": false, "pages": 150, "opens": "epub", "unread": true,
                        "editions": [{ "key": "epub", "label": "EPUB", "members": 1, "pages": 150, "missing": 0, "book": true }]
                      }
                    ]
                    """
                } else {
                    worksJSON = """
                    [
                      {
                        "id": 30, "slug": "mixed-manga", "title": "Mixed Comic", "volume": 1,
                        "aligned": false, "pages": 25, "opens": "raw", "unread": true,
                        "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 25, "missing": 0 }]
                      }
                    ]
                    """
                }
                let json = """
                {
                  "series": { "id": 3, "title": "Mixed Series", "works": 2, "editions": 2, "aligned": 0, "added": 102, "unread": 2 },
                  "works": \(worksJSON)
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
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(database: db, userDefaults: defaults, urlSession: session)
        let baseURL = URL(string: "https://\(host)")!

        // Mixed catalog: 2 comic series (series 1 + mixed series 3) and 1 EPUB-only series (series 2).
        let mixedSummary = try await env.testConnection(kind: .taiyaku, baseURL: baseURL, sourceCredentials: nil)
        #expect(mixedSummary == "Connected • 2 comic series (1 EPUB hidden in v1)")

        // Comic-only catalog: 2 comic series, 0 EPUB-only series.
        includeEPUB.set(false)
        let comicOnlySummary = try await env.testConnection(kind: .taiyaku, baseURL: baseURL, sourceCredentials: nil)
        #expect(comicOnlySummary == "Connected • 2 series")
    }

    @Test("preferredCoverURL returns local thumbnail when downloaded and falls back to remote URL otherwise")
    @MainActor
    func testPreferredCoverURLUsesLocalThumbnailWhenDownloaded() throws {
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
        let defaults = UserDefaults(suiteName: suiteName)!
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

        // When the local thumbnail file does not exist, fall back to the remote URL.
        try FileManager.default.removeItem(at: thumbURL)
        #expect(env.preferredCoverURL(for: record, fallback: remoteCover) == remoteCover)
        #expect(env.preferredCoverURL(for: downloadedVol) == remoteCover)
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
        let defaults = UserDefaults(suiteName: suiteName)!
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
    func testAuthHeaderCachesCredentialsAndInvalidatesOnMutation() throws {
        let db = try DatabaseManager.inMemory()
        let creds = RecordingCredentialProvider()
        let env = AppEnvironment(database: db, credentials: creds)

        let source = try env.saveSource(
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://taiyaku.example.com"),
            sourceCredentials: .apiKey("tyk_cached_1")
        )
        creds.resetReadCount()

        let expectedHeader = SourceCredentials.apiKey("tyk_cached_1").authorizationHeaderValue
        for _ in 0..<10 {
            #expect(env.authHeader(for: source.id) == expectedHeader)
        }
        // Only the first lookup after save/reload should touch the underlying credential store.
        #expect(creds.readCount == 1)

        // reloadFromStore() invalidates the cache so the next lookup hits the store once.
        env.reloadFromStore()
        #expect(env.authHeader(for: source.id) == expectedHeader)
        #expect(env.authHeader(for: source.id) == expectedHeader)
        #expect(creds.readCount == 2)

        // Updating credentials invalidates the cache and serves the new value immediately.
        let updatedSource = try env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://taiyaku.example.com"),
            sourceCredentials: .apiKey("tyk_cached_2")
        )
        creds.resetReadCount()
        let updatedHeader = SourceCredentials.apiKey("tyk_cached_2").authorizationHeaderValue
        #expect(env.authHeader(for: updatedSource.id) == updatedHeader)
        #expect(env.authHeader(for: updatedSource.id) == updatedHeader)
        #expect(creds.readCount == 1)

        // Clearing credentials via saveSource(..., sourceCredentials: nil) evicts the cached entry.
        let clearedSource = try env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://taiyaku.example.com"),
            sourceCredentials: nil
        )
        #expect(env.credentials(for: clearedSource) == nil)
        #expect(env.credentials(for: updatedSource) == nil)

        // Re-save with credentials, warm the cache, then deleteSource and verify direct authRef eviction.
        let restoredSource = try env.saveSource(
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
        // Known SHA-256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
        #expect(
            CoverImageCacheKey.authFingerprint(for: "abc")
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        #expect(CoverImageCacheKey.authFingerprint(for: nil) == "none")
        #expect(CoverImageCacheKey.authFingerprint(for: "") == "none")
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

private final class AppUITestBox<Value>: @unchecked Sendable {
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

private final class AppUITestURLProtocol: URLProtocol, @unchecked Sendable {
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
