import Foundation
import Testing
import ZIPFoundation
@testable import AppUI
import CoreModels
import DownloadEngine
import OPDSClient
import Storage
import TaiyakuAPI

private final class DirectionSessionURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    private static nonisolated(unsafe) var handlers: [String: Handler] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler }
    }

    static func unregister(host: String) {
        lock.withLock { _ = handlers.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.lock.withLock({ Self.handlers[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func makeSessionTestCBZ(at url: URL) throws {
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII="
    let pngData = try #require(Data(base64Encoded: pngBase64))
    let fm = FileManager.default
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if fm.fileExists(atPath: url.path) {
        try fm.removeItem(at: url)
    }
    let archive = try Archive(url: url, accessMode: .create)
    try archive.addEntry(
        with: "001.png",
        type: .file,
        uncompressedSize: Int64(pngData.count),
        provider: { position, size in
            pngData.subdata(in: Int(position)..<(Int(position) + size))
        }
    )
}

@Suite("DirectionSessionTests", .serialized)
struct DirectionSessionTests {
    @MainActor
    private func makeEnvironment(
        suiteName: String,
        urlSession: URLSession? = nil
    ) throws -> (AppEnvironment, UserDefaults) {
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        let db = try DatabaseManager.inMemory()
        let session: URLSession
        if let urlSession {
            session = urlSession
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [DirectionSessionURLProtocol.self]
            session = URLSession(configuration: config)
        }
        let env = AppEnvironment(
            database: db,
            userDefaults: defaults,
            urlSession: session
        )
        env.directionCoordinator.autoSyncOnEdit = false
        return (env, defaults)
    }

    @Test @MainActor func directionEntryParity() async throws {
        let suiteName = "dev.taiyaku.tests.directionSession.parity.\(UUID().uuidString)"
        let host = "parity-\(UUID().uuidString.lowercased()).taiyaku.example"
        defer {
            DirectionSessionURLProtocol.unregister(host: host)
        }

        let (env, defaults) = try makeEnvironment(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tykSource = Source(
            id: "tyk-parity",
            kind: .taiyaku,
            name: "Home Server",
            baseURL: URL(string: "https://\(host)")!
        )
        let opdsSource = Source(
            id: "opds-parity",
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://opds.example")!
        )
        try env.catalogStore.upsertSources([tykSource, opdsSource])

        let seriesAID = "tyk-parity:series:10"
        let seriesBID = "tyk-parity:series:20"
        let seriesA = Series(
            id: seriesAID,
            sourceID: tykSource.id,
            title: "Series A",
            volumeCount: 2,
            unreadCount: 2,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let seriesB = Series(
            id: seriesBID,
            sourceID: tykSource.id,
            title: "Series B",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let edA1 = Edition(id: "tyk-parity:work:a-1:jp", key: "jp", label: "JP", pageCount: 20, isDefault: true, volumeID: "tyk-parity:work:a-1")
        let edA2 = Edition(id: "tyk-parity:work:a-2:jp", key: "jp", label: "JP", pageCount: 22, isDefault: true, volumeID: "tyk-parity:work:a-2")
        let edB1 = Edition(id: "tyk-parity:work:b-1:jp", key: "jp", label: "JP", pageCount: 18, isDefault: true, volumeID: "tyk-parity:work:b-1")
        let volA1 = Volume(
            id: "tyk-parity:work:a-1",
            sourceID: tykSource.id,
            seriesID: seriesAID,
            title: "Series A Vol. 1",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [edA1]
        )
        let volA2 = Volume(
            id: "tyk-parity:work:a-2",
            sourceID: tykSource.id,
            seriesID: seriesAID,
            title: "Series A Vol. 2",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [edA2]
        )
        let volB1 = Volume(
            id: "tyk-parity:work:b-1",
            sourceID: tykSource.id,
            seriesID: seriesBID,
            title: "Series B Vol. 1",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [edB1]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: tykSource.id,
            series: [seriesA, seriesB],
            volumes: [volA1, volA2, volB1],
            editions: [edA1, edA2, edB1]
        )

        let libManga = TaiyakuLibrary(id: "tyk-parity:library:1", sourceID: tykSource.id, remoteID: 1, name: "Manga", scanned: true, sortOrder: 0)
        let libWestern = TaiyakuLibrary(id: "tyk-parity:library:2", sourceID: tykSource.id, remoteID: 2, name: "Western", scanned: true, sortOrder: 1)
        try env.catalogStore.upsertTaiyakuLibraries(
            sourceID: tykSource.id,
            libraries: [libManga, libWestern],
            seriesMemberships: [
                TaiyakuLibrarySeriesMembership(libraryID: libWestern.id, seriesID: seriesAID, sourceID: tykSource.id, volumeCount: 2, unreadCount: 2, sortOrder: 0),
                TaiyakuLibrarySeriesMembership(libraryID: libManga.id, seriesID: seriesBID, sourceID: tykSource.id, volumeCount: 1, unreadCount: 1, sortOrder: 0),
            ],
            volumeMemberships: [
                TaiyakuLibraryVolumeMembership(libraryID: libWestern.id, volumeID: volA1.id, sourceID: tykSource.id),
                TaiyakuLibraryVolumeMembership(libraryID: libWestern.id, volumeID: volA2.id, sourceID: tykSource.id),
                TaiyakuLibraryVolumeMembership(libraryID: libManga.id, volumeID: volB1.id, sourceID: tykSource.id),
            ]
        )

        // Seed an OPDS series in the catalog so flat search / direct stream matches catalog grouping.
        let opdsSeriesID = "\(opdsSource.id):series:komga-ser-1"
        let opdsVolID = "\(opdsSource.id):vol:pub-101"
        let opdsSeries = Series(
            id: opdsSeriesID,
            sourceID: opdsSource.id,
            title: "OPDS Comic",
            volumeCount: 1,
            unreadCount: 1,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
        let opdsEd = Edition(id: "\(opdsVolID):default", key: "default", label: "OPDS", pageCount: 5, isDefault: true, volumeID: opdsVolID)
        let opdsVol = Volume(
            id: opdsVolID,
            sourceID: opdsSource.id,
            seriesID: opdsSeriesID,
            title: "OPDS Comic #1",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [opdsEd]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: opdsSource.id,
            series: [opdsSeries],
            volumes: [opdsVol],
            editions: [opdsEd]
        )
        env.reloadFromStore()

        // Configure library defaults: Manga -> RTL, Western -> LTR; OPDS source -> LTR.
        try env.directionCoordinator.set(.rtl, for: .library(1), source: tykSource)
        try env.directionCoordinator.set(.ltr, for: .library(2), source: tykSource)
        try env.directionCoordinator.set(.ltr, for: .localSource, source: opdsSource)

        let expectedAContext = DirectionContext(target: .series(10), libraries: [.library(2)])
        let expectedAInherited = DirectionChoice(override: nil, inherited: .ltr)

        // 1. Normal entry
        env.openReader(volume: volA1)
        let normalSession = try #require(env.activeReaderSession)
        #expect(normalSession.directionContext == expectedAContext)
        #expect(normalSession.directionChoice == expectedAInherited)

        // 2. Continue Reading entry
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: volA1.id, editionKey: "jp", pageIndex: 4, totalPages: 20, isCompleted: false),
            needsSync: false
        )
        env.reloadFromStore()
        let continueVol = try #require(env.continueReading.first(where: { $0.id == volA1.id }))
        env.openReader(volume: continueVol)
        let continueSession = try #require(env.activeReaderSession)
        #expect(continueSession.directionContext == expectedAContext)
        #expect(continueSession.directionChoice == expectedAInherited)

        // 3. Search entry (partial volume carrying only ID + sourceID)
        let partialSearchVolume = Volume(
            id: volA1.id,
            sourceID: tykSource.id,
            seriesID: "",
            title: volA1.title,
            mediaKind: .comic,
            editions: [edA1]
        )
        let searchSession = env.makeReaderSession(volume: partialSearchVolume)
        #expect(searchSession.directionContext == expectedAContext)
        #expect(searchSession.directionChoice == expectedAInherited)

        // 4. OPDS direct stream (flat publication with no <series> recovers catalog series grouping)
        let streamPub = OPDSPublication(
            id: "pub-101",
            title: "OPDS Comic #1",
            pageCount: 5,
            series: nil,
            readingOrder: (0..<5).map { idx in
                OPDSLink(
                    href: URL(string: "https://opds.example/pages/\(idx)")!,
                    type: "image/png"
                )
            }
        )
        try await env.openOPDSPublication(streamPub, source: opdsSource)
        let streamSession = try #require(env.activeReaderSession)
        #expect(streamSession.directionContext == DirectionContext(target: .localSeries("komga-ser-1"), libraries: [.localSource]))
        #expect(streamSession.directionChoice == DirectionChoice(override: nil, inherited: .ltr))

        // Pinning stream 1 to RTL must not alter an unrelated OPDS stream's direction.
        #expect(env.applyReaderSessionDirection(.rtl, for: streamSession) == true)
        let unrelatedStreamPub = OPDSPublication(
            id: "pub-202",
            title: "Unrelated OPDS Issue",
            pageCount: 4,
            series: nil,
            readingOrder: (0..<4).map { idx in
                OPDSLink(
                    href: URL(string: "https://opds.example/other/\(idx)")!,
                    type: "image/png"
                )
            }
        )
        try await env.openOPDSPublication(unrelatedStreamPub, source: opdsSource)
        let unrelatedStreamSession = try #require(env.activeReaderSession)
        #expect(unrelatedStreamSession.directionContext == DirectionContext(target: .localTitle("pub-202"), libraries: [.localSource]))
        #expect(unrelatedStreamSession.directionChoice == DirectionChoice(override: nil, inherited: .ltr))

        // 5. Download fallback (when catalog row is unavailable, saved DownloadRecord.directionContext recovers target & libraries)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dir-session-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cbzURL = tempDir.appendingPathComponent("fallback.cbz")
        try makeSessionTestCBZ(at: cbzURL)
        let fallbackRecord = DownloadRecord(
            sourceID: tykSource.id,
            volumeID: "tyk-parity:work:offline-only",
            editionKey: "jp",
            remoteURL: URL(string: "https://\(host)/dl/offline-only")!,
            state: .completed(localPath: cbzURL.path, byteSize: 128),
            directionContext: expectedAContext
        )
        env.openDownloadedRecord(fallbackRecord, catalogVolume: nil)
        let downloadFallbackSession = try #require(env.activeReaderSession)
        #expect(downloadFallbackSession.directionContext == expectedAContext)
        #expect(downloadFallbackSession.directionChoice == expectedAInherited)

        // Unidentified legacy download falls back to session-only and never calls directionCoordinator.set.
        let legacyRecord = DownloadRecord(
            sourceID: tykSource.id,
            volumeID: "tyk-parity:work:unknown-legacy",
            editionKey: "jp",
            remoteURL: URL(string: "https://\(host)/dl/unknown")!,
            state: .completed(localPath: cbzURL.path, byteSize: 128),
            directionContext: nil
        )
        env.openDownloadedRecord(legacyRecord, catalogVolume: nil)
        let legacySession = try #require(env.activeReaderSession)
        #expect(legacySession.directionContext.target == nil)
        #expect(DirectionPresentation.scopeLabel(for: legacySession.directionContext) == "This session only")
        #expect(env.applyReaderSessionDirection(.ltr, for: legacySession) == false)

        // 6. Pin Series A to RTL -> both forward and backward volume handoffs honor the pin.
        #expect(env.applyReaderSessionDirection(.rtl, for: normalSession) == true)
        let nextRes = try #require(env.nextVolumeResolution(after: volA1, activeEditionKey: "jp", activeMediaKind: .comic))
        let nextSession = env.makeHandoffReaderSession(for: nextRes, preferredMediaKind: .comic)
        #expect(nextSession.volume.id == volA2.id)
        #expect(nextSession.directionContext == expectedAContext)
        #expect(nextSession.directionChoice == DirectionChoice(override: .rtl, inherited: .ltr))

        let prevRes = try #require(env.previousVolumeResolution(before: volA2, activeEditionKey: "jp", activeMediaKind: .comic))
        let prevSession = env.makeHandoffReaderSession(for: prevRes, preferredMediaKind: .comic, landAtEnd: true)
        #expect(prevSession.volume.id == volA1.id)
        #expect(prevSession.directionChoice == DirectionChoice(override: .rtl, inherited: .ltr))

        // 7. Opening a different series follows its own libraries (Series B is in Manga -> RTL).
        let seriesBSession = env.makeReaderSession(volume: volB1)
        #expect(seriesBSession.directionContext == DirectionContext(target: .series(20), libraries: [.library(1)]))
        #expect(seriesBSession.directionChoice == DirectionChoice(override: nil, inherited: .rtl))

        // 8. Remote refresh affects next open only, never mutating an already-open session snapshot.
        let openSessionBeforeSync = env.makeReaderSession(volume: volB1)
        #expect(openSessionBeforeSync.directionChoice.effective == .rtl)

        let remoteSnapshot = DirectionSnapshot(
            userID: 42,
            entries: [
                DirectionEntry(target: .global, direction: .rtl, revision: 1),
                DirectionEntry(target: .library(1), direction: .rtl, revision: 1),
                DirectionEntry(target: .library(2), direction: .ltr, revision: 1),
                DirectionEntry(target: .series(20), direction: .ltr, revision: 2),
            ]
        )
        let snapshotData = try JSONEncoder().encode(remoteSnapshot)

        DirectionSessionURLProtocol.register(host: host) { request in
            let url = request.url!
            if url.path == "/api/me" {
                let body = Data(#"{"user_id":42,"username":"alice","role":"member"}"#.utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, body)
            }
            if url.path == "/api/me/reading-direction" && request.httpMethod == "GET" {
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, snapshotData)
            }
            return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
        }

        await env.directionCoordinator.sync(source: tykSource)
        #expect(openSessionBeforeSync.directionChoice.effective == .rtl)

        let nextOpenAfterSync = env.makeReaderSession(volume: volB1)
        #expect(nextOpenAfterSync.directionChoice == DirectionChoice(override: .ltr, inherited: .rtl))
    }

    @Test @MainActor func directionReaderIsolation() throws {
        let suiteName = "dev.taiyaku.tests.directionSession.isolation.\(UUID().uuidString)"
        let (env, defaults) = try makeEnvironment(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        env.preferences = ReaderPreferences(
            readingDirection: .rtl,
            layoutMode: .single,
            regroupPagesDefault: false,
            imageCacheLimitMB: 256,
            instantPageTurns: false
        )

        let localSource = Source(id: "local-iso", kind: .local, name: "On This Device")
        try env.catalogStore.upsertSources([localSource])

        let seriesA = Series(id: "local-iso:series:a", sourceID: localSource.id, title: "Alpha", volumeCount: 1, unreadCount: 1, updatedAt: Date())
        let seriesB = Series(id: "local-iso:series:b", sourceID: localSource.id, title: "Beta", volumeCount: 1, unreadCount: 1, updatedAt: Date())
        let volA = Volume(id: "local-iso:vol:a1", sourceID: localSource.id, seriesID: seriesA.id, title: "Alpha 1", mediaKind: .comic)
        let volB = Volume(id: "local-iso:vol:b1", sourceID: localSource.id, seriesID: seriesB.id, title: "Beta 1", mediaKind: .comic)
        try env.catalogStore.upsertCatalog(sourceID: localSource.id, series: [seriesA, seriesB], volumes: [volA, volB], editions: [])
        env.reloadFromStore()

        // Open Series A and pin it to LTR.
        let sessionA = env.makeReaderSession(volume: volA)
        #expect(sessionA.directionChoice == DirectionChoice(override: nil, inherited: .rtl))
        #expect(env.applyReaderSessionDirection(.ltr, for: sessionA) == true)
        #expect(env.preferences.readingDirection == .rtl)

        // Re-open Series A: seeded copy carries LTR while device preferences remain RTL.
        let reopenedA = env.makeReaderSession(volume: volA)
        #expect(reopenedA.directionChoice == DirectionChoice(override: .ltr, inherited: .rtl))
        let seeded = AppEnvironment.makeSessionReaderPreferences(
            base: env.preferences,
            directionChoice: reopenedA.directionChoice
        )
        #expect(seeded.readingDirection == .ltr)
        #expect(env.preferences.readingDirection == .rtl)

        // Toggle layout and instant page turns from a reader payload carrying Series A's LTR direction.
        var readerPayload = seeded
        readerPayload.layoutMode = .doubleSpread
        readerPayload.instantPageTurns = true
        env.applyMangaReaderPreferencesUpdate(readerPayload)

        #expect(env.preferences.layoutMode == .doubleSpread)
        #expect(env.preferences.instantPageTurns == true)
        #expect(env.preferences.readingDirection == .rtl)

        // Switching layout back to single also leaves device default and Series B untouched.
        readerPayload.layoutMode = .single
        env.applyMangaReaderPreferencesUpdate(readerPayload)
        #expect(env.preferences.layoutMode == .single)
        #expect(env.preferences.readingDirection == .rtl)

        // Series B still inherits device default RTL.
        let sessionB = env.makeReaderSession(volume: volB)
        #expect(sessionB.directionChoice == DirectionChoice(override: nil, inherited: .rtl))
    }

    @Test @MainActor func directionSettingsAndSeriesPresentation() async throws {
        let suiteName = "dev.taiyaku.tests.directionSession.ui.\(UUID().uuidString)"
        let host = "older-\(UUID().uuidString.lowercased()).taiyaku.example"
        defer { DirectionSessionURLProtocol.unregister(host: host) }
        let (env, defaults) = try makeEnvironment(suiteName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tykSource = Source(
            id: "tyk-ui",
            kind: .taiyaku,
            name: "Studio Server",
            baseURL: URL(string: "https://\(host)")!
        )
        let opdsSource = Source(
            id: "opds-ui",
            kind: .opds,
            name: "Komga Home",
            baseURL: URL(string: "https://komga.example")!
        )
        try env.catalogStore.upsertSources([tykSource, opdsSource])
        let lib1 = TaiyakuLibrary(id: "tyk-ui:library:1", sourceID: tykSource.id, remoteID: 1, name: "Manga", scanned: true, sortOrder: 0)
        try env.catalogStore.upsertTaiyakuLibraries(sourceID: tykSource.id, libraries: [lib1], seriesMemberships: [], volumeMemberships: [])
        env.reloadFromStore()

        try env.directionCoordinator.set(.ltr, for: .global, source: tykSource)
        try env.directionCoordinator.set(.rtl, for: .localSource, source: opdsSource)

        let snapshot = DirectionSettingsSnapshot.build(environment: env)
        #expect(snapshot.taiyakuAccounts.count == 1)
        let account = try #require(snapshot.taiyakuAccounts.first)
        #expect(account.source.name == "Studio Server")
        #expect(account.globalDefault == .ltr)
        #expect(account.libraries.count == 1)
        #expect(account.libraries[0].useGlobalLabel == "Use global (LTR)")
        #expect(account.libraries[0].override == nil)
        #expect(account.isLocalOnly == false)

        // Probe an older Taiyaku server (404 on /api/me/reading-direction) -> local-only status surfaces.
        DirectionSessionURLProtocol.register(host: host) { request in
            let url = request.url!
            if url.path == "/api/me" {
                let body = Data(#"{"user_id":7,"username":"bob","role":"member"}"#.utf8)
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, body)
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        await env.directionCoordinator.sync(source: tykSource)
        let localOnlySnapshot = DirectionSettingsSnapshot.build(environment: env)
        #expect(localOnlySnapshot.taiyakuAccounts.first?.isLocalOnly == true)

        #expect(snapshot.deviceDefault == .rtl)
        #expect(snapshot.localSources.count == 1)
        #expect(snapshot.localSources[0].source.name == "Komga Home")
        #expect(snapshot.localSources[0].useGlobalLabel == "Use global (RTL)")
        #expect(snapshot.localSources[0].override == .rtl)

        // Menu labels and scope labels.
        #expect(DirectionPresentation.automaticLabel(inherited: .rtl) == "Automatic (RTL)")
        #expect(DirectionPresentation.automaticLabel(inherited: .ltr) == "Automatic (LTR)")
        #expect(DirectionPresentation.useGlobalLabel(inherited: .rtl) == "Use global (RTL)")
        #expect(DirectionPresentation.useGlobalLabel(inherited: .ltr) == "Use global (LTR)")
        #expect(DirectionPresentation.fullLabel(.rtl) == "Right-to-left")
        #expect(DirectionPresentation.fullLabel(.ltr) == "Left-to-right")
        #expect(DirectionPresentation.scopeLabel(for: DirectionContext(target: .series(1))) == "Whole series")
        #expect(DirectionPresentation.scopeLabel(for: DirectionContext(target: .work(slug: "oneshot"))) == "This title")
        #expect(DirectionPresentation.scopeLabel(for: DirectionContext(target: nil)) == "This session only")
        #expect(DirectionPresentation.scopeLabel(for: DirectionContext(target: .global)) == "This session only")
        #expect(DirectionPresentation.scopeLabel(for: DirectionContext(target: .library(1))) == "This session only")
        #expect(DirectionPresentation.scopeLabel(for: DirectionContext(target: .localSource)) == "This session only")

        // EPUB exclusion and item-target guard in SeriesDetailView toolbar and reader session writes.
        let epubVol = Volume(id: "v-epub", sourceID: tykSource.id, seriesID: "s-epub", title: "Novel", mediaKind: .epub)
        let comicVol = Volume(id: "v-comic", sourceID: tykSource.id, seriesID: "s-comic", title: "Manga", mediaKind: .comic)
        let validContext = DirectionContext(target: .series(99))
        #expect(DirectionPresentation.shouldShowSeriesDirectionControl(volumes: [epubVol], catalogMediaKinds: [.epub], directionContext: validContext) == false)
        #expect(DirectionPresentation.shouldShowSeriesDirectionControl(volumes: [comicVol], catalogMediaKinds: [.comic], directionContext: validContext) == true)
        #expect(DirectionPresentation.shouldShowSeriesDirectionControl(volumes: [epubVol, comicVol], catalogMediaKinds: [.epub, .comic], directionContext: validContext) == true)
        #expect(DirectionPresentation.shouldShowSeriesDirectionControl(volumes: [comicVol], catalogMediaKinds: [.comic], directionContext: DirectionContext(target: nil)) == false)
        #expect(DirectionPresentation.shouldShowSeriesDirectionControl(volumes: [comicVol], catalogMediaKinds: [.comic], directionContext: DirectionContext(target: .global)) == false)
        #expect(DirectionPresentation.shouldShowSeriesDirectionControl(volumes: [comicVol], catalogMediaKinds: [.comic], directionContext: DirectionContext(target: .library(1))) == false)
        #expect(DirectionPresentation.shouldShowSeriesDirectionControl(volumes: [comicVol], catalogMediaKinds: [.comic], directionContext: DirectionContext(target: .localSource)) == false)

        for nonItemTarget in [DirectionTarget.global, .library(1), .localSource] {
            let nonItemSession = ReaderSession(
                volume: comicVol,
                editions: [],
                source: tykSource,
                directionContext: DirectionContext(target: nonItemTarget),
                directionChoice: DirectionChoice(override: nil, inherited: .rtl)
            )
            #expect(env.applyReaderSessionDirection(.ltr, for: nonItemSession) == false)
        }

        // Single-series media-kind resolution avoids full-catalog scans and falls back only for scoped empty loads.
        let epubSeries = Series(id: "s-epub", sourceID: tykSource.id, title: "Novel", volumeCount: 1, unreadCount: 1, updatedAt: Date())
        let comicSeries = Series(id: "s-comic", sourceID: tykSource.id, title: "Manga", volumeCount: 1, unreadCount: 1, updatedAt: Date())
        try env.catalogStore.upsertCatalog(
            sourceID: tykSource.id,
            series: [epubSeries, comicSeries],
            volumes: [epubVol, comicVol],
            editions: []
        )
        let libraryScope = LibraryScope.taiyakuLibrary(sourceID: tykSource.id, libraryID: lib1.id)
        #expect(
            DirectionPresentation.singleSeriesMediaKinds(
                seriesID: comicSeries.id,
                loadedVolumes: [comicVol],
                scope: .all,
                catalogStore: env.catalogStore
            ) == [.comic]
        )
        #expect(
            DirectionPresentation.singleSeriesMediaKinds(
                seriesID: comicSeries.id,
                loadedVolumes: [],
                scope: libraryScope,
                catalogStore: env.catalogStore
            ) == [.comic]
        )
        #expect(
            DirectionPresentation.singleSeriesMediaKinds(
                seriesID: epubSeries.id,
                loadedVolumes: [],
                scope: libraryScope,
                catalogStore: env.catalogStore
            ) == [.epub]
        )
        #expect(
            DirectionPresentation.singleSeriesMediaKinds(
                seriesID: comicSeries.id,
                loadedVolumes: [],
                scope: .taiyakuGroup(sourceID: tykSource.id, groupID: "group"),
                catalogStore: env.catalogStore
            ) == [.comic]
        )
        #expect(
            DirectionPresentation.singleSeriesMediaKinds(
                seriesID: comicSeries.id,
                loadedVolumes: [],
                scope: .all,
                catalogStore: env.catalogStore
            ).isEmpty
        )
    }
}
