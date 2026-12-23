import CoreModels
import Foundation
import os
import ReaderEngine
import Storage
import TaiyakuAPI
import Testing
@testable import AppUI

private final class CompareStubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Response {
        let result: Result<(statusCode: Int, body: Data), Error>
    }

    private static let handlers = OSAllocatedUnfairLock<[String: @Sendable (URLRequest) -> Response]>(
        initialState: [:]
    )

    static func register(host: String, handler: @escaping @Sendable (URLRequest) -> Response) {
        handlers.withLock { $0[host] = handler }
    }

    static func unregister(host: String) {
        handlers.withLock { _ = $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.handlers.withLock({ $0[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let response = handler(request)
        switch response.result {
        case .success(let (statusCode, body)):
            let http = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
@Suite("MangaCompareSessionTests")
struct MangaCompareSessionTests {
    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CompareStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeWorkDetail(title: String = "Yotsuba 01") -> TaiyakuWorkDetail {
        let jp = TaiyakuSidecarEdition(
            label: "Japanese",
            members: [TaiyakuMember(path: "jp.cbz", sha256: "sha-jp", pages: 12)],
            spreads: [4]
        )
        let en = TaiyakuSidecarEdition(
            label: "English",
            members: [TaiyakuMember(path: "en.cbz", sha256: "sha-en", pages: 14)],
            spreads: []
        )
        let fr = TaiyakuSidecarEdition(
            label: "French",
            members: [TaiyakuMember(path: "fr.cbz", sha256: "sha-fr", pages: 13)],
            spreads: []
        )
        let alignment = TaiyakuAlignment(
            from: "jp",
            to: "en",
            runs: [
                TaiyakuRunEntry(a: "0-3", b: "0-3"),
                TaiyakuRunEntry(a: "4-11", b: "5-12"),
            ]
        )
        return TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: title, reading: .rtl),
            editions: ["jp": jp, "en": en, "fr": fr],
            hub: "jp",
            alignments: [alignment]
        )
    }

    private func seedThreeEditionVolume(
        in env: AppEnvironment,
        source: Source,
        slug: String = "yotsuba-01"
    ) throws -> (Volume, [Edition]) {
        try env.catalogStore.upsertSources([source])
        let volumeID = "\(source.id):work:\(slug)"
        let seriesID = "\(source.id):series:yotsuba"
        let editions = [
            Edition(
                id: "\(volumeID):jp",
                key: "jp",
                label: "Japanese",
                pageCount: 12,
                isDefault: true,
                mediaKind: .comic,
                volumeID: volumeID
            ),
            Edition(
                id: "\(volumeID):en",
                key: "en",
                label: "English",
                pageCount: 14,
                isDefault: false,
                mediaKind: .comic,
                volumeID: volumeID
            ),
            Edition(
                id: "\(volumeID):fr",
                key: "fr",
                label: "French",
                pageCount: 13,
                isDefault: false,
                mediaKind: .comic,
                volumeID: volumeID
            ),
        ]
        let volume = Volume(
            id: volumeID,
            sourceID: source.id,
            seriesID: seriesID,
            title: "Yotsuba 01",
            mediaKind: .comic,
            editions: editions
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: seriesID, sourceID: source.id, title: "Yotsuba")],
            volumes: [volume],
            editions: editions
        )
        env.reloadFromStore()
        return (volume, editions)
    }

    @Test func workDetailPersistsOnlineAndHydratesOfflineAfterCacheColdStart() async throws {
        let host = "compare-offline-\(UUID().uuidString.lowercased()).test"
        let offline = OSAllocatedUnfairLock(initialState: false)
        let detail = makeWorkDetail()
        let encodedDetail = try JSONEncoder().encode(detail)

        CompareStubURLProtocol.register(host: host) { request in
            if offline.withLock({ $0 }) {
                return .init(result: .failure(URLError(.notConnectedToInternet)))
            }
            if request.url?.path.hasSuffix("/progress") == true {
                return .init(result: .success((200, Data(#"{"positions":[]}"#.utf8))))
            }
            return .init(result: .success((200, encodedDetail)))
        }
        defer { CompareStubURLProtocol.unregister(host: host) }

        let tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("compare-session-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempDB) }

        let source = Source(
            id: "tyk-cmp-1",
            kind: .taiyaku,
            name: "Taiyaku",
            baseURL: URL(string: "https://\(host)")!
        )

        // First session fetches online via fetchTaiyakuWorkDetailThrowing.
        let db1 = try DatabaseManager.onDisk(url: tempDB)
        let defaults1 = EphemeralUserDefaults(prefix: "compare.offline.1")
        let env1 = AppEnvironment(
            database: db1,
            userDefaults: defaults1.defaults,
            urlSession: makeSession()
        )
        let (volume, editions) = try seedThreeEditionVolume(in: env1, source: source)
        let fetched = try await env1.fetchTaiyakuWorkDetailThrowing(for: volume)
        #expect(fetched == detail)
        #expect(try env1.progressStore.fetchWorkDetailJSON(volumeID: volume.id) != nil)

        // Cold-start second environment against the same DB while offline.
        offline.withLock { $0 = true }
        let db2 = try DatabaseManager.onDisk(url: tempDB)
        let defaults2 = EphemeralUserDefaults(prefix: "compare.offline.2")
        let env2 = AppEnvironment(
            database: db2,
            userDefaults: defaults2.defaults,
            urlSession: makeSession()
        )
        let session = env2.makeReaderSession(volume: volume)
        #expect(session.workDetail == detail)
        #expect(session.workDetail?.alignments == detail.alignments)

        let prep = try await env2.prepareTaiyakuReader(for: volume, currentEditions: editions)
        #expect(prep.detail == detail)
        #expect(prep.detail?.alignments == detail.alignments)

        // Also verify prepareTaiyakuReader online persists updates into SQLite.
        let updated = TaiyakuWorkDetail(
            work: detail.work,
            editions: detail.editions,
            hub: detail.hub,
            alignments: [
                TaiyakuAlignment(
                    from: "jp",
                    to: "fr",
                    runs: [TaiyakuRunEntry(a: "0-11", b: "1-12")]
                ),
            ]
        )
        let updatedData = try JSONEncoder().encode(updated)
        CompareStubURLProtocol.register(host: host) { request in
            if request.url?.path.hasSuffix("/progress") == true {
                return .init(result: .success((200, Data(#"{"positions":[]}"#.utf8))))
            }
            return .init(result: .success((200, updatedData)))
        }
        offline.withLock { $0 = false }
        _ = try await env2.prepareTaiyakuReader(for: volume, currentEditions: editions)

        let db3 = try DatabaseManager.onDisk(url: tempDB)
        let defaults3 = EphemeralUserDefaults(prefix: "compare.offline.3")
        let env3 = AppEnvironment(
            database: db3,
            userDefaults: defaults3.defaults,
            urlSession: makeSession()
        )
        #expect(env3.makeReaderSession(volume: volume).workDetail == updated)
    }

    @Test func companionEditionKeyPersistsAcrossColdStartSessions() throws {
        let tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("compare-companion-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempDB) }

        let source = Source(id: "tyk-cmp-2", kind: .taiyaku, name: "Taiyaku")
        let db1 = try DatabaseManager.onDisk(url: tempDB)
        let defaults1 = EphemeralUserDefaults(prefix: "compare.companion.1")
        let env1 = AppEnvironment(database: db1, userDefaults: defaults1.defaults)
        let (volume, _) = try seedThreeEditionVolume(in: env1, source: source)

        #expect(env1.makeReaderSession(volume: volume).initialCompanionEditionKey == nil)
        env1.saveCompanionEditionKey("fr", volumeID: volume.id, sourceID: source.id)

        let db2 = try DatabaseManager.onDisk(url: tempDB)
        let defaults2 = EphemeralUserDefaults(prefix: "compare.companion.2")
        let env2 = AppEnvironment(database: db2, userDefaults: defaults2.defaults)
        let reopened = env2.makeReaderSession(volume: volume)
        #expect(reopened.initialCompanionEditionKey == "fr")
    }

    @Test func sourceURLEditCredentialEditAndDeleteClearPersistedWorkDetailAndCompanionKey() async throws {
        let detailData = try JSONEncoder().encode(makeWorkDetail())

        // 1. URL change clears work detail JSON and companion edition key.
        do {
            let db = try DatabaseManager.inMemory()
            let defaults = EphemeralUserDefaults(prefix: "compare.clear.url")
            let env = AppEnvironment(database: db, userDefaults: defaults.defaults)
            let source = Source(
                id: "tyk-url",
                kind: .taiyaku,
                name: "Primary",
                baseURL: URL(string: "https://one.example.test")!
            )
            let (volume, _) = try seedThreeEditionVolume(in: env, source: source)
            try env.progressStore.saveWorkDetailJSON(detailData, volumeID: volume.id, sourceID: source.id)
            env.saveCompanionEditionKey("fr", volumeID: volume.id, sourceID: source.id)

            try await env.saveSource(
                existingID: source.id,
                kind: .taiyaku,
                name: source.name,
                baseURL: URL(string: "https://two.example.test")!,
                sourceCredentials: nil,
                replaceCredentials: false
            )

            #expect(try env.progressStore.fetchWorkDetailJSON(volumeID: volume.id) == nil)
            #expect(try env.readerLayoutStore.fetchCompanionEditionKey(volumeID: volume.id) == nil)
            #expect(env.makeReaderSession(volume: volume).workDetail == nil)
            #expect(env.makeReaderSession(volume: volume).initialCompanionEditionKey == nil)
        }

        // 2. Credential change clears work detail JSON and companion edition key.
        do {
            let db = try DatabaseManager.inMemory()
            let defaults = EphemeralUserDefaults(prefix: "compare.clear.cred")
            let env = AppEnvironment(database: db, userDefaults: defaults.defaults)
            let baseURL = URL(string: "https://cred.example.test")!
            let source = try await env.saveSource(
                kind: .taiyaku,
                name: "CredSource",
                baseURL: baseURL,
                sourceCredentials: .apiKey("old-key")
            )
            let (volume, _) = try seedThreeEditionVolume(in: env, source: source)
            env.persistWorkDetail(makeWorkDetail(), volumeID: volume.id, sourceID: source.id)
            env.saveCompanionEditionKey("en", volumeID: volume.id, sourceID: source.id)

            try await env.saveSource(
                existingID: source.id,
                kind: .taiyaku,
                name: source.name,
                baseURL: baseURL,
                sourceCredentials: .apiKey("new-key"),
                replaceCredentials: true
            )

            #expect(try env.progressStore.fetchWorkDetailJSON(volumeID: volume.id) == nil)
            #expect(try env.readerLayoutStore.fetchCompanionEditionKey(volumeID: volume.id) == nil)
            #expect(env.makeReaderSession(volume: volume).workDetail == nil)
            #expect(env.makeReaderSession(volume: volume).initialCompanionEditionKey == nil)
        }

        // 3. Delete source clears work detail JSON and companion edition key.
        do {
            let db = try DatabaseManager.inMemory()
            let defaults = EphemeralUserDefaults(prefix: "compare.clear.del")
            let env = AppEnvironment(database: db, userDefaults: defaults.defaults)
            let source = Source(
                id: "tyk-del",
                kind: .taiyaku,
                name: "ToDelete",
                baseURL: URL(string: "https://del.example.test")!
            )
            let (volume, _) = try seedThreeEditionVolume(in: env, source: source)
            env.persistWorkDetail(makeWorkDetail(), volumeID: volume.id, sourceID: source.id)
            env.saveCompanionEditionKey("fr", volumeID: volume.id, sourceID: source.id)

            try env.deleteSource(source)

            #expect(try env.progressStore.fetchWorkDetailJSON(volumeID: volume.id) == nil)
            #expect(try env.readerLayoutStore.fetchCompanionEditionKey(volumeID: volume.id) == nil)
        }
    }

    @Test func preferencesIsolationAndSingleEditionOpenPreserveComparePreference() throws {
        let base = ReaderPreferences(readingDirection: .ltr, layoutMode: .compare, instantPageTurns: false)
        let isolated = MangaReaderPreferencesIsolation.applying(
            to: base,
            layoutMode: .compare,
            instantPageTurns: true
        )
        #expect(isolated.layoutMode == .compare)
        #expect(isolated.readingDirection == .ltr)
        #expect(isolated.instantPageTurns == true)

        let db = try DatabaseManager.inMemory()
        let defaults = EphemeralUserDefaults(prefix: "compare.prefs")
        let env = AppEnvironment(database: db, userDefaults: defaults.defaults)
        env.preferences = base

        let source = Source(id: "local-1", kind: .local, name: "Local")
        try env.catalogStore.upsertSources([source])
        let edition = Edition(
            id: "local-1:vol:solo:default",
            key: "default",
            label: "CBZ",
            pageCount: 10,
            isDefault: true,
            mediaKind: .comic,
            volumeID: "local-1:vol:solo"
        )
        let volume = Volume(
            id: "local-1:vol:solo",
            sourceID: source.id,
            seriesID: "local-1:series:solo",
            title: "Solo Volume",
            mediaKind: .comic,
            editions: [edition]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "local-1:series:solo", sourceID: source.id, title: "Solo")],
            volumes: [volume],
            editions: [edition]
        )

        env.openReader(volume: volume)
        #expect(env.preferences.layoutMode == .compare)
        #expect(env.preferences.readingDirection == .ltr)
        #expect(env.activeReaderSession?.editions.count == 1)
    }

    @Test func aReaderMeasuresPagesOnlyWhilePageMatchingIsOn() throws {
        let db = try DatabaseManager.inMemory()
        let defaults = EphemeralUserDefaults(prefix: "compare.matching")
        let env = AppEnvironment(database: db, userDefaults: defaults.defaults)
        #expect(env.readerPageMeasurer === env.pageMeasurer)

        env.preferences.pageMatching = false
        #expect(env.readerPageMeasurer == nil)
        let relaunched = AppEnvironment(database: db, userDefaults: defaults.defaults)
        #expect(relaunched.readerPageMeasurer == nil)

        env.preferences.pageMatching = true
        #expect(env.readerPageMeasurer === env.pageMeasurer)
    }

    /// The store drops the pair of files used longest ago, which must not be the one the reader is at.
    @Test func thePairOfFilesTheReaderIsAtEndsAsTheLastUsed() async throws {
        let db = try DatabaseManager.inMemory()
        let store = PageMatchStore(database: db)
        let (own, older, newer) = (PageMatchFiles("aa", "bb"), PageMatchFiles("aa", "cc"), PageMatchFiles("aa", "dd"))
        for files in [own, older, newer] {
            try store.save(
                .blank(aspectA: 0.7, aspectB: 0.7),
                for: PageMatchPair(a: PageRef(sha256: files.low, page: 0), b: PageRef(sha256: files.high, page: 0))
            )
        }
        let defaults = EphemeralUserDefaults(prefix: "compare.used")
        let cache = AppEnvironment(database: db, userDefaults: defaults.defaults).pageMeasurer.cache
        let volume: Set<String> = ["aa", "bb", "cc", "dd"]
        await cache.load(among: volume, first: own)
        #expect(try store.filePairs(among: volume) == [own, newer, older])

        // Opened again at a page of another pair, when all of them are in memory.
        await cache.load(among: volume, first: older)
        #expect(try store.filePairs(among: volume) == [older, own, newer])
    }

    @Test func layoutModeMenuMetadataAndCompareAvailabilityGating() {
        #expect(MangaReaderLayoutMenu.layoutModeTitle(.compare) == "Compare Editions")
        #expect(MangaReaderLayoutMenu.layoutModeIcon(.compare) == "rectangle.split.2x1")
        #expect(MangaReaderLayoutMenu.availableLayoutModes(isCompareAvailable: true).contains(.compare))
        #expect(!MangaReaderLayoutMenu.availableLayoutModes(isCompareAvailable: false).contains(.compare))
        #expect(
            MangaReaderLayoutMenu.availableLayoutModes(isCompareAvailable: false)
                == [.single, .doubleSpread, .vertical]
        )
    }
}
