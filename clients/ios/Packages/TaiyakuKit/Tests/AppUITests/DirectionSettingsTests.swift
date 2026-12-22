import CoreModels
import Foundation
import Storage
import Testing
@testable import AppUI

private final class DirectionSettingsURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: @Sendable (URLRequest) -> (HTTPURLResponse, Data)] = [:]
    nonisolated(unsafe) private static var requestCounts: [String: Int] = [:]

    static func register(host: String, handler: @escaping @Sendable (URLRequest) -> (HTTPURLResponse, Data)) {
        lock.withLock {
            handlers[host] = handler
            requestCounts[host] = 0
        }
    }

    static func unregister(host: String) {
        lock.withLock {
            handlers.removeValue(forKey: host)
            requestCounts.removeValue(forKey: host)
        }
    }

    static func requestCount(for host: String) -> Int {
        lock.withLock { requestCounts[host, default: 0] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let handler = Self.lock.withLock { () -> (@Sendable (URLRequest) -> (HTTPURLResponse, Data))? in
            Self.requestCounts[host, default: 0] += 1
            return Self.handlers[host]
        }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func makeEphemeralSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [DirectionSettingsURLProtocol.self]
    return URLSession(configuration: config)
}

private func jsonResponse(url: URL, status: Int = 200, contentType: String = "application/opds+json", body: String) -> (HTTPURLResponse, Data) {
    let response = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": contentType]
    )!
    return (response, Data(body.utf8))
}

@Suite("DirectionSettingsTests", .serialized)
@MainActor
struct DirectionSettingsTests {
    @Test("DirectionIdentity populates OPDS libraries and preserves them in validatedSavedContext")
    func opdsDirectionContextPopulatesLibrariesAndValidatedSavedContextPreservesThem() async throws {
        let db = try DatabaseManager.inMemory()
        let catalog = CatalogStore(database: db)
        let komga = Source(
            id: "komga-dir",
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://komga.example/opds/v2/catalog")!
        )
        try catalog.upsertSources([komga])

        let comicsLib = CoreModels.OPDSLibrary(
            sourceID: komga.id,
            remoteKey: "0000000COMICS",
            name: "Comics",
            sortOrder: 0
        )
        let series = Series(
            id: "\(komga.id):series:hero-saga",
            sourceID: komga.id,
            title: "Hero Saga",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let volume = Volume(
            id: "\(komga.id):vol:hero-1",
            sourceID: komga.id,
            seriesID: series.id,
            title: "Hero Saga 1",
            volumeNumber: 1,
            mediaKind: .comic
        )
        try await catalog.addCrawled(
            series: [series],
            volumes: [volume],
            sourceID: komga.id,
            isComplete: true,
            libraries: [comicsLib],
            seriesLibraryIDs: [series.id: [comicsLib.id]]
        )

        let identity = DirectionIdentity(catalogStore: catalog)
        let expected = DirectionContext(
            target: .localSeries("hero-saga"),
            libraries: [.localLibrary("0000000COMICS"), .localSource]
        )
        #expect(identity.context(for: series, source: komga) == expected)
        #expect(identity.context(for: volume, source: komga) == expected)

        // Saved OPDS download not present in the catalog retains its .localLibrary entries
        // plus .localSource while stripping foreign remote targets.
        let uncatalogedVol = Volume(
            id: "\(komga.id):vol:offline-only",
            sourceID: komga.id,
            seriesID: "\(komga.id):offline-downloads",
            title: "Offline Comic",
            mediaKind: .comic
        )
        let savedDownloadWithSeries = DownloadRecord(
            sourceID: komga.id,
            volumeID: uncatalogedVol.id,
            editionKey: "default",
            state: .completed(localPath: "/tmp/offline.cbz", byteSize: 64),
            directionContext: DirectionContext(
                target: .localSeries("hero-saga"),
                libraries: [.localLibrary("0000000COMICS"), .library(99)]
            )
        )
        #expect(identity.context(for: uncatalogedVol, source: komga, download: savedDownloadWithSeries) == expected)

        // Even with a nil target, saved .localLibrary memberships remain available for resolution.
        let savedDownloadLibrariesOnly = DownloadRecord(
            sourceID: komga.id,
            volumeID: uncatalogedVol.id,
            editionKey: "default",
            state: .completed(localPath: "/tmp/offline.cbz", byteSize: 64),
            directionContext: DirectionContext(
                target: nil,
                libraries: [.localLibrary("0000000COMICS")]
            )
        )
        #expect(
            identity.context(for: uncatalogedVol, source: komga, download: savedDownloadLibrariesOnly)
                == DirectionContext(target: nil, libraries: [.localLibrary("0000000COMICS"), .localSource])
        )

        // A foreign remote target is stripped to nil for OPDS while preserving valid .localLibrary entries.
        let savedDownloadForeignTarget = DownloadRecord(
            sourceID: komga.id,
            volumeID: uncatalogedVol.id,
            editionKey: "default",
            state: .completed(localPath: "/tmp/offline.cbz", byteSize: 64),
            directionContext: DirectionContext(
                target: .series(42),
                libraries: [.localLibrary("0000000COMICS")]
            )
        )
        #expect(
            identity.context(for: uncatalogedVol, source: komga, download: savedDownloadForeignTarget)
                == DirectionContext(target: nil, libraries: [.localLibrary("0000000COMICS"), .localSource])
        )
    }

    @Test("OPDS per-library direction resolves target -> localLibrary agreement -> localSource -> global with zero network writes")
    func opdsPerLibraryDirectionResolutionFourLevels() async throws {
        let host = "komga-dir-4lvl-\(UUID().uuidString.lowercased()).example"
        DirectionSettingsURLProtocol.register(host: host) { request in
            jsonResponse(url: request.url!, status: 500, body: "{}")
        }
        defer { DirectionSettingsURLProtocol.unregister(host: host) }

        let suiteName = "taiyaku.dir.opds-lib.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let db = try DatabaseManager.inMemory()
        let env = AppEnvironment(
            database: db,
            userDefaults: defaults,
            urlSession: makeEphemeralSession()
        )
        await env.storedPathRewrite?.value
        env.preferences.readingDirection = .rtl

        let komga = Source(
            id: "komga-4lvl",
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://\(host)/opds/v2/catalog")!
        )
        try env.catalogStore.upsertSources([komga])

        let comics = CoreModels.OPDSLibrary(sourceID: komga.id, remoteKey: "0000000COMICS", name: "Comics", sortOrder: 0)
        let manga = CoreModels.OPDSLibrary(sourceID: komga.id, remoteKey: "0MANGA", name: "Manga", sortOrder: 1)
        let zines = CoreModels.OPDSLibrary(sourceID: komga.id, remoteKey: "0ZINES", name: "Zines", sortOrder: 2)

        func makeSeries(_ key: String, title: String) -> (Series, Volume) {
            let series = Series(id: "\(komga.id):series:\(key)", sourceID: komga.id, title: title, volumeCount: 1, unreadCount: 1, updatedAt: Date())
            let volume = Volume(id: "\(komga.id):vol:\(key)-1", sourceID: komga.id, seriesID: series.id, title: "\(title) 1", mediaKind: .comic)
            return (series, volume)
        }
        let (comicsSeries, comicsVol) = makeSeries("batman", title: "Batman")
        let (mangaSeries, mangaVol) = makeSeries("yotsuba", title: "Yotsuba")
        let (zinesSeries, zinesVol) = makeSeries("indie", title: "Indie Zine")
        let (sharedSeries, sharedVol) = makeSeries("crossover", title: "Crossover")

        try await env.catalogStore.addCrawled(
            series: [comicsSeries, mangaSeries, zinesSeries, sharedSeries],
            volumes: [comicsVol, mangaVol, zinesVol, sharedVol],
            sourceID: komga.id,
            isComplete: true,
            libraries: [comics, manga, zines],
            seriesLibraryIDs: [
                comicsSeries.id: [comics.id],
                mangaSeries.id: [manga.id],
                zinesSeries.id: [zines.id],
                sharedSeries.id: [comics.id, manga.id],
            ]
        )
        env.reloadFromStore()

        try env.directionCoordinator.set(.ltr, for: .localLibrary(comics.remoteKey), source: komga)
        try env.directionCoordinator.set(.rtl, for: .localLibrary(manga.remoteKey), source: komga)

        #expect(env.resolveDirection(for: comicsVol, source: komga).choice == DirectionChoice(override: nil, inherited: .ltr))
        #expect(env.resolveDirection(for: mangaVol, source: komga).choice == DirectionChoice(override: nil, inherited: .rtl))
        #expect(env.resolveDirection(for: zinesVol, source: komga).choice == DirectionChoice(override: nil, inherited: .rtl))
        #expect(env.resolveDirection(for: sharedVol, source: komga).choice == DirectionChoice(override: nil, inherited: .rtl))

        // Setting Komga's source default to .ltr flips unconfigured Zines and conflicting Crossover
        // to .ltr while Manga remains .rtl.
        try env.directionCoordinator.set(.ltr, for: .localSource, source: komga)
        #expect(env.resolveDirection(for: zinesVol, source: komga).choice == DirectionChoice(override: nil, inherited: .ltr))
        #expect(env.resolveDirection(for: sharedVol, source: komga).choice == DirectionChoice(override: nil, inherited: .ltr))
        #expect(env.resolveDirection(for: mangaVol, source: komga).choice == DirectionChoice(override: nil, inherited: .rtl))

        // An explicit series override beats the library choice.
        try env.directionCoordinator.set(.rtl, for: .localSeries("batman"), source: komga)
        #expect(env.resolveDirection(for: comicsVol, source: komga).choice == DirectionChoice(override: .rtl, inherited: .ltr))

        #expect(DirectionSettingsURLProtocol.requestCount(for: host) == 0)
    }

    @Test("DirectionSettingsSnapshot exposes libraries for 2+-library OPDS sources, flattens 1-library sources, and updates settingsSummary")
    func directionSettingsSnapshotExposesLibrariesOnlyForMultiLibraryOPDSAndUpdatesSummary() async throws {
        let suiteName = "taiyaku.dir.settings-snap.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let db = try DatabaseManager.inMemory()
        let env = AppEnvironment(database: db, userDefaults: defaults)
        await env.storedPathRewrite?.value
        env.preferences.readingDirection = .rtl

        let komga = Source(id: "komga-snap", kind: .opds, name: "Komga", baseURL: URL(string: "https://komga.example/opds/v2/catalog")!)
        let stump = Source(id: "stump-snap", kind: .opds, name: "Stump", baseURL: URL(string: "https://stump.example/opds/v2/catalog")!)
        let flatOPDS = Source(id: "flat-snap", kind: .opds, name: "Flat OPDS", baseURL: URL(string: "https://flat.example/opds/v2/catalog")!)
        let localSource = Source(id: "local-snap", kind: .local, name: "On Device")
        try env.catalogStore.upsertSources([komga, stump, flatOPDS, localSource])

        let comics = CoreModels.OPDSLibrary(sourceID: komga.id, remoteKey: "comics", name: "Comics", sortOrder: 0)
        let manga = CoreModels.OPDSLibrary(sourceID: komga.id, remoteKey: "manga", name: "Manga", sortOrder: 1)
        let main = CoreModels.OPDSLibrary(sourceID: stump.id, remoteKey: "main", name: "Main", sortOrder: 0)

        try await env.catalogStore.addCrawled(series: [], volumes: [], sourceID: komga.id, isComplete: true, libraries: [manga, comics])
        try await env.catalogStore.addCrawled(series: [], volumes: [], sourceID: stump.id, isComplete: true, libraries: [main])
        env.reloadFromStore()

        #expect(DirectionPresentation.useSourceLabel(inherited: .rtl) == "Use source (RTL)")
        #expect(DirectionPresentation.useSourceLabel(inherited: .ltr) == "Use source (LTR)")

        let initial = DirectionSettingsSnapshot.build(environment: env)
        let komgaItem = try #require(initial.localSources.first(where: { $0.source.id == komga.id }))
        let stumpItem = try #require(initial.localSources.first(where: { $0.source.id == stump.id }))
        let flatItem = try #require(initial.localSources.first(where: { $0.source.id == flatOPDS.id }))
        let localItem = try #require(initial.localSources.first(where: { $0.source.id == localSource.id }))

        #expect(komgaItem.libraries.count == 2)
        #expect(komgaItem.libraries.map(\.library.name) == ["Comics", "Manga"])
        #expect(komgaItem.libraries.allSatisfy { $0.override == nil && $0.inherited == .rtl && $0.useSourceLabel == "Use source (RTL)" })
        #expect(stumpItem.libraries.isEmpty)
        #expect(flatItem.libraries.isEmpty)
        #expect(localItem.libraries.isEmpty)
        #expect(DirectionPresentation.localSourceSummary(komgaItem) == "Right-to-left")
        #expect(DirectionSettingsSnapshot.settingsSummary(environment: env) == "Right-to-left")

        // Source default override updates inherited direction and Use source label on child libraries.
        try env.directionCoordinator.set(.ltr, for: .localSource, source: komga)
        let withSourceOverride = DirectionSettingsSnapshot.build(environment: env)
        let komgaWithSource = try #require(withSourceOverride.localSources.first(where: { $0.source.id == komga.id }))
        #expect(komgaWithSource.libraries.allSatisfy { $0.inherited == .ltr && $0.useSourceLabel == "Use source (LTR)" })
        #expect(DirectionPresentation.localSourceSummary(komgaWithSource) == "Left-to-right")
        #expect(DirectionSettingsSnapshot.settingsSummary(environment: env) == "Custom")

        // Library override alone (without source override) still reports "Custom" and counts overrides.
        try env.directionCoordinator.set(nil, for: .localSource, source: komga)
        try env.directionCoordinator.set(.ltr, for: .localLibrary(comics.remoteKey), source: komga)
        let oneLibOverride = DirectionSettingsSnapshot.build(environment: env)
        let komgaOne = try #require(oneLibOverride.localSources.first(where: { $0.source.id == komga.id }))
        #expect(komgaOne.override == nil)
        #expect(komgaOne.libraries[0].override == .ltr)
        #expect(komgaOne.libraries[1].override == nil)
        #expect(DirectionPresentation.localSourceSummary(komgaOne) == "1 library override")
        #expect(DirectionSettingsSnapshot.settingsSummary(environment: env) == "Custom")

        try env.directionCoordinator.set(.rtl, for: .localLibrary(manga.remoteKey), source: komga)
        let twoLibOverrides = DirectionSettingsSnapshot.build(environment: env)
        let komgaTwo = try #require(twoLibOverrides.localSources.first(where: { $0.source.id == komga.id }))
        #expect(DirectionPresentation.localSourceSummary(komgaTwo) == "2 library overrides")
    }

    @Test("DirectionSettingsSnapshot exposes a single-library OPDS source when it has a saved library override")
    func directionSettingsSnapshotExposesSingleLibraryOPDSWithExistingOverride() async throws {
        let suiteName = "taiyaku.dir.settings-single.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let db = try DatabaseManager.inMemory()
        let env = AppEnvironment(database: db, userDefaults: defaults)
        await env.storedPathRewrite?.value
        env.preferences.readingDirection = .rtl

        let stump = Source(id: "stump-single", kind: .opds, name: "Stump", baseURL: URL(string: "https://stump.example/opds/v2/catalog")!)
        try env.catalogStore.upsertSources([stump])

        let main = CoreModels.OPDSLibrary(sourceID: stump.id, remoteKey: "main", name: "Main", sortOrder: 0)
        try await env.catalogStore.addCrawled(series: [], volumes: [], sourceID: stump.id, isComplete: true, libraries: [main])
        env.reloadFromStore()

        let withoutOverride = DirectionSettingsSnapshot.build(environment: env)
        let flatItem = try #require(withoutOverride.localSources.first(where: { $0.source.id == stump.id }))
        #expect(flatItem.libraries.isEmpty)
        #expect(DirectionSettingsSnapshot.settingsSummary(environment: env) == "Right-to-left")

        try env.directionCoordinator.set(.ltr, for: .localLibrary(main.remoteKey), source: stump)
        let withOverride = DirectionSettingsSnapshot.build(environment: env)
        let exposedItem = try #require(withOverride.localSources.first(where: { $0.source.id == stump.id }))
        #expect(exposedItem.libraries.count == 1)
        #expect(exposedItem.libraries[0].library.remoteKey == main.remoteKey)
        #expect(exposedItem.libraries[0].override == .ltr)
        #expect(exposedItem.libraries[0].inherited == .rtl)
        #expect(DirectionPresentation.localSourceSummary(exposedItem) == "1 library override")
        #expect(DirectionSettingsSnapshot.settingsSummary(environment: env) == "Custom")

        try env.directionCoordinator.set(nil, for: .localLibrary(main.remoteKey), source: stump)
        let afterClear = DirectionSettingsSnapshot.build(environment: env)
        let clearedItem = try #require(afterClear.localSources.first(where: { $0.source.id == stump.id }))
        #expect(clearedItem.libraries.isEmpty)
        #expect(DirectionSettingsSnapshot.settingsSummary(environment: env) == "Right-to-left")
    }

    @Test("refreshSavedDownloadDirectionContexts updates an existing OPDS download after library discovery")
    func refreshSavedDownloadDirectionContextsUpdatesOPDSDownloadAfterDiscovery() async throws {
        let host = "komga-refresh-dir-\(UUID().uuidString.lowercased()).example"
        final class CatalogSwitch: @unchecked Sendable {
            private let lock = NSLock()
            private var discoverLibrary = false
            func enableLibrary() { lock.withLock { discoverLibrary = true } }
            func isLibraryEnabled() -> Bool { lock.withLock { discoverLibrary } }
        }
        let catalogSwitch = CatalogSwitch()

        DirectionSettingsURLProtocol.register(host: host) { request in
            let url = request.url!
            let path = url.path
            if !catalogSwitch.isLibraryEnabled() {
                let flatCatalog = """
                {
                  "metadata": { "title": "Komga" },
                  "publications": [
                    {
                      "metadata": {
                        "identifier": "book-hero-1",
                        "title": "Hero Saga 1",
                        "belongsTo": {
                          "series": {
                            "name": "Hero Saga",
                            "identifier": "urn:hero-saga",
                            "position": 1
                          }
                        }
                      },
                      "links": [
                        {
                          "rel": "http://opds-spec.org/acquisition",
                          "href": "https://\(host)/books/hero-1.cbz",
                          "type": "application/vnd.comicbook+zip"
                        }
                      ]
                    }
                  ]
                }
                """
                return jsonResponse(url: url, body: flatCatalog)
            }

            if path == "/opds/v2/catalog" {
                let root = """
                {
                  "metadata": { "title": "Komga" },
                  "groups": [
                    {
                      "metadata": { "title": "Libraries" },
                      "navigation": [
                        {
                          "title": "Comics",
                          "href": "https://\(host)/opds/v2/libraries/0000000COMICS",
                          "type": "application/opds+json"
                        }
                      ]
                    }
                  ]
                }
                """
                return jsonResponse(url: url, body: root)
            }

            if path == "/opds/v2/libraries/0000000COMICS" {
                let libFeed = """
                {
                  "metadata": { "title": "Comics" },
                  "publications": [
                    {
                      "metadata": {
                        "identifier": "book-hero-1",
                        "title": "Hero Saga 1",
                        "belongsTo": {
                          "series": {
                            "name": "Hero Saga",
                            "identifier": "urn:hero-saga",
                            "position": 1
                          }
                        }
                      },
                      "links": [
                        {
                          "rel": "http://opds-spec.org/acquisition",
                          "href": "https://\(host)/books/hero-1.cbz",
                          "type": "application/vnd.comicbook+zip"
                        }
                      ]
                    }
                  ]
                }
                """
                return jsonResponse(url: url, body: libFeed)
            }

            return jsonResponse(url: url, status: 404, body: "{}")
        }
        defer { DirectionSettingsURLProtocol.unregister(host: host) }

        let suiteName = "taiyaku.dir.opds-refresh-ctx.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let db = try DatabaseManager.inMemory()
        let env = AppEnvironment(
            database: db,
            userDefaults: defaults,
            urlSession: makeEphemeralSession()
        )
        await env.storedPathRewrite?.value

        let komga = Source(
            id: "komga-refresh-dir",
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://\(host)/opds/v2/catalog")!
        )
        try env.catalogStore.upsertSources([komga])
        env.reloadFromStore()

        // First crawl has no OPDS libraries.
        try await env.refreshSource(komga)
        let series = try #require(
            try env.catalogStore.fetchSeries(sourceID: komga.id, includeEPUBOnly: true).first
        )
        let volume = try #require(
            try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true).first
        )
        let initialContext = DirectionIdentity(catalogStore: env.catalogStore).context(for: volume, source: komga)
        #expect(initialContext.libraries == Set([DirectionTarget.localSource]))

        try env.downloadStore.enqueue(
            sourceID: komga.id,
            volumeID: volume.id,
            editionKey: "default",
            remoteURL: URL(string: "https://\(host)/books/hero-1.cbz"),
            directionContext: initialContext
        )

        // Second crawl discovers the Comics OPDS library and must refresh saved download contexts.
        catalogSwitch.enableLibrary()
        try await env.refreshSource(komga)

        let updatedDownload = try #require(
            env.downloadStore.fetchAll().first { $0.sourceID == komga.id && $0.volumeID == volume.id }
        )
        #expect(updatedDownload.directionContext?.target == initialContext.target)
        #expect(
            updatedDownload.directionContext?.libraries
                == Set([DirectionTarget.localLibrary("0000000COMICS"), .localSource])
        )
    }
}
