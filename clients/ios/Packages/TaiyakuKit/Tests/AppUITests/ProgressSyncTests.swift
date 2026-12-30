import Foundation
import Testing
@testable import AppUI
import CoreModels
import Storage
import TaiyakuAPI

/// How the answer to a request the server has carried out goes missing.
enum LostAnswer {
    case failure(URLError.Code)
    /// A proxy in front of the server gives up on it and answers in its place.
    case gateway(Int)
}

/// Answers for sidecars and positions as `taiyaku serve` does, and keeps what it is sent.
final class ProgressServerStub: @unchecked Sendable {
    struct Put {
        let slug: String
        let body: TaiyakuPutProgressRequestDTO
        let status: Int
        let didWrite: Bool

        init(slug: String, body: TaiyakuPutProgressRequestDTO, status: Int, didWrite: Bool = false) {
            self.slug = slug
            self.body = body
            self.status = status
            self.didWrite = didWrite
        }
    }

    struct Overwrite: Sendable {
        let slug: String
        let edition: String
        let oldSlot: Int
        let oldFinish: Bool
        let newSlot: Int
        let newFinish: Bool
        let eclipsedOtherEditionFinish: String?
        let hadPrevious: Bool
    }

    struct StoredPosition: Equatable, Sendable {
        let slot: Int
        let updated: String
        let isCompleted: Bool
        let save: String?
        let order: Int
    }

    let host = "taiyaku-progress-\(UUID().uuidString.lowercased()).local"
    let checkedSaves: Bool

    private let lock = NSLock()
    private var positions: [String: [String: StoredPosition]] = [:]
    private var clearedBySlug: [String: String] = [:]
    private var nextOrder = 1
    private var failingRoutes: Set<String> = []
    private var failingStatus = 503
    private var statusByRoute: [String: Int] = [:]
    private var preFlightErrors: [String: URLError.Code] = [:]
    private var unansweredRoutes: [String: LostAnswer] = [:]
    private var nextPutOvertakenSlugs: Set<String> = []
    private var rejectStalePutAnchor = false
    private var customSidecarBySlug: [String: String] = [:]
    private var recordedPuts: [Put] = []
    private var recordedOverwrites: [Overwrite] = []
    private var recordedEvents: [String] = []
    private var listsFrench = false
    private var booksOnly = false
    private var usePreciseStamps = false
    private let recordEvents: Bool
    private var clock: @Sendable () -> Date = { Date() }
    private var onRequest: (@Sendable (String) -> Void)?
    private var onPositionsRead: (@Sendable () -> Void)?
    private var neighbour: (path: String, server: ProgressServerStub)?

    init(checkedSaves: Bool = false) {
        self.checkedSaves = checkedSaves
        let env = ProcessInfo.processInfo.environment
        self.recordEvents = env["FUZZ_LOG"] != nil || env["Y_LOG"] != nil
        AppUITestURLProtocol.register(host: host) { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            return try self.answer(request)
        }
    }

    deinit {
        AppUITestURLProtocol.unregister(host: host)
    }

    var puts: [Put] {
        lock.withLock { recordedPuts }
    }

    var writePuts: [Put] {
        lock.withLock { recordedPuts.filter(\.didWrite) }
    }

    var overwrites: [Overwrite] {
        lock.withLock { recordedOverwrites }
    }

    var replacedOverwrites: [Overwrite] {
        lock.withLock { recordedOverwrites.filter(\.hadPrevious) }
    }

    var events: [String] {
        lock.withLock { recordedEvents }
    }

    func note(_ event: String) {
        guard recordEvents else { return }
        lock.withLock { recordedEvents.append(event) }
    }

    func storedPosition(slug: String, edition: String = "raw") -> StoredPosition? {
        lock.withLock { positions[slug]?[edition] }
    }

    func current(_ edition: String, slug: String = "vol-1") -> Int? {
        storedPosition(slug: slug, edition: edition)?.slot
    }

    func isFinished(_ edition: String, slug: String = "vol-1") -> Bool {
        storedPosition(slug: slug, edition: edition)?.isCompleted ?? false
    }

    func newestEdition(slug: String = "vol-1") -> String? {
        lock.withLock {
            positions[slug]?.max { $0.value.order < $1.value.order }?.key
        }
    }

    func state(_ slug: String, _ edition: String) -> String {
        storedPosition(slug: slug, edition: edition).map { "\($0.slot)\($0.isCompleted ? "F" : "")" } ?? "-"
    }

    @discardableResult
    func hold(
        slug: String,
        edition: String = "raw",
        slot: Int,
        updated: Date,
        isCompleted: Bool = false,
        save: String? = nil
    ) -> String? {
        hold(slug: slug, edition: edition, slot: slot, stamp: Self.stamp(updated), isCompleted: isCompleted, save: save)
    }

    @discardableResult
    func hold(
        slug: String,
        edition: String = "raw",
        slot: Int,
        stamp: String,
        isCompleted: Bool = false,
        save: String? = nil
    ) -> String? {
        lock.withLock {
            let resolvedSave: String? = checkedSaves ? (save ?? PositionSaveID.generate()) : save
            let order = nextOrder
            nextOrder += 1
            positions[slug, default: [:]][edition] = StoredPosition(
                slot: slot,
                updated: stamp,
                isCompleted: isCompleted,
                save: resolvedSave,
                order: order
            )
            return resolvedSave
        }
    }

    func cleared(slug: String) -> String? {
        lock.withLock { clearedBySlug[slug] }
    }

    func setCleared(_ clearID: String?, forSlug slug: String) {
        lock.withLock { clearedBySlug[slug] = clearID }
    }

    @discardableResult
    func markUnread(slug: String, clearID: String = PositionSaveID.generate()) -> String {
        lock.withLock {
            positions[slug] = nil
            clearedBySlug[slug] = clearID
            nextOrder += 1
            return clearID
        }
    }

    func clear(slug: String, edition: String? = nil) {
        lock.withLock {
            if let edition {
                positions[slug]?[edition] = nil
                if positions[slug]?.isEmpty == true {
                    positions[slug] = nil
                }
            } else {
                positions[slug] = nil
                if checkedSaves {
                    clearedBySlug[slug] = PositionSaveID.generate()
                }
            }
            nextOrder += 1
        }
    }

    func setFailing(_ routes: Set<String>) {
        lock.withLock { failingRoutes = routes }
    }

    func setFailingStatus(_ status: Int) {
        lock.withLock { failingStatus = status }
    }

    func setPrecise(_ precise: Bool) {
        lock.withLock { usePreciseStamps = precise }
    }

    func setBooksOnly(_ booksOnly: Bool) {
        lock.withLock { self.booksOnly = booksOnly }
    }

    func setStatus(_ status: Int, for routes: Set<String>) {
        lock.withLock {
            for route in routes {
                statusByRoute[route] = status
            }
        }
    }

    func clearStatuses() {
        lock.withLock { statusByRoute.removeAll() }
    }

    /// Transport failures that happen before the request reaches the server.
    func setPreFlightErrors(_ errors: [String: URLError.Code]) {
        lock.withLock { preFlightErrors = errors }
    }

    /// Marks the next `PUT` to `slug` as overtaken by a concurrent write or mark.
    func setNextPutOvertaken(slug: String) {
        lock.withLock { _ = nextPutOvertakenSlugs.insert(slug) }
    }

    /// Rejects any `PUT` carrying an `at` anchor that does not resolve in the current sidecar with HTTP 404.
    func setRejectStalePutAnchor(_ reject: Bool) {
        lock.withLock { rejectStalePutAnchor = reject }
    }

    func setCustomSidecar(_ json: String?, forSlug slug: String) {
        lock.withLock { customSidecarBySlug[slug] = json }
    }

    /// Requests that are carried out, but whose answer never reaches the device.
    func setUnanswered(_ routes: Set<String>, by loss: LostAnswer = .failure(.networkConnectionLost)) {
        lock.withLock { unansweredRoutes = Dictionary(uniqueKeysWithValues: routes.map { ($0, loss) }) }
    }

    /// Adds an edition, "fr", that the work detail did not list before.
    func listFrench() {
        lock.withLock { listsFrench = true }
    }

    func setClock(_ clock: @escaping @Sendable () -> Date) {
        lock.withLock { self.clock = clock }
    }

    func setOnRequest(_ body: @escaping @Sendable (String) -> Void) {
        lock.withLock { onRequest = body }
    }

    /// Runs `body` between reading the positions for an answer and sending it.
    func setOnPositionsRead(_ body: @escaping @Sendable () -> Void) {
        lock.withLock { onPositionsRead = body }
    }

    /// Puts another server on this host, at the addresses below `path`.
    func share(with server: ProgressServerStub, at path: String) {
        lock.withLock { neighbour = (path, server) }
    }

    private func encodePositionsJSON(
        _ entries: [(edition: String, position: StoredPosition)],
        cleared: String? = nil
    ) -> String {
        let items = entries.map { edition, position in
            let end = position.isCompleted
                ? #", "end": { "kind": "comic", "at": { "sha256": "comic", "nth": 0, "page": \#(position.slot) } }"#
                : ""
            let saveField = position.save.map { #", "save": "\#($0)""# } ?? ""
            return """
            { "edition": "\(edition)", "slot": \(position.slot), "updated": "\(position.updated)"\(end)\(saveField) }
            """
        }
        let clearedField = cleared.map { #", "cleared": "\#($0)""# } ?? ""
        return #"{ "positions": [\#(items.joined(separator: ","))]\#(clearedField) }"#
    }

    private func answer(_ request: URLRequest, below base: String = "") throws -> (HTTPURLResponse, Data) {
        let url = try #require(request.url)
        if let neighbour = lock.withLock({ neighbour }), url.path.hasPrefix(neighbour.path + "/") {
            return try neighbour.server.answer(request, below: neighbour.path)
        }
        let method = request.httpMethod ?? "GET"
        let path = url.path.dropFirst(base.count)
        let route = "\(method) \(path)"
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0] == "api", parts[1] == "works" else {
            return respond(url, 404)
        }
        let slug = parts[2]

        if recordEvents {
            lock.withLock { recordedEvents.append(route) }
        }
        lock.withLock { onRequest }?(route)
        if let preFlight = lock.withLock({ preFlightErrors[route] }) {
            throw URLError(preFlight)
        }
        if let explicitStatus = lock.withLock({ statusByRoute[route] }) {
            return respond(url, explicitStatus)
        }
        if let status = lock.withLock({ failingRoutes.contains(route) ? failingStatus : nil }) {
            return respond(url, status)
        }

        switch (method, parts.count == 4 ? parts[3] : "") {
        case ("GET", ""):
            if let custom = lock.withLock({ customSidecarBySlug[slug] }) {
                return respond(url, 200, custom)
            }
            if lock.withLock({ booksOnly }) {
                return respond(url, 200, Self.booksOnlySidecar)
            }
            let french = #""fr": { "label": "Fr", "members": [{ "path": "fr.cbz", "sha256": "fr", "pages": 200 }], "spreads": [] },"#
            return respond(url, 200, Self.sidecar.replacingOccurrences(
                of: #""editions": {"#,
                with: #""editions": {"# + (lock.withLock { listsFrench } ? french : "")
            ))
        case ("GET", "progress"):
            let (held, cleared) = lock.withLock { (positions[slug], clearedBySlug[slug]) }
            lock.withLock { onPositionsRead }?()
            guard let held, !held.isEmpty else {
                if let cleared {
                    return respond(url, 200, encodePositionsJSON([], cleared: cleared))
                }
                return respond(url, 204)
            }
            let ordered = held.map { (edition: $0.key, position: $0.value) }
                .sorted { $0.position.order > $1.position.order }
            return respond(url, 200, encodePositionsJSON(ordered, cleared: cleared))
        case ("PUT", "progress"):
            let data = try #require(AppUITestURLProtocol.readBody(from: request))
            let body = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: data)
            let outcome: (status: Int, json: String) = lock.withLock {
                if rejectStalePutAnchor, let at = body.at {
                    let sidecarJSON = customSidecarBySlug[slug] ?? (booksOnly ? Self.booksOnlySidecar : Self.sidecar)
                    if let detail = try? JSONDecoder().decode(TaiyakuWorkDetail.self, from: Data(sidecarJSON.utf8)),
                       detail.editions[body.edition]?.slotIndex(forAnchor: at, reading: detail.work.reading) == nil
                    {
                        recordedPuts.append(Put(slug: slug, body: body, status: 404))
                        return (404, "")
                    }
                }
                let held = positions[slug] ?? [:]
                let cleared = clearedBySlug[slug]
                let ordered = held.map { (edition: $0.key, position: $0.value) }
                    .sorted { $0.position.order > $1.position.order }
                if checkedSaves {
                    let thisPos = held[body.edition]
                    let newest = ordered.first
                    let overtaken = nextPutOvertakenSlugs.remove(slug) != nil
                    // Row 1: retry of a save that already landed.
                    if let thisPos, let putSave = body.save, thisPos.save == putSave {
                        recordedPuts.append(Put(slug: slug, body: body, status: 204))
                        return (204, "")
                    }
                    let clearUnknown: Bool = {
                        switch (body.knewClear, cleared) {
                        case (.id(let known), .some(let stored)):
                            return known != stored
                        case (.null, .some):
                            return true
                        default:
                            return false
                        }
                    }()
                    if let knew = body.knew {
                        if clearUnknown {
                            recordedPuts.append(Put(slug: slug, body: body, status: 409))
                            return (409, encodePositionsJSON(ordered, cleared: cleared))
                        }
                        func knows(_ edition: String, _ id: String) -> Bool {
                            knew[edition]?.contains(id) ?? false
                        }
                        // Row 2: this edition's position is unknown.
                        if let thisPos, let thisSave = thisPos.save, !knows(body.edition, thisSave) {
                            recordedPuts.append(Put(slug: slug, body: body, status: 409))
                            return (409, encodePositionsJSON(ordered, cleared: cleared))
                        }
                        // Row 3: cleared in this edition or everywhere.
                        let clearedThis = thisPos == nil && !(knew[body.edition]?.isEmpty ?? true)
                        let clearedAll = ordered.isEmpty && knew.values.contains { !$0.isEmpty }
                        if clearedThis || clearedAll {
                            recordedPuts.append(Put(slug: slug, body: body, status: 409))
                            return (409, encodePositionsJSON(ordered, cleared: cleared))
                        }
                        // Row 4: newest position is an unknown position in another edition.
                        if let newest,
                           newest.edition != body.edition,
                           let newestSave = newest.position.save,
                           !knows(newest.edition, newestSave)
                        {
                            recordedPuts.append(Put(slug: slug, body: body, status: 409))
                            return (409, encodePositionsJSON(ordered, cleared: cleared))
                        }
                        // Row 5: overtaken by a later write or mark.
                        if overtaken {
                            let newestKnown = newest.map { n in n.position.save.map { knows(n.edition, $0) } ?? true } ?? false
                            if ordered.isEmpty || !newestKnown {
                                recordedPuts.append(Put(slug: slug, body: body, status: 409))
                                return (409, encodePositionsJSON(ordered, cleared: cleared))
                            }
                        }
                    } else if clearUnknown || (body.save != nil && overtaken) {
                        recordedPuts.append(Put(slug: slug, body: body, status: 409))
                        return (409, encodePositionsJSON(ordered, cleared: cleared))
                    }
                }
                let order = nextOrder
                nextOrder += 1
                let resolvedSave: String? = checkedSaves ? (body.save ?? PositionSaveID.generate()) : nil
                recordedPuts.append(Put(slug: slug, body: body, status: 204, didWrite: true))
                let previous = held[body.edition]
                let newestFinish = ordered.first.flatMap { entry -> String? in
                    entry.edition != body.edition && entry.position.isCompleted ? entry.edition : nil
                }
                if let previous {
                    recordedOverwrites.append(Overwrite(
                        slug: slug,
                        edition: body.edition,
                        oldSlot: previous.slot,
                        oldFinish: previous.isCompleted,
                        newSlot: body.slot,
                        newFinish: body.end != nil,
                        eclipsedOtherEditionFinish: newestFinish,
                        hadPrevious: true
                    ))
                } else if let newestFinish {
                    recordedOverwrites.append(Overwrite(
                        slug: slug,
                        edition: body.edition,
                        oldSlot: ordered.first?.position.slot ?? 0,
                        oldFinish: false,
                        newSlot: body.slot,
                        newFinish: body.end != nil,
                        eclipsedOtherEditionFinish: newestFinish,
                        hadPrevious: false
                    ))
                }
                positions[slug, default: [:]][body.edition] = StoredPosition(
                    slot: body.slot,
                    updated: usePreciseStamps ? Self.preciseStamp(clock()) : Self.stamp(clock()),
                    isCompleted: body.end != nil,
                    save: resolvedSave,
                    order: order
                )
                return (204, "")
            }
            if outcome.status == 404 {
                return respond(url, 404)
            }
            if outcome.status == 409 {
                return respond(url, 409, outcome.json)
            }
            switch lock.withLock({ unansweredRoutes[route] }) {
            case .failure(let code):
                throw URLError(code)
            case .gateway(let status):
                return respond(url, status)
            case nil:
                return respond(url, 204)
            }
        default:
            return respond(url, 404)
        }
    }

    private func respond(_ url: URL, _ status: Int, _ json: String = "") -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
    }

    /// The server's own format: UTC, whole seconds.
    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    static func preciseStamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    private static let booksOnlySidecar = """
    {
      "taiyaku": 1,
      "work": { "title": "Work", "reading": "ltr" },
      "editions": {
        "raw": {
          "label": "Raw",
          "members": [{ "path": "raw.epub", "sha256": "book-raw", "pages": 200 }],
          "spreads": [],
          "book": true
        },
        "en": {
          "label": "English",
          "members": [{ "path": "en.epub", "sha256": "book-en", "pages": 200 }],
          "spreads": [],
          "book": true
        }
      },
      "hub": "raw",
      "alignments": []
    }
    """

    private static let sidecar = """
    {
      "taiyaku": 1,
      "work": { "title": "Work", "reading": "rtl" },
      "editions": {
        "raw": {
          "label": "Raw",
          "members": [{ "path": "raw.cbz", "sha256": "comic", "pages": 200 }],
          "spreads": []
        },
        "en": {
          "label": "English",
          "members": [{ "path": "en.cbz", "sha256": "english", "pages": 200 }],
          "spreads": []
        },
        "novel": {
          "label": "Novel",
          "members": [{ "path": "novel.epub", "sha256": "book", "pages": 200 }],
          "spreads": [],
          "book": true
        }
      },
      "hub": "raw",
      "alignments": []
    }
    """
}

private final class RouteLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var routes: [String] { lock.withLock { recorded } }

    func append(_ route: String) { lock.withLock { recorded.append(route) } }
}

extension ReaderProgressSession {
    /// Turns to a page with a gesture that begins now.
    func readerMoved(to progress: ReadingProgress) {
        readerMoved(to: progress, began: ProcessInfo.processInfo.systemUptime)
    }
}

extension ReaderPositionGate {
    /// Turns to a page with a gesture that begins after any offer appeared.
    mutating func moved(to progress: ReadingProgress) -> Action {
        moved(to: progress, began: .infinity)
    }
}

@Suite("Progress sync", .serialized)
@MainActor
struct ProgressSyncTests {
    let server: ProgressServerStub
    private let database: DatabaseManager
    private let ephemeralDefaults: EphemeralUserDefaults
    private var userDefaults: UserDefaults { ephemeralDefaults.defaults }
    let env: AppEnvironment
    private let source: Source

    /// When the device last wrote a position, unless a test says otherwise.
    let localTime = Date(timeIntervalSince1970: 1_797_000_000.6)

    init() throws {
        try self.init(checkedSaves: false)
    }

    init(checkedSaves: Bool) throws {
        try self.init(
            server: ProgressServerStub(checkedSaves: checkedSaves),
            database: DatabaseManager.inMemory(),
            ephemeralDefaults: EphemeralUserDefaults()
        )
    }

    private init(server: ProgressServerStub, database: DatabaseManager, ephemeralDefaults: EphemeralUserDefaults) throws {
        self.server = server
        self.database = database
        self.ephemeralDefaults = ephemeralDefaults
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        env = AppEnvironment(
            database: database,
            userDefaults: ephemeralDefaults.defaults,
            urlSession: URLSession(configuration: config),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        source = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(server.host)")!)
        try env.catalogStore.upsertSources([source])
    }

    /// The same device after iOS has ended the app, which leaves only what was saved.
    func relaunched() throws -> ProgressSyncTests {
        try ProgressSyncTests(server: server, database: database, ephemeralDefaults: ephemeralDefaults)
    }

    func addVolume(
        _ slug: String,
        edition key: String = "raw",
        mediaKind: MediaKind = .comic,
        otherComics: [String] = [],
        otherKind: MediaKind = .comic,
        withNovel: Bool = false,
        pageCount: Int = 200,
        from otherSource: Source? = nil
    ) throws -> Volume {
        let source = otherSource ?? source
        let id = TaiyakuClient.volumeID(sourceID: source.id, slug: slug)
        func edition(_ key: String, _ mediaKind: MediaKind, isDefault: Bool) -> Edition {
            Edition(
                id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: key),
                key: key,
                label: key,
                pageCount: pageCount,
                isDefault: isDefault,
                mediaKind: mediaKind,
                volumeID: id
            )
        }
        let editions = [edition(key, mediaKind, isDefault: true)]
            + otherComics.map { edition($0, otherKind, isDefault: false) }
            + (withNovel ? [edition("novel", .epub, isDefault: false)] : [])
        let series = Series(id: "home:series:\(slug)", sourceID: source.id, title: slug, volumeCount: 1, unreadCount: 1)
        let volume = Volume(
            id: id,
            sourceID: source.id,
            seriesID: series.id,
            title: slug,
            mediaKind: mediaKind,
            editions: editions
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: editions,
            pruneMissing: false
        )
        env.reloadFromStore()
        return volume
    }

    func savePending(
        _ volume: Volume,
        edition: String? = nil,
        page: Int,
        isCompleted: Bool = false,
        at date: Date? = nil,
        locator: BookLocator? = nil
    ) throws {
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: volume.id,
                editionKey: edition ?? volume.editions[0].key,
                pageIndex: page,
                totalPages: 200,
                isCompleted: isCompleted,
                updatedAt: date ?? localTime,
                bookLocator: locator
            ),
            needsSync: true
        )
    }

    func stored(_ volume: Volume, edition: String? = nil) throws -> ReadingProgress? {
        try env.progressStore.fetchProgress(volumeID: volume.id, editionKey: edition ?? volume.editions[0].key)
    }

    @Test("A position read offline does not replace a newer one on the server")
    func testPendingFlushKeepsNewerServerPosition() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))

        await env.syncPendingProgress()

        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == 150)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(env.continueReading.first?.progress?.pageIndex == 150)
    }

    @Test("A position read offline replaces an older one on the server")
    func testPendingFlushSendsPositionNewerThanServer() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 150)
        server.hold(slug: "vol-1", slot: 10, updated: localTime.addingTimeInterval(-3_600))

        await env.syncPendingProgress()

        #expect(server.puts.map(\.body.slot) == [150])
        #expect(try stored(volume)?.pageIndex == 150)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A pending position waits when the server cannot say what it holds")
    func testPendingFlushWaitsWhenServerPositionIsUnknown() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        server.setFailing(["GET /api/works/vol-1/progress"])

        await env.syncPendingProgress()

        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [10])
    }

    @Test("Positions that wait when their source moves are kept for its new address", arguments: [
        "GET /api/works/vol-1", "GET /api/works/vol-1/progress", "PUT /api/works/vol-1/progress",
    ], [false, true])
    func testMoveKeepsPositionsWaiting(slowRoute: String, sameHost: Bool) async throws {
        let newServer = ProgressServerStub()
        server.share(with: newServer, at: "/new")
        let volumes = [try addVolume("vol-1"), try addVolume("vol-2")]
        try savePending(volumes[0], page: 10)
        try savePending(volumes[1], page: 20)

        let (asked, continuation) = AsyncStream<String>.makeStream()
        let allowAnswer = DispatchSemaphore(value: 0)
        server.setOnRequest { route in
            continuation.yield(route)
            if route == slowRoute {
                _ = allowAnswer.wait(timeout: .now() + 5)
            }
        }
        let flush = Task { await env.syncPendingProgress() }
        for await route in asked where route == slowRoute { break }

        let moved = try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: source.name,
            baseURL: URL(string: sameHost ? "https://\(server.host)/new" : "https://\(newServer.host)")!,
            sourceCredentials: nil
        )
        let newRoutes = RouteLog()
        newServer.setOnRequest { newRoutes.append($0) }
        let refresh = Task { try? await env.refreshSource(moved) }
        while !env.isRefreshing { await Task.yield() }
        let oldRoutes = RouteLog()
        server.setOnRequest { oldRoutes.append($0) }
        allowAnswer.signal()
        await flush.value
        await refresh.value

        #expect(oldRoutes.routes.isEmpty)
        #expect(newServer.puts.map(\.body.slot).sorted() == [10, 20])
        // What the old server said about a volume is not used to write to the new one.
        #expect(newRoutes.routes.contains("GET /api/works/vol-1"))
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A pending flush does not resend a row that was replaced and synced while it ran")
    func testPendingFlushSkipsRowSyncedWhileItRan() async throws {
        let first = try addVolume("vol-1")
        let second = try addVolume("vol-2")
        try savePending(first, page: 3)
        try savePending(second, page: 20, at: localTime.addingTimeInterval(1))
        // With a server clock behind the device's, the server's copy never looks newer.
        server.setClock { Date(timeIntervalSince1970: 1_000) }

        let (firstPutStarted, continuation) = AsyncStream<Void>.makeStream()
        let allowFirstPut = DispatchSemaphore(value: 0)
        server.setOnRequest { route in
            guard route == "PUT /api/works/vol-1/progress" else { return }
            continuation.yield()
            _ = allowFirstPut.wait(timeout: .now() + 5)
        }

        let flush = Task { await env.syncPendingProgress() }
        var started = firstPutStarted.makeAsyncIterator()
        _ = await started.next()

        env.saveProgress(
            ReadingProgress(
                volumeID: second.id,
                editionKey: "raw",
                pageIndex: 199,
                totalPages: 200,
                isCompleted: true,
                updatedAt: localTime.addingTimeInterval(60)
            ),
            sourceID: source.id,
            seriesID: second.seriesID,
            debounceSync: false
        )
        await env.waitForPendingProgressSyncs()
        allowFirstPut.signal()
        await flush.value

        let sent = server.puts.filter { $0.slug == "vol-2" }
        #expect(sent.map(\.body.slot) == [199])
        #expect(sent.last?.body.end != nil)
        #expect(try stored(second)?.isCompleted == true)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Finishing a volume is sent as finished, or kept until it can be")
    func testCompletionWaitsForWorkDetail() async throws {
        let volume = try addVolume("vol-1")
        server.setFailing(["GET /api/works/vol-1"])

        env.markVolume(volume, completed: true)
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.isCompleted) == [true])

        server.setFailing([])
        await env.syncPendingProgress()

        #expect(server.puts.map(\.body.slot) == [199])
        #expect(server.puts.last?.body.end != nil)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Reopening a book keeps the exact place when the server only holds this device's own position")
    func testReopeningBookKeepsExactLocatorForOwnPosition() async throws {
        let volume = try addVolume("novel-1", edition: "novel", mediaKind: .epub)
        let locator = BookLocator(chapterIndex: 5, chapterProgress: 0, bookProgress: 0.5)
        try savePending(volume, page: 100, locator: locator)
        // 0.5 of 200 text blocks is slot 100, stamped a second after the local write.
        server.hold(slug: "novel-1", edition: "novel", slot: 100, updated: localTime.addingTimeInterval(1))

        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)

        #expect(prepared.resolvedBookLocator == locator)
        #expect(!prepared.didAdoptRemoteProgress)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Reopening a book follows a newer position from another device")
    func testReopeningBookFollowsNewerServerPosition() async throws {
        let volume = try addVolume("novel-1", edition: "novel", mediaKind: .epub)
        try savePending(volume, page: 100, locator: BookLocator(chapterIndex: 5, chapterProgress: 0, bookProgress: 0.5))
        server.hold(slug: "novel-1", edition: "novel", slot: 101, updated: localTime.addingTimeInterval(1))

        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)

        #expect(prepared.didAdoptRemoteProgress)
        #expect(prepared.resolvedBookLocator?.chapterIndex == 0)
        #expect(prepared.resolvedPageIndex == 101)
    }

    @Test("A pending position the server already holds is settled without losing the exact place")
    func testPendingFlushSettlesPositionServerAlreadyHolds() async throws {
        let volume = try addVolume("novel-1", edition: "novel", mediaKind: .epub)
        let locator = BookLocator(chapterIndex: 5, chapterProgress: 0, bookProgress: 0.5)
        try savePending(volume, page: 100, locator: locator)
        server.hold(slug: "novel-1", edition: "novel", slot: 100, updated: localTime.addingTimeInterval(1))

        await env.syncPendingProgress()

        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.bookLocator == locator)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    // MARK: - An open reader and another device

    /// Opens a reader on `volume` that shows `page` once the server has answered.
    private func openReader(
        _ volume: Volume,
        edition: String? = nil,
        at page: Int
    ) async throws -> ReaderProgressSession {
        let session = env.makeReaderSession(volume: volume, editionKey: edition)
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            preferredMediaKind: session.preferredMediaKind
        )
        reader.show(turn(volume, edition: edition, to: page))
        reader.opened(with: prepared)
        await env.waitForPendingProgressSyncs()
        return reader
    }

    /// A reader moved from page 10 to page 11 before the server answered that another device is on 150.
    private func openReaderMovedBeforeAnswer(_ volume: Volume) async throws -> ReaderProgressSession {
        try savePending(volume, page: 10)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))

        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        return reader
    }

    /// A reader that was turned from page 10 to page 11 and closed while the server, which has page 150 from
    /// another device, could not be read.
    private func closeReaderWithoutAnswer(_ volume: Volume) async throws {
        try savePending(volume, page: 10)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        server.setFailing(["GET /api/works/vol-1/progress"])

        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        reader.close()
        await settleSyncs(reader)
        server.setFailing([])
    }

    func turn(
        _ volume: Volume,
        edition: String? = nil,
        to page: Int,
        locator: BookLocator? = nil
    ) -> ReadingProgress {
        ReadingProgress(
            volumeID: volume.id,
            editionKey: edition ?? volume.editions[0].key,
            pageIndex: page,
            totalPages: 200,
            updatedAt: Date(),
            bookLocator: locator
        )
    }

    /// Runs everything that could still send a position.
    func settleSyncs(_ reader: ReaderProgressSession) async {
        while let check = reader.serverCheck {
            await check.value
        }
        await env.waitForPendingProgressSyncs()
        await env.syncPendingProgress()
    }

    @Test("A page turned before the server answers is held while its position is offered")
    func testTurnBeforeAnswerOffersServerPosition() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)
        await settleSyncs(reader)

        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == 150)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Accepting the offer goes to the server's position and sends nothing")
    func testAcceptingOfferSendsNothing() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)

        #expect(reader.acceptOffer()?.pageIndex == 150)
        await settleSyncs(reader)
        #expect(reader.offer == nil)
        #expect(server.puts.isEmpty)

        reader.readerMoved(to: turn(volume, to: 151))
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.slot) == [151])
    }

    @Test("Dismissing the offer saves and sends the place on screen")
    func testDismissingOfferSendsLocalPlace() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)

        reader.dismissOffer()
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [11])
        #expect(try stored(volume)?.pageIndex == 11)
    }

    @Test("Turning a further page passes the offer and sends that page")
    func testFurtherTurnPassesOffer() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)

        reader.readerMoved(to: turn(volume, to: 12))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [12])
        #expect(try stored(volume)?.pageIndex == 12)
    }

    @Test("Closing with the offer unanswered leaves the server's position standing")
    func testClosingUnansweredKeepsServerPosition() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)

        reader.close()
        await settleSyncs(reader)

        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == 150)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Closing before the server answers still leaves its newer position standing")
    func testClosingBeforeAnswerKeepsServerPosition() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))

        reader.close()
        await settleSyncs(reader)

        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == 150)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(env.continueReading.first?.progress?.pageIndex == 150)
    }

    @Test("Closing while the server cannot answer keeps the turn pending and unsent")
    func testClosingWithoutAnswerKeepsTurnPending() async throws {
        let volume = try addVolume("vol-1")
        server.setFailing(["GET /api/works/vol-1/progress"])
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.close()
        await settleSyncs(reader)

        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])

        server.setFailing([])
        await env.syncPendingProgress()
        #expect(server.puts.map(\.body.slot) == [11])
    }

    @Test("Reopening at once does not mistake the last reader's held turn for a settled place")
    func testReopeningWhileClosingKeepsServerPosition() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let first = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        first.open()
        first.readerMoved(to: turn(volume, to: 11))
        first.close()

        let second = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        second.open()
        second.readerMoved(to: turn(volume, to: 12))
        second.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await settleSyncs(first)

        #expect(second.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    @Test("A page turned before the server answers is sent when the server holds nothing newer")
    func testTurnBeforeAnswerIsSentOverOlderPosition() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 5, updated: localTime.addingTimeInterval(-3_600))
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        #expect(server.puts.isEmpty)
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [11])

        // The reader has settled, so the next page goes out without asking.
        server.setFailing(["GET /api/works/vol-1/progress"])
        reader.readerMoved(to: turn(volume, to: 12))
        await env.waitForPendingProgressSyncs()
        #expect(server.puts.map(\.body.slot) == [11, 12])
    }

    @Test("An unmoved reader follows the server without an offer")
    func testUnmovedReaderFollowsServer() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        reader.opened(with: prepared)
        await settleSyncs(reader)

        #expect(prepared.resolvedPageIndex == 150)
        #expect(reader.offer == nil)
        #expect(!reader.hasMoved)
        #expect(server.puts.isEmpty)
    }

    @Test("A page turned after coming back is held when another device has read on")
    func testReturningOffersPositionFromAnotherDevice() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.slot) == [10])

        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(3_600))
        reader.sceneReturnedToForeground()
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)

        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.map(\.body.slot) == [10])
        #expect(try stored(volume)?.pageIndex == 150)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        reader.dismissOffer()
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.slot) == [10, 11])
    }

    @Test("Coming back to a reader that has not been moved offers, and keeps its page when dismissed")
    func testReturningToUnmovedReaderOffers() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 7)

        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 150, updated: Date())
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)

        reader.dismissOffer()
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.slot) == [7])
    }

    @Test("Coming back when nothing has changed sends the next page as usual")
    func testReturningWithoutNewerPositionSends() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        await settleSyncs(reader)

        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [10, 11])
    }

    @Test("This device's own last place is not offered back when the server's clock runs ahead")
    func testOwnPositionIsNotOffered() async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(60) }
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        await settleSyncs(reader)

        server.setFailing(["PUT /api/works/vol-1/progress"])
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)
        server.setFailing([])

        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [10, 11])
    }

    @Test("Turns stay pending while the server cannot say what it holds, and the next one asks again")
    func testFailedReadKeepsTurnsPending() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        await settleSyncs(reader)

        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(1))
        server.setFailing(["GET /api/works/vol-1/progress"])
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [10])
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])

        server.setFailing([])
        reader.readerMoved(to: turn(volume, to: 12))
        await settleSyncs(reader)

        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.map(\.body.slot) == [10])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A turn held in one edition is not sent over a newer position when the reader changes edition")
    func testHeldTurnInOtherEditionIsCompared() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        await settleSyncs(reader)

        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(1))
        server.setFailing(["GET /api/works/vol-1/progress"])
        reader.sceneReturnedToForeground()
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)
        server.setFailing([])

        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        reader.readerMoved(to: turn(volume, edition: "en", to: 12))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.edition) == ["raw", "en"])
        #expect(try stored(volume)?.pageIndex == 150)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Marking a volume read while a closed reader still waits for the server is kept")
    func testMarkingVolumeOutlastsClosingReader() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.close()
        env.markVolume(volume, completed: true)
        await settleSyncs(reader)

        #expect(server.puts.map(\.body.slot) == [199])
        #expect(try stored(volume)?.isCompleted == true)
    }

    @Test("A pending flush compares a held turn with the settled place, not with the turn")
    func testPendingFlushDoesNotSendHeldTurn() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))

        await env.syncPendingProgress()

        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])
    }

    @Test("A send scheduled before the app left does not replace a newer position when it wakes")
    func testScheduledSendAsksFirstAfterLeaving() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(1))
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.isEmpty)

        reader.sceneReturnedToForeground()
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    @Test("A page turned just before leaving is still sent when nothing newer is on the server")
    func testLastTurnBeforeLeavingIsSent() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        reader.sceneLeftForeground()
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.map(\.body.slot) == [10])
    }

    @Test("Finishing the volume while the offer is open is sent, and closing does not undo it")
    func testFinishingVolumeSettlesOffer() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)

        env.completeVolumeForHandoff(
            volume: volume,
            editionKey: "raw",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )
        reader.close()
        await settleSyncs(reader)

        #expect(server.puts.map(\.body.slot) == [199])
        #expect(try stored(volume)?.isCompleted == true)
    }

    @Test("Finishing the volume before the server answers is kept over its position")
    func testFinishingVolumeBeforeAnswer() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 199))

        env.completeVolumeForHandoff(
            volume: volume,
            editionKey: "raw",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )
        reader.close()
        await settleSyncs(reader)

        #expect(server.puts.map(\.body.slot) == [199])
        #expect(try stored(volume)?.isCompleted == true)
    }

    @Test("A book is offered the place another device reached")
    func testReturningToBookOffersServerPosition() async throws {
        let volume = try addVolume("novel-1", edition: "novel", mediaKind: .epub)
        let reader = try await openReader(volume, at: 0)
        let place = BookLocator(chapterIndex: 2, chapterProgress: 0.4, bookProgress: 0.25)
        reader.readerMoved(to: turn(volume, to: 50, locator: place))
        await settleSyncs(reader)

        reader.sceneLeftForeground()
        server.hold(slug: "novel-1", edition: "novel", slot: 150, updated: Date().addingTimeInterval(1))
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)

        #expect(reader.offer?.bookLocator?.bookProgress == 150.0 / 199.0)
        #expect(server.puts.count == 1)

        reader.dismissOffer()
        await settleSyncs(reader)
        #expect(server.puts.count == 2)
        #expect(try stored(volume)?.bookLocator == place)
    }

    // MARK: - Positions the opening did not ask about

    @Test("Opening a comic does not send the same work's pending book position over a newer one")
    func testOpeningComicKeepsNewerBookPosition() async throws {
        let volume = try addVolume("vol-1", withNovel: true)
        try savePending(volume, edition: "novel", page: 20)
        server.hold(slug: "vol-1", edition: "novel", slot: 150, updated: localTime.addingTimeInterval(3_600))

        _ = try await openReader(volume, edition: "raw", at: 0)

        #expect(server.puts.isEmpty)
        #expect(try stored(volume, edition: "novel")?.pageIndex == 150)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Opening a comic sends the same work's pending book position when the server has nothing newer")
    func testOpeningComicSendsBookPosition() async throws {
        let volume = try addVolume("vol-1", withNovel: true)
        try savePending(volume, edition: "novel", page: 20)
        server.hold(slug: "vol-1", edition: "novel", slot: 5, updated: localTime.addingTimeInterval(-3_600))

        _ = try await openReader(volume, edition: "raw", at: 0)

        #expect(server.puts.map(\.body.slot) == [20])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("This device's own position is not offered when the work detail cannot be read")
    func testOwnPositionIsNotOfferedWithoutWorkDetail() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        server.hold(slug: "vol-1", slot: 10, updated: localTime.addingTimeInterval(1))
        server.setFailing(["GET /api/works/vol-1"])

        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))

        #expect(reader.offer == nil)
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])
    }

    @Test("Reopening a book keeps the exact place when the work detail cannot be read")
    func testReopeningBookKeepsExactLocatorWithoutWorkDetail() async throws {
        let volume = try addVolume("novel-1", edition: "novel", mediaKind: .epub)
        let locator = BookLocator(chapterIndex: 5, chapterProgress: 0, bookProgress: 0.5)
        try savePending(volume, page: 100, locator: locator)
        server.hold(slug: "novel-1", edition: "novel", slot: 100, updated: localTime.addingTimeInterval(1))
        server.setFailing(["GET /api/works/novel-1"])

        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)

        #expect(prepared.resolvedBookLocator == locator)
        #expect(try stored(volume)?.bookLocator == locator)
    }

    @Test("A turn waits when the positions can be read but the work detail cannot")
    func testTurnWaitsWithoutWorkDetail() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        server.setFailing(["GET /api/works/vol-1"])
        let reader = try await openReader(volume, at: 10)
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])

        server.setFailing([])
        reader.readerMoved(to: turn(volume, to: 12))
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    @Test("A server position with a time that cannot be read is neither followed nor overwritten")
    func testUnreadableServerTimeIsUnknown() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, stamp: "yesterday")

        await env.syncPendingProgress()
        #expect(server.puts.isEmpty)

        let reader = try await openReader(volume, at: 10)
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])
    }

    @Test("Trying again after an opening without an answer follows the server without an offer")
    func testRetriedOpeningFollowsServer() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        server.setFailing(["GET /api/works/vol-1/progress"])
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))

        server.setFailing([])
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        reader.show(turn(volume, to: 150))
        reader.opened(with: prepared)
        reader.readerMoved(to: turn(volume, to: 151))
        await settleSyncs(reader)

        #expect(prepared.resolvedPageIndex == 150)
        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [151])
        #expect(try stored(volume)?.pageIndex == 151)
    }

    @Test("A new volume's first pages are not offered back once a pending flush has sent them")
    func testFirstPagesAreNotOfferedBack() async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(60) }
        server.setFailing(["GET /api/works/vol-1/progress"])
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 5))
        while let check = reader.serverCheck {
            await check.value
        }
        server.setFailing([])
        await env.syncPendingProgress()
        #expect(server.puts.map(\.body.slot) == [5])

        reader.readerMoved(to: turn(volume, to: 6))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [5, 6])
        #expect(try stored(volume)?.pageIndex == 6)
    }

    // MARK: - Leaving the foreground at an awkward moment

    /// A reader whose offer of page 150 was open while another device read on to page 160.
    private func returnToOpenOffer(_ volume: Volume) async throws -> ReaderProgressSession {
        let reader = try await openReaderMovedBeforeAnswer(volume)
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 160, updated: Date().addingTimeInterval(5))
        reader.sceneReturnedToForeground()
        return reader
    }

    @Test("Accepting the offer before the server is read again does not send the next page over a newer one")
    func testAcceptingOfferBeforeReadingAgain() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await returnToOpenOffer(volume)

        #expect(reader.acceptOffer()?.pageIndex == 150)
        reader.readerMoved(to: turn(volume, to: 151))
        await settleSyncs(reader)

        #expect(server.puts.isEmpty)
        #expect(reader.offer?.pageIndex == 160)
        #expect(try stored(volume)?.pageIndex == 160)
    }

    @Test("Passing or dismissing the offer before the server is read again does not send over a newer position")
    func testPassingOfferBeforeReadingAgain() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await returnToOpenOffer(volume)
        reader.readerMoved(to: turn(volume, to: 12))
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)
        #expect(reader.offer?.pageIndex == 160)

        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 170, updated: Date().addingTimeInterval(10))
        reader.sceneReturnedToForeground()
        reader.dismissOffer()
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)
        #expect(reader.offer?.pageIndex == 170)

        reader.dismissOffer()
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.slot) == [12])
    }

    @Test("An offer answered after the server could not be read again still asks before sending")
    func testAnsweringOfferAfterFailedRead() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 160, updated: Date().addingTimeInterval(5))
        server.setFailing(["GET /api/works/vol-1/progress"])
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)

        server.setFailing([])
        #expect(reader.acceptOffer()?.pageIndex == 150)
        reader.readerMoved(to: turn(volume, to: 151))
        await settleSyncs(reader)

        #expect(server.puts.isEmpty)
        #expect(reader.offer?.pageIndex == 160)
    }

    @Test("Coming back to an offer that still stands keeps it, and accepting it does not bring it back")
    func testReturningToStandingOffer() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)
        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)

        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        #expect(reader.acceptOffer()?.pageIndex == 150)
        reader.readerMoved(to: turn(volume, to: 151))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [151])
    }

    @Test("An answer from before the app left does not settle the opening")
    func testReturningWhileOpeningAsksAgain() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        let stale = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(1))
        reader.sceneReturnedToForeground()
        reader.show(turn(volume, to: 10))
        reader.opened(with: stale)
        await settleSyncs(reader)

        #expect(server.puts.isEmpty)
        #expect(reader.offer?.pageIndex == 150)
    }

    @Test("Coming back asks again after an opening that finished in the background")
    func testOpeningFinishedInBackground() async throws {
        let volume = try addVolume("vol-1")
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.sceneLeftForeground()
        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        reader.show(turn(volume, to: 0))
        reader.opened(with: prepared)
        await settleSyncs(reader)

        server.hold(slug: "vol-1", slot: 150, updated: Date())
        reader.sceneReturnedToForeground()
        reader.readerMoved(to: turn(volume, to: 1))
        await settleSyncs(reader)

        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    @Test("Coming back asks again when the last answer arrived in the background")
    func testAnswerArrivedInBackground() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        reader.sceneLeftForeground()
        await settleSyncs(reader)

        server.hold(slug: "vol-1", slot: 150, updated: Date())
        reader.sceneReturnedToForeground()
        reader.readerMoved(to: turn(volume, to: 1))
        await settleSyncs(reader)

        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    @Test("A send still waiting when the offer is accepted does not go out")
    func testAcceptingOfferDropsWaitingSend() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        env.progressSyncDebounceInterval = .milliseconds(300)
        reader.readerMoved(to: turn(volume, to: 10))
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(1))
        reader.sceneReturnedToForeground()
        while let check = reader.serverCheck {
            await check.value
        }

        #expect(reader.acceptOffer()?.pageIndex == 150)
        await env.waitForPendingProgressSyncs()
        #expect(server.puts.isEmpty)
    }

    @Test("A position whose answer was lost is still recognised as this device's own")
    func testUnansweredPositionIsNotAdopted() async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(60) }
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        await env.waitForPendingProgressSyncs()
        server.setUnanswered(["PUT /api/works/vol-1/progress"])
        reader.readerMoved(to: turn(volume, to: 11))
        await env.waitForPendingProgressSyncs()
        server.setUnanswered([])

        reader.readerMoved(to: turn(volume, to: 12))
        reader.sceneLeftForeground()
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.map(\.body.slot) == [10, 11, 12])
        #expect(try stored(volume)?.pageIndex == 12)
    }

    @Test(
        "A place the server took is this device's own although its answer and the next turn were lost",
        arguments: [
            LostAnswer.failure(.cancelled), .failure(.timedOut), .failure(.networkConnectionLost),
            .gateway(502), .gateway(504),
        ]
    )
    func testPositionBeforeLostTurnIsNotOffered(loss: LostAnswer) async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(60) }
        let reader = try await openReader(volume, at: 0)
        server.setUnanswered(["PUT /api/works/vol-1/progress"], by: loss)
        reader.readerMoved(to: turn(volume, to: 10))
        await env.waitForPendingProgressSyncs()
        server.setFailing(["PUT /api/works/vol-1/progress"])
        reader.readerMoved(to: turn(volume, to: 11))
        await env.waitForPendingProgressSyncs()

        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        while let check = reader.serverCheck {
            await check.value
        }

        #expect(server.puts.map(\.body.slot) == [10])
        #expect(reader.offer == nil)
        #expect(try stored(volume)?.pageIndex == 11)
    }

    @Test("A place whose answer was lost is not sent again once the server is found to hold it")
    func testPlaceTheServerHoldsIsNotSentAgain() async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(2) }
        let reader = try await openReader(volume, at: 0)
        server.setUnanswered(["PUT /api/works/vol-1/progress"])
        reader.readerMoved(to: turn(volume, to: 10))
        await env.waitForPendingProgressSyncs()
        server.setUnanswered([])

        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)

        #expect(server.puts.map(\.body.slot) == [10])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A place the server refused is offered when another device reads to it")
    func testRefusedPlaceFromAnotherDeviceIsOffered() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        server.setFailing(["PUT /api/works/vol-1/progress"])
        for page in [10, 11] {
            reader.readerMoved(to: turn(volume, to: page))
            await env.waitForPendingProgressSyncs()
        }
        reader.sceneLeftForeground()
        server.setFailing([])
        server.hold(slug: "vol-1", slot: 10, updated: Date().addingTimeInterval(5))
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)

        #expect(reader.offer?.pageIndex == 10)
        #expect(server.puts.isEmpty)
    }

    @Test(
        "This device's own places are the last confirmed one and the latest whose answers were lost",
        arguments: [(5, false), (10, true), (30, false)]
    )
    func testOwnPlacesAreBounded(slot: Int, isOffered: Bool) async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 5))
        await env.waitForPendingProgressSyncs()
        server.setUnanswered(["PUT /api/works/vol-1/progress"])
        for page in 10...31 {
            reader.readerMoved(to: turn(volume, to: page))
            await env.waitForPendingProgressSyncs()
        }
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: slot, updated: Date().addingTimeInterval(5))
        reader.sceneReturnedToForeground()
        while let check = reader.serverCheck {
            await check.value
        }

        #expect((reader.offer?.pageIndex == slot) == isOffered)
    }

    @Test("Another device going back to a place sent before the last confirmed one is offered")
    func testPlaceBeforeConfirmedOneIsOffered() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        server.setUnanswered(["PUT /api/works/vol-1/progress"])
        reader.readerMoved(to: turn(volume, to: 10))
        await env.waitForPendingProgressSyncs()
        server.setUnanswered([])
        reader.readerMoved(to: turn(volume, to: 11))
        await env.waitForPendingProgressSyncs()

        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 10, updated: Date().addingTimeInterval(5))
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)

        #expect(reader.offer?.pageIndex == 10)
    }

    @Test("Another device going back to a place this one once sent is offered")
    func testOwnOldPositionFromAnotherDeviceIsOffered() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        await settleSyncs(reader)
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(5))
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)
        #expect(reader.acceptOffer()?.pageIndex == 150)

        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 10, updated: Date().addingTimeInterval(10))
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)

        #expect(reader.offer?.pageIndex == 10)
    }

    @Test("A reader that changes edition while the server is asked is compared in the new edition")
    func testChangingEditionDuringCheckAsksAgain() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: Date())
        reader.sceneReturnedToForeground()
        reader.readerMoved(to: turn(volume, edition: "en", to: 1))
        await settleSyncs(reader)

        #expect(reader.offer?.editionKey == "en")
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    @Test("An answer still on its way when an opening starts again is not taken for the edition changed to")
    func testChangingEditionDuringSecondOpeningIgnoresCheck() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        server.hold(slug: "vol-1", slot: 140, updated: localTime)
        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: localTime)
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.openedWithoutAnswer()
        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()

        let check = try #require(reader.serverCheck)
        reader.open()
        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        await check.value
        #expect(reader.offer == nil)

        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await settleSyncs(reader)
        #expect(reader.offer?.editionKey == "en")
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    @Test("An answer still on its way when an opening starts again does not replace the offer that opening makes")
    func testSecondOpeningInOtherEditionIgnoresCheck() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        try savePending(volume, page: 20)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        server.hold(slug: "vol-1", slot: 140, updated: localTime.addingTimeInterval(10))
        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: localTime.addingTimeInterval(20))
        let session = env.makeReaderSession(volume: volume, landAtEnd: true)
        #expect(session.initialEditionKey == "raw")
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        reader.openedWithoutAnswer()
        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()

        let check = try #require(reader.serverCheck)
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitPage: session.explicitPage
        )
        #expect(prepared.resolvedEditionKey == "en")
        reader.show(turn(volume, edition: "en", to: 199))
        reader.opened(with: prepared)
        await check.value
        await settleSyncs(reader)

        #expect(reader.offer?.editionKey == "en")
        #expect(reader.offer?.pageIndex == 150)
    }

    @Test("Trying again after an answer is a new opening, which offers what it finds", arguments: [false, true])
    func testTryingAgainAfterAnswerOffers(isOffered: Bool) async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        try savePending(volume, page: 199, isCompleted: true)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        if isOffered {
            server.hold(slug: "vol-1", slot: 140, updated: localTime.addingTimeInterval(10))
        }
        let session = env.makeReaderSession(volume: volume, landAtEnd: true)
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        reader.show(turn(volume, to: 199))
        reader.opened(with: try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitPage: session.explicitPage
        ))
        #expect(reader.offer?.pageIndex == (isOffered ? 140 : nil))

        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: localTime.addingTimeInterval(20))
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitPage: session.explicitPage
        )
        #expect(prepared.resolvedEditionKey == "en")
        reader.show(turn(volume, edition: "en", to: 199))
        reader.opened(with: prepared)
        await settleSyncs(reader)

        #expect(reader.offer?.editionKey == "en")
        #expect(reader.offer?.pageIndex == 150)
    }

    /// A reader on page 10 that nobody has turned, with another device's page 150 on offer.
    private func openReaderWithOffer(
        _ volume: Volume,
        hasBeenScrolled: Bool = false
    ) async throws -> ReaderProgressSession {
        let reader = ReaderProgressSession(
            environment: env,
            session: env.makeReaderSession(volume: volume),
            hasBeenScrolled: { hasBeenScrolled }
        )
        reader.open()
        reader.show(turn(volume, to: 10))
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(5))
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        return reader
    }

    @Test("An offer left open when the reader tries again returns once the server answers", arguments: [false, true])
    func testTryingAgainKeepsOffer(isAnswered: Bool) async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderWithOffer(volume, hasBeenScrolled: isAnswered)

        reader.open()
        #expect(reader.offer == nil)
        if isAnswered {
            reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
            #expect(reader.offer?.pageIndex == 150)
        } else {
            reader.openedWithoutAnswer()
        }

        reader.readerMoved(to: turn(volume, to: 11), began: 0)
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == 150)
    }

    @Test("Trying again does not keep a page already turned from being sent")
    func testTryingAgainAfterTurnStillAsks() async throws {
        let volume = try addVolume("vol-1")
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.openedWithoutAnswer()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.open()
        while let check = reader.serverCheck {
            await check.value
        }
        await env.waitForPendingProgressSyncs()
        #expect(server.puts.map(\.body.slot) == [11])
    }

    @Test("A page turned after trying again without an answer waits until the server is read")
    func testTurnAfterTryingAgainWithoutAnswerWaits() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderWithOffer(volume)
        server.hold(slug: "vol-1", slot: 180, updated: Date().addingTimeInterval(10))
        reader.open()
        reader.openedWithoutAnswer()

        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)
        #expect(reader.offer?.pageIndex == 180)
    }

    @Test(
        "An offer is not made again once trying again has found a later position, whether or not its page was shown",
        arguments: [false, true]
    )
    func testTryingAgainTwiceDropsOffer(isShown: Bool) async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderWithOffer(volume)
        server.hold(slug: "vol-1", slot: 180, updated: Date().addingTimeInterval(10))
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prepared.resolvedPageIndex == 180)
        reader.show(turn(volume, to: 180))
        if isShown {
            reader.opened(with: prepared)
            #expect(reader.offer == nil)
        }

        reader.open()
        reader.openedWithoutAnswer()
        #expect(reader.offer == nil)
        #expect(try stored(volume)?.pageIndex == 180)
    }

    @Test("A reader that tries again and opens at the position on offer reads on from it")
    func testTryingAgainAtOfferedPosition() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderWithOffer(volume)

        server.setFailing(["GET /api/works/vol-1/progress"])
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prepared.resolvedPageIndex == 150)
        reader.show(turn(volume, to: 150))
        reader.opened(with: prepared)
        #expect(reader.offer == nil)
        reader.readerMoved(to: turn(volume, to: 151))
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)
        server.setFailing([])
        reader.readerMoved(to: turn(volume, to: 152))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [152])
    }

    @Test("A turn made in an edition before the reader changed to another gives way to a newer position there")
    func testOtherEditionsTurnBeforeAnswerKeepsServerPosition() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        reader.readerMoved(to: turn(volume, edition: "en", to: 12))
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.edition) == ["en"])
        #expect(try stored(volume)?.pageIndex == 150)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A newer position already on screen beside the page turned to does not hold that page back")
    func testPositionOnScreenDoesNotHoldTurn() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 12, updated: localTime.addingTimeInterval(3_600))
        let reader = ReaderProgressSession(
            environment: env,
            session: env.makeReaderSession(volume: volume),
            isShowing: { [11, 12].contains($0.pageIndex) }
        )
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [11])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A page turned in a reader with no offer does not redraw what shows the offer")
    func testOfferIsObservedOnlyWhenItChanges() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 0)
        let changes = AppUITestBox(0)
        func observeOffer() {
            withObservationTracking { _ = reader.offer } onChange: { changes.set(changes.get() + 1) }
        }

        observeOffer()
        reader.readerMoved(to: turn(volume, to: 1))
        await settleSyncs(reader)
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(1))
        #expect(changes.get() == 0)

        reader.sceneReturnedToForeground()
        await settleSyncs(reader)
        #expect(changes.get() == 1)
        #expect(reader.offer?.pageIndex == 150)

        observeOffer()
        reader.dismissOffer()
        #expect(changes.get() == 2)
        #expect(reader.offer == nil)
    }

    // MARK: - A reader that closed without an answer

    @Test("A turn left by a reader that closed without an answer is not sent over a newer position")
    func testFlushLeavesUnansweredTurnPending() async throws {
        let volume = try addVolume("vol-1")
        try await closeReaderWithoutAnswer(volume)

        await env.syncPendingProgress()
        await env.syncPendingProgress()

        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])
    }

    @Test("Reopening after closing without an answer stays at the local place and makes the offer")
    func testReopeningAfterUnansweredCloseOffers() async throws {
        let volume = try addVolume("vol-1")
        try await closeReaderWithoutAnswer(volume)
        await env.syncPendingProgress()
        #expect(env.makeReaderSession(volume: volume).initialPage == 11)
        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prepared.resolvedPageIndex == 11)
        #expect(!prepared.didAdoptRemoteProgress)

        let accepting = try await openReader(volume, at: 11)
        #expect(accepting.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
        #expect(accepting.acceptOffer()?.pageIndex == 150)
        await settleSyncs(accepting)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == 150)
    }

    @Test("Dismissing the offer of a reopened reader sends the place the last one left")
    func testDismissingAfterUnansweredCloseSendsLocalPlace() async throws {
        let volume = try addVolume("vol-1")
        try await closeReaderWithoutAnswer(volume)
        let reader = try await openReader(volume, at: 11)

        reader.dismissOffer()
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [11])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A turn left without an answer is sent once the server is found to hold nothing newer")
    func testFlushSendsUnansweredTurnOverOwnPosition() async throws {
        let volume = try addVolume("vol-1")
        try await closeReaderWithoutAnswer(volume)
        // The place the reader had settled on, stamped by the server as it arrived.
        server.hold(slug: "vol-1", slot: 10, updated: localTime.addingTimeInterval(1))

        await env.syncPendingProgress()

        #expect(server.puts.map(\.body.slot) == [11])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(5))
        let reader = try await openReader(volume, at: 11)
        #expect(reader.offer == nil)
        #expect(try stored(volume)?.pageIndex == 150)
    }

    @Test("A turn left without an answer is settled when another device reached the same page")
    func testFlushSettlesUnansweredTurnAtSamePlace() async throws {
        let volume = try addVolume("vol-1")
        try await closeReaderWithoutAnswer(volume)
        server.hold(slug: "vol-1", slot: 11, updated: localTime.addingTimeInterval(3_600))

        await env.syncPendingProgress()

        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prepared.resolvedPageIndex == 11)
        #expect(!prepared.didAdoptRemoteProgress)
    }

    @Test("Opening and closing again without an answer still does not send over a newer position")
    func testSecondUnansweredCloseKeepsComparison() async throws {
        let volume = try addVolume("vol-1")
        try await closeReaderWithoutAnswer(volume)
        server.setFailing(["GET /api/works/vol-1/progress"])
        let second = try await openReader(volume, at: 11)
        #expect(second.offer == nil)
        second.close()
        await settleSyncs(second)
        server.setFailing([])
        await env.syncPendingProgress()

        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])
        let third = try await openReader(volume, at: 11)
        #expect(third.offer?.pageIndex == 150)
    }

    @Test("A turn left in the comic without an answer waits while the book of the same work is read")
    func testUnansweredTurnWaitsWhileOtherEditionIsRead() async throws {
        let volume = try addVolume("vol-1", withNovel: true)
        try await closeReaderWithoutAnswer(volume)

        let book = try await openReader(volume, edition: "novel", at: 0)
        book.readerMoved(to: turn(volume, edition: "novel", to: 20))
        await settleSyncs(book)
        book.sceneLeftForeground()
        book.sceneReturnedToForeground()
        await settleSyncs(book)
        book.close()
        await settleSyncs(book)
        #expect(server.puts.map(\.body.edition) == ["novel"])
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])

        let comic = try await openReader(volume, edition: "raw", at: 11)
        #expect(comic.offer?.pageIndex == 150)
    }

    @Test("Marking a volume unread settles a turn left without an answer")
    func testMarkingVolumeSettlesUnansweredTurn() async throws {
        let volume = try addVolume("vol-1")
        try await closeReaderWithoutAnswer(volume)

        env.markVolume(volume, completed: false)
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.map(\.body.slot) == [0])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Reading to the end settles the volume even when the reader closed without an answer")
    func testFinishedTurnIsSentAfterUnansweredClose() async throws {
        let volume = try addVolume("vol-1")
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        server.setFailing(["GET /api/works/vol-1/progress"])
        let reader = try await openReader(volume, at: 198)
        var last = turn(volume, to: 199)
        last.isCompleted = true
        reader.readerMoved(to: last)
        reader.close()
        await settleSyncs(reader)
        server.setFailing([])
        await env.syncPendingProgress()

        #expect(server.puts.map(\.body.slot) == [199])
        #expect(server.puts.last?.body.end != nil)
    }

    @Test("Finishing one edition does not send a turn held in another over a newer position")
    func testFinishingKeepsHeldTurnInOtherEdition() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.readerMoved(to: turn(volume, edition: "en", to: 199))
        env.completeVolumeForHandoff(
            volume: volume,
            editionKey: "en",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )
        reader.close()
        await settleSyncs(reader)

        #expect(server.puts.map(\.body.edition) == ["en"])
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])
    }

    @Test("A page turned after a held turn could not be sent is compared with the same place as that turn")
    func testTurnAfterFailedSendIsCompared() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        server.setFailing(["PUT /api/works/vol-1/progress"])
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await env.waitForPendingProgressSyncs()

        server.setFailing([])
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        reader.readerMoved(to: turn(volume, to: 12))
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [12])

        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
    }

    // MARK: - Two sends for one position

    /// Starts a pending flush and returns once its first `PUT` is on its way, where it stays until `land` is signalled.
    private func startSlowFlush(land: DispatchSemaphore) async -> Task<Void, Never> {
        let (started, continuation) = AsyncStream<Void>.makeStream()
        let isFirst = AppUITestBox(true)
        server.setOnRequest { route in
            guard route.hasPrefix("PUT"), isFirst.get() else { return }
            isFirst.set(false)
            continuation.yield()
            _ = land.wait(timeout: .now() + 5)
        }
        let flush = Task { await env.syncPendingProgress() }
        var puts = started.makeAsyncIterator()
        _ = await puts.next()
        return flush
    }

    @Test("A page turned while a pending flush is still sending lands after it")
    func testTurnLandsAfterSlowFlush() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 11)
        let land = DispatchSemaphore(value: 0)
        let flush = await startSlowFlush(land: land)

        env.saveProgress(turn(volume, to: 12), sourceID: source.id, seriesID: volume.seriesID, debounceSync: false)
        // Time for a send that does not wait to overtake the flush's.
        try await Task.sleep(for: .milliseconds(150))
        land.signal()
        await flush.value
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.map(\.body.slot) == [11, 12])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Marking a volume read while a pending flush is still sending leaves it finished on the server")
    func testCompletionLandsAfterSlowFlush() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 11)
        let land = DispatchSemaphore(value: 0)
        let flush = await startSlowFlush(land: land)

        env.markVolume(volume, completed: true)
        try await Task.sleep(for: .milliseconds(150))
        land.signal()
        await flush.value
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.map(\.body.slot) == [11, 199])
        #expect(server.puts.last?.body.end != nil)
    }

    @Test("Positions read before this device's own send landed do not bring back the page before it")
    func testPositionsReadBeforeSendLanded() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        server.setClock { Date().addingTimeInterval(60) }
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        await env.waitForPendingProgressSyncs()

        let (sendStarted, continuation) = AsyncStream<Void>.makeStream()
        let landSend = DispatchSemaphore(value: 0)
        let sendAnswer = DispatchSemaphore(value: 0)
        server.setOnRequest { route in
            guard route.hasPrefix("PUT") else { return }
            continuation.yield()
            _ = landSend.wait(timeout: .now() + 5)
        }
        let isFirst = AppUITestBox(true)
        server.setOnPositionsRead {
            guard isFirst.get() else { return }
            isFirst.set(false)
            landSend.signal()
            _ = sendAnswer.wait(timeout: .now() + 5)
        }
        reader.readerMoved(to: turn(volume, to: 11))
        var started = sendStarted.makeAsyncIterator()
        _ = await started.next()
        reader.readerMoved(to: turn(volume, edition: "en", to: 12))
        await env.waitForPendingProgressSyncs()
        sendAnswer.signal()
        await settleSyncs(reader)

        #expect(server.puts.map(\.body.slot) == [10, 11])
        #expect(try stored(volume)?.pageIndex == 11)
    }

    @Test("Positions read before this device's own send landed are read again when the work's details arrive last")
    func testPositionsReadBeforeSendLandedWithDetailsLate() async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(60) }
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        await env.waitForPendingProgressSyncs()

        let (sendStarted, sendContinuation) = AsyncStream<Void>.makeStream()
        let (positionsRead, readContinuation) = AsyncStream<Void>.makeStream()
        let landSend = DispatchSemaphore(value: 0)
        let sendDetails = DispatchSemaphore(value: 0)
        server.setOnRequest { route in
            if route.hasPrefix("PUT") {
                sendContinuation.yield()
                _ = landSend.wait(timeout: .now() + 5)
            } else if route == "GET /api/works/vol-1" {
                _ = sendDetails.wait(timeout: .now() + 5)
            }
        }
        server.setOnPositionsRead { readContinuation.yield() }
        reader.readerMoved(to: turn(volume, to: 11))
        var started = sendStarted.makeAsyncIterator()
        _ = await started.next()
        reader.close()

        let preparing = Task {
            try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        }
        var read = positionsRead.makeAsyncIterator()
        _ = await read.next()
        // Time for the positions to arrive before the send lands.
        try await Task.sleep(for: .milliseconds(150))
        landSend.signal()
        await env.waitForPendingProgressSyncs()
        sendDetails.signal()

        #expect(try await preparing.value.resolvedPageIndex == 11)
        #expect(try stored(volume)?.pageIndex == 11)
        #expect(server.puts.map(\.body.slot) == [10, 11])
    }

    // MARK: - Scrolls under way when the offer appears

    /// When a gesture began that was under way before any offer in the test appeared.
    private let beforeOffer = ProcessInfo.processInfo.systemUptime

    @Test("A scroll under way when the offer appears does not refuse it, and nothing is sent")
    func testScrollUnderWayKeepsOffer() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)

        reader.readerMoved(to: turn(volume, to: 12), began: beforeOffer)
        reader.readerMoved(to: turn(volume, to: 13), began: beforeOffer)
        await settleSyncs(reader)

        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == 150)

        reader.readerMoved(to: turn(volume, to: 14))
        await settleSyncs(reader)
        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [14])
    }

    @Test("Closing after a scroll that began before the offer leaves the server's position standing")
    func testClosingAfterScrollUnderWay() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)
        reader.readerMoved(to: turn(volume, to: 12), began: beforeOffer)
        reader.close()
        await settleSyncs(reader)

        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == 150)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Dismissing the offer keeps the page a scroll reached after it appeared")
    func testDismissingAfterScrollUnderWay() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)
        reader.readerMoved(to: turn(volume, to: 13), began: beforeOffer)
        reader.dismissOffer()
        await settleSyncs(reader)

        #expect(server.puts.map(\.body.slot) == [13])
        #expect(try stored(volume)?.pageIndex == 13)
    }

    @Test("A scroll under way that ends on the last page still finishes the volume when the reader closes")
    func testScrollUnderWayToLastPageFinishes() async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReaderMovedBeforeAnswer(volume)
        var last = turn(volume, to: 199)
        last.isCompleted = true
        reader.readerMoved(to: last, began: beforeOffer)
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)

        reader.close()
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.slot) == [199])
        #expect(try stored(volume)?.isCompleted == true)
    }

    // MARK: - Changing edition in an open reader

    @Test("The page an edition change lands on is not sent, and the next turn is")
    func testEditionChangeLandingIsNotSent() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        let reader = try await openReader(volume, at: 10)

        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume, edition: "en") == nil)

        reader.readerMoved(to: turn(volume, edition: "en", to: 12))
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.edition) == ["en"])
        #expect(server.puts.map(\.body.slot) == [12])
    }

    @Test("A newer position in the edition changed to is offered before any turn there is sent")
    func testEditionChangeOffersNewerPosition() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        try savePending(volume, edition: "en", page: 5)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "en")
        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let reader = try await openReader(volume, edition: "raw", at: 10)

        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        reader.readerMoved(to: turn(volume, edition: "en", to: 12))
        await settleSyncs(reader)
        #expect(reader.offer?.editionKey == "en")
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume, edition: "en")?.pageIndex == 150)

        reader.readerMoved(to: turn(volume, edition: "en", to: 13))
        await settleSyncs(reader)
        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [13])
    }

    @Test("A position taken over while an earlier reader was open is still offered when its edition is opened")
    func testEditionChangeOffersPositionAdoptedEarlier() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: localTime)
        let first = try await openReader(volume, edition: "raw", at: 10)
        first.close()
        await settleSyncs(first)

        let reader = try await openReader(volume, edition: "raw", at: 10)
        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)

        #expect(reader.acceptOffer()?.pageIndex == 150)
        reader.readerMoved(to: turn(volume, edition: "raw", to: 151))
        reader.readerMoved(to: turn(volume, edition: "en", to: 149))
        await settleSyncs(reader)
        #expect(reader.offer == nil)
        #expect(server.puts.isEmpty)
    }

    @Test("An open offer goes with its edition, leaves nothing to send over it, and comes back with it")
    func testEditionChangeTakesOfferAway() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        let reader = try await openReaderMovedBeforeAnswer(volume)
        #expect(reader.offer?.editionKey == "raw")

        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        #expect(reader.offer == nil)
        await settleSyncs(reader)
        #expect(reader.offer == nil)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(try stored(volume)?.pageIndex == 150)

        reader.readerMoved(to: turn(volume, edition: "en", to: 12))
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.edition) == ["en"])

        reader.readerMoved(to: turn(volume, to: 12))
        reader.readerMoved(to: turn(volume, to: 13))
        await settleSyncs(reader)
        #expect(reader.offer?.editionKey == "raw")
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.map(\.body.edition) == ["en"])
    }

    @Test("Turns in the edition changed to wait while the server cannot say what it holds there")
    func testEditionChangeWithoutAnswerHoldsTurns() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        let reader = try await openReader(volume, at: 10)
        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: Date().addingTimeInterval(5))
        server.setFailing(["GET /api/works/vol-1/progress"])

        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        reader.readerMoved(to: turn(volume, edition: "en", to: 12))
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume, edition: "en")?.pageIndex == 12)

        server.setFailing([])
        reader.readerMoved(to: turn(volume, edition: "en", to: 13))
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    @Test("Changing edition before the opening is answered neither moves the page nor sends it")
    func testEditionChangeWhileOpening() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        server.hold(slug: "vol-1", slot: 140, updated: localTime)
        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: localTime)
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        #expect(reader.hasMoved)
        #expect(try stored(volume, edition: "en") == nil)
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await settleSyncs(reader)

        #expect(reader.offer?.editionKey == "en")
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A position is not offered in an edition that has been marked read since it was left there")
    func testEditionChangeAfterMarkingRead() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        server.hold(slug: "vol-1", slot: 150, updated: localTime)
        let first = try await openReader(volume, edition: "en", at: 10)
        first.close()
        await settleSyncs(first)
        server.setFailing(["PUT /api/works/vol-1/progress"])
        env.markVolume(volume, completed: true)
        await env.waitForPendingProgressSyncs()

        let reader = try await openReader(volume, edition: "en", at: 10)
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)
        #expect(reader.offer == nil)
        #expect(try stored(volume)?.isCompleted == true)
    }

    @Test("A turn just made is still sent when the reader changes edition")
    func testLastTurnBeforeEditionChangeIsSent() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        let reader = try await openReader(volume, at: 10)
        reader.readerMoved(to: turn(volume, to: 11))
        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        await settleSyncs(reader)

        #expect(server.puts.map(\.body.edition) == ["raw"])
        #expect(server.puts.map(\.body.slot) == [11])
    }

    // MARK: - After a relaunch

    @Test("A position taken over before the app ended is still offered when its edition is opened")
    func testEditionChangeOffersPositionAdoptedBeforeRelaunch() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: localTime)
        let first = try await openReader(volume, edition: "raw", at: 10)
        first.close()
        await settleSyncs(first)

        let later = try relaunched()
        let reader = try await later.openReader(volume, edition: "raw", at: 10)
        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        await later.settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)

        reader.readerMoved(to: turn(volume, edition: "en", to: 12), began: 0)
        await later.settleSyncs(reader)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume, edition: "en")?.pageIndex == 150)
    }

    @Test("This device's own place is not offered back after a relaunch", arguments: [false, true])
    func testOwnPlaceIsNotOfferedAfterRelaunch(isAnswerLost: Bool) async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        server.setClock { Date().addingTimeInterval(60) }
        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: localTime)
        let first = try await openReader(volume, edition: "raw", at: 10)
        server.setFailing(["GET /api/works/vol-1/progress"])
        first.readerMoved(to: turn(volume, edition: "en", to: 11))
        first.readerMoved(to: turn(volume, edition: "en", to: 12))
        first.close()
        await settleSyncs(first)
        server.setFailing([])

        // The turn outlives the app and is sent, because the newest position wins after a relaunch.
        server.setUnanswered(isAnswerLost ? ["PUT /api/works/vol-1/progress"] : [])
        await (try relaunched()).env.syncPendingProgress()
        server.setUnanswered([])
        await (try relaunched()).env.syncPendingProgress()
        #expect(server.puts.map(\.body.slot) == [12])

        let later = try relaunched()
        let reader = try await later.openReader(volume, edition: "raw", at: 30)
        reader.readerMoved(to: turn(volume, edition: "en", to: 31))
        await later.settleSyncs(reader)
        #expect(reader.offer == nil)
    }

    @Test("A stored position is remembered as unshown only until it is shown, or deleted with its source")
    func testUnshownPositionsAreForgotten() async throws {
        var unshown: [String] {
            userDefaults.stringArray(forKey: AppEnvironment.unshownPositionsDefaultsKey) ?? []
        }
        let other = Source(id: "other", kind: .taiyaku, name: "Other", baseURL: source.baseURL)
        try env.catalogStore.upsertSources([other])
        let first = try addVolume("vol-1", otherComics: ["en"])
        let second = try addVolume("vol-2", otherComics: ["en"])
        let third = try addVolume("vol-3", otherComics: ["en"], from: other)
        for volume in [first, second, third] {
            server.hold(slug: volume.title, edition: "en", slot: 150, updated: localTime)
            let reader = try await openReader(volume, edition: "raw", at: 10)
            reader.close()
            await settleSyncs(reader)
        }
        #expect(unshown.count == 3)

        let reader = try await openReader(first, edition: "en", at: 150)
        reader.close()
        #expect(unshown.count == 2)

        try env.deleteSource(source)
        #expect(unshown.count == 1)
        // A volume that has left the catalog keeps its row when the source goes.
        try await database.dbQueue.write { try $0.execute(sql: "DELETE FROM volumes") }
        try env.deleteSource(other)
        #expect(unshown.isEmpty)
    }

    // MARK: - Reading on from a position nobody had been shown

    /// Stores page 150 of "raw" from another device while a reader has "en" on screen.
    private func storeUnshownPosition(_ volume: Volume) async throws {
        server.hold(slug: "vol-1", slot: 150, updated: localTime)
        let reader = try await openReader(volume, edition: "en", at: 10)
        reader.close()
        await settleSyncs(reader)
        #expect(try stored(volume)?.pageIndex == 150)
    }

    @Test(
        "Pages read on from a stored position stay when the reader changes edition before the server answers",
        arguments: [false, true]
    )
    func testReadingOnSurvivesEditionChange(isOffline: Bool) async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        try await storeUnshownPosition(volume)

        let session = env.makeReaderSession(volume: volume, editionKey: "raw")
        #expect(session.initialPage == 150)
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        if isOffline {
            reader.openedWithoutAnswer()
        }
        for page in 151...190 {
            reader.readerMoved(to: turn(volume, to: page))
        }
        reader.readerMoved(to: turn(volume, edition: "en", to: 191))
        if !isOffline {
            reader.opened(with: try await env.prepareTaiyakuReader(
                for: volume,
                currentEditions: session.editions,
                explicitEditionKey: session.explicitEditionKey
            ))
        }
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(try stored(volume)?.pageIndex == 190)
        #expect(server.puts.map(\.body.slot) == [190])
    }

    @Test("A stored position read on from is not offered when the reader comes back to the volume's end")
    func testPositionReadOnFromIsNotOfferedAtVolumeEnd() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        try await storeUnshownPosition(volume)
        server.setFailing(["GET /api/works/vol-1/progress"])
        let first = try await openReader(volume, edition: "raw", at: 150)
        first.readerMoved(to: turn(volume, to: 190))
        first.close()
        await settleSyncs(first)
        server.setFailing([])

        let session = env.makeReaderSession(volume: volume, editionKey: "raw", landAtEnd: true)
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        reader.opened(with: try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            explicitPage: session.explicitPage
        ))
        #expect(reader.offer == nil)
        reader.close()
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.slot) == [190])
    }

    @Test("A stored position already shown is not offered when the reader comes back to the volume's end")
    func testShownPositionIsNotOfferedAtVolumeEnd() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        try await storeUnshownPosition(volume)
        try await openReader(volume, edition: "raw", at: 150).close()

        let session = env.makeReaderSession(volume: volume, editionKey: "raw", landAtEnd: true)
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        reader.opened(with: try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            explicitPage: session.explicitPage
        ))
        #expect(reader.offer == nil)
    }

    @Test("A stored position is still offered after another opening of a page before it that had no answer")
    func testPositionStoredByFailedOpeningIsOffered() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        try savePending(volume, page: 10)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(10))
        let first = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        first.open()
        _ = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(try stored(volume)?.pageIndex == 150)
        server.setFailing(["GET /api/works/vol-1/progress"])
        first.open()
        first.openedWithoutAnswer()
        first.readerMoved(to: turn(volume, edition: "en", to: 11))
        await settleSyncs(first)
        first.close()
        await settleSyncs(first)
        server.setFailing([])

        let reader = try await openReader(volume, edition: "en", at: 11)
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
    }

    @Test(
        "A position nobody has answered is still offered after it was sent again, or a scroll ran on under its offer",
        arguments: [false, true]
    )
    func testUnshownPositionStaysUnshown(isSentAgain: Bool) async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        if isSentAgain {
            try await storeUnshownPosition(volume)
            server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(10))
        } else {
            let first = try await openReaderMovedBeforeAnswer(volume)
            first.readerMoved(to: turn(volume, to: 12), began: 0)
            #expect(first.offer?.pageIndex == 150)
            first.close()
            await settleSyncs(first)
        }

        let reader = try await openReader(volume, edition: "en", at: 10)
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    enum OfferReply: CaseIterable {
        case accept, dismiss, turn
    }

    @Test(
        "An offer answered while the server is being asked again stays answered when the reader changes edition",
        arguments: OfferReply.allCases
    )
    func testAnsweredOfferSurvivesEditionChange(reply: OfferReply) async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        let reader = try await openReaderMovedBeforeAnswer(volume)
        server.setFailing(["GET /api/works/vol-1/progress"])
        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        switch reply {
        case .accept:
            #expect(reader.acceptOffer()?.pageIndex == 150)
            reader.readerMoved(to: turn(volume, to: 160))
        case .dismiss:
            reader.readerMoved(to: turn(volume, to: 160), began: 0)
            reader.dismissOffer()
        case .turn:
            reader.readerMoved(to: turn(volume, to: 160))
        }
        #expect(reader.offer == nil)
        server.setFailing([])
        reader.readerMoved(to: turn(volume, edition: "en", to: 161))
        await settleSyncs(reader)

        #expect(try stored(volume)?.pageIndex == 160)
        #expect(server.puts.map(\.body.slot) == [160])
    }

    // MARK: - A position stored between choosing a reader's page and showing it

    enum StoredPlace: CaseIterable {
        case page, bookPage, finish
    }

    /// Another device's place, which `prepareTaiyakuReader` stores, in a volume this device has at page 10.
    private func holdStoredPlace(_ place: StoredPlace) throws -> Volume {
        let volume = place == .bookPage
            ? try addVolume("vol-1", edition: "novel", mediaKind: .epub)
            : try addVolume("vol-1", otherComics: ["en"])
        let key = volume.editions[0].key
        try savePending(volume, page: 10)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: key)
        server.hold(
            slug: "vol-1",
            edition: key,
            slot: place == .finish ? 199 : 150,
            updated: localTime.addingTimeInterval(10),
            isCompleted: place == .finish
        )
        return volume
    }

    @Test("A position stored after the reader's page was chosen is offered to it", arguments: StoredPlace.allCases)
    func testPositionStoredBeforeOpeningIsOffered(place: StoredPlace) async throws {
        let volume = try holdStoredPlace(place)
        let session = env.makeReaderSession(volume: volume)
        #expect(session.initialPage == 10)
        _ = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)

        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await settleSyncs(reader)

        #expect(reader.offer?.pageIndex == (place == .finish ? 199 : 150))
        #expect(server.puts.isEmpty)
    }

    @Test("A position stored after the reader's page was chosen stays when the reader changes edition")
    func testPositionStoredBeforeOpeningSurvivesEditionChange() async throws {
        let volume = try holdStoredPlace(.page)
        let session = env.makeReaderSession(volume: volume)
        _ = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)

        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        reader.readerMoved(to: turn(volume, to: 11))
        reader.readerMoved(to: turn(volume, edition: "en", to: 12))
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await settleSyncs(reader)

        #expect(try stored(volume)?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    @Test("A turn left over a position stored after the reader's page was chosen waits for the next reader's choice")
    func testTurnLeftOverStoredPositionIsCompared() async throws {
        let volume = try holdStoredPlace(.page)
        let session = env.makeReaderSession(volume: volume)
        _ = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        server.setFailing(["GET /api/works/vol-1/progress"])
        let first = ReaderProgressSession(environment: env, session: session)
        first.open()
        first.readerMoved(to: turn(volume, to: 11))
        first.openedWithoutAnswer()
        first.close()
        await settleSyncs(first)
        server.setFailing([])

        let reader = try await openReader(volume, at: 11)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }

    @Test("A reader taken to a position stored after its page was chosen reads on from it, without an answer too")
    func testReaderTakenToStoredPositionReadsOn() async throws {
        let volume = try holdStoredPlace(.page)
        let session = env.makeReaderSession(volume: volume)
        _ = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)

        server.setFailing(["GET /api/works/vol-1/progress"])
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prepared.resolvedPageIndex == 150)
        reader.show(turn(volume, to: 150))
        reader.opened(with: prepared)
        server.setFailing([])
        reader.readerMoved(to: turn(volume, to: 151))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [151])
    }

    @Test("A stored position is not offered to a reader that opens at it", arguments: StoredPlace.allCases)
    func testStoredPositionOpenedAtIsNotOffered(place: StoredPlace) async throws {
        let volume = try holdStoredPlace(place)
        _ = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        let session = env.makeReaderSession(volume: volume)
        // A finished volume opens at its first page.
        #expect(session.initialPage == (place == .finish ? 0 : 150))

        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        reader.readerMoved(to: turn(volume, to: session.initialPage + 1))
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.count == 1)
    }

    // MARK: - Clocks that disagree

    enum SettledPlace: CaseIterable {
        case openedAtServerPosition, openedAtStoredServerPosition
        case openedAtOwnPlace, returnedToOwnPlace, onScreenBesideOwnPlace
    }

    @Test(
        "Pages read on from a settled place are later than it when the server's clock runs ahead",
        arguments: SettledPlace.allCases, [false, true]
    )
    func testReadingOnOutlastsServerClockAhead(place: SettledPlace, isRelaunched: Bool) async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(60) }
        var device = self
        if place == .openedAtServerPosition || place == .openedAtStoredServerPosition {
            server.hold(slug: "vol-1", slot: 104, updated: Date().addingTimeInterval(59))
            if place == .openedAtStoredServerPosition {
                _ = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
                device = try relaunched()
            }
        } else {
            let first = try await openReader(volume, at: 0)
            first.readerMoved(to: turn(volume, to: 104))
            await settleSyncs(first)
            first.close()
            device = try relaunched()
        }
        if place != .openedAtServerPosition, place != .openedAtOwnPlace {
            server.setFailing(["GET /api/works/vol-1/progress"])
        }
        let reader = ReaderProgressSession(
            environment: device.env,
            session: device.env.makeReaderSession(volume: volume),
            isShowing: { $0.pageIndex == 105 }
        )
        reader.open()
        reader.show(turn(volume, to: 104))
        if place == .openedAtStoredServerPosition {
            reader.openedWithoutAnswer()
        } else if place == .returnedToOwnPlace || place == .onScreenBesideOwnPlace {
            reader.openedWithoutAnswer()
            server.setFailing([])
            if place == .onScreenBesideOwnPlace {
                server.hold(slug: "vol-1", slot: 105, updated: Date().addingTimeInterval(59))
            }
            reader.sceneLeftForeground()
            reader.sceneReturnedToForeground()
        } else {
            reader.opened(with: try await device.env.prepareTaiyakuReader(
                for: volume,
                currentEditions: volume.editions
            ))
        }
        await device.settleSyncs(reader)
        #expect(reader.offer == nil)

        server.setFailing(["PUT /api/works/vol-1/progress", "GET /api/works/vol-1/progress"])
        for page in 106...140 {
            reader.readerMoved(to: turn(volume, to: page))
        }
        reader.close()
        await device.settleSyncs(reader)
        server.setFailing([])
        if isRelaunched {
            device = try relaunched()
        }
        await device.env.syncPendingProgress()

        #expect(try stored(volume)?.pageIndex == 140)
        #expect(server.puts.last?.body.slot == 140)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test(
        "A turn made before the server answers is later than the place it was read on from, whatever their times say",
        arguments: [false, true], [false, true]
    )
    func testTurnBeforeAnswerOutlastsServerClockAhead(isFinished: Bool, isRelaunched: Bool) async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(60) }
        let first = try await openReader(volume, at: 0)
        first.readerMoved(to: turn(volume, to: 104))
        await settleSyncs(first)
        first.close()

        var device = try relaunched()
        let reader = ReaderProgressSession(
            environment: device.env,
            session: device.env.makeReaderSession(volume: volume)
        )
        reader.open()
        var last = turn(volume, to: isFinished ? 199 : 140)
        last.isCompleted = isFinished
        reader.readerMoved(to: last)
        server.setFailing(["PUT /api/works/vol-1/progress"])
        reader.opened(with: try await device.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        await device.settleSyncs(reader)
        reader.close()
        server.setFailing([])
        if isRelaunched {
            device = try relaunched()
        }
        await device.env.syncPendingProgress()

        #expect(try stored(volume)?.pageIndex == last.pageIndex)
        #expect(server.puts.map(\.body.slot) == [104, last.pageIndex])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test(
        "A turn waiting to be sent is later than the page sent before it, with the server's clock ahead",
        arguments: [false, true]
    )
    func testWaitingTurnOutlastsPageSentBefore(isRelaunched: Bool) async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(60) }
        let reader = try await openReader(volume, at: 0)
        reader.readerMoved(to: turn(volume, to: 10))
        await env.waitForPendingProgressSyncs()
        server.setFailing(["PUT /api/works/vol-1/progress"])
        reader.readerMoved(to: turn(volume, to: 11))
        await env.waitForPendingProgressSyncs()
        var device = self
        if isRelaunched {
            await env.syncPendingProgress()
            device = try relaunched()
        }
        server.setFailing([])
        await device.env.syncPendingProgress()

        #expect(server.puts.map(\.body.slot) == [10, 11])
        #expect(try stored(volume)?.pageIndex == 11)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A finish the server was asked about stays later than the page before it, with the server's clock ahead")
    func testFinishOutlastsPageSentBefore() async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(60) }
        let first = try await openReader(volume, at: 0)
        first.readerMoved(to: turn(volume, to: 104))
        await settleSyncs(first)
        first.close()

        let later = try relaunched()
        server.setFailing(["GET /api/works/vol-1/progress"])
        let reader = try await later.openReader(volume, at: 104)
        server.setFailing([])
        // Only the reader's own question is answered, so the finish is not sent after it.
        server.setOnPositionsRead { [weak server] in
            server?.setFailing(["GET /api/works/vol-1/progress"])
        }
        var last = turn(volume, to: 199)
        last.isCompleted = true
        reader.readerMoved(to: last)
        await later.settleSyncs(reader)
        reader.close()
        #expect(server.puts.map(\.body.slot) == [104])

        server.setOnPositionsRead {}
        server.setFailing([])
        await later.env.syncPendingProgress()
        #expect(server.puts.map(\.body.slot) == [104, 199])
        #expect(try stored(volume)?.isCompleted == true)
    }

    @Test("A turn made after a send landed unseen is told apart from it, with the server's clock ahead")
    func testTurnAfterSendThatLandedAway() async throws {
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(60) }
        server.hold(slug: "vol-1", slot: 104, updated: Date().addingTimeInterval(59))
        let reader = try await openReader(volume, at: 104)
        let (sendStarted, continuation) = AsyncStream<Void>.makeStream()
        let landSend = DispatchSemaphore(value: 0)
        server.setOnRequest { route in
            guard route.hasPrefix("PUT") else { return }
            continuation.yield()
            _ = landSend.wait(timeout: .now() + 5)
        }
        reader.readerMoved(to: turn(volume, to: 105))
        var started = sendStarted.makeAsyncIterator()
        _ = await started.next()
        reader.sceneLeftForeground()
        landSend.signal()
        await env.waitForPendingProgressSyncs()
        server.setFailing(["GET /api/works/vol-1/progress"])
        reader.sceneReturnedToForeground()
        reader.readerMoved(to: turn(volume, to: 106))
        reader.close()
        await settleSyncs(reader)

        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(65))
        server.setFailing([])
        await env.syncPendingProgress()
        #expect(server.puts.map(\.body.slot) == [105])
        let next = try await openReader(volume, at: 106)
        #expect(next.offer?.pageIndex == 150)
    }

    @Test("A time left by a clock that ran ahead is gone once the server has the next turn")
    func testConfirmedTurnDropsTimeAheadOfClock() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10, at: Date().addingTimeInterval(86_400))
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        let first = try await openReader(volume, at: 10)
        first.readerMoved(to: turn(volume, to: 11))
        first.close()
        await settleSyncs(first)
        #expect(server.puts.map(\.body.slot) == [11])

        server.hold(slug: "vol-1", slot: 150, updated: Date().addingTimeInterval(5))
        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prepared.resolvedPageIndex == 150)
    }

    // MARK: - Opening at a place of the reader's own

    @Test("Going back to the end of the previous volume offers a newer position there", arguments: [false, true])
    func testGoingBackOffersNewerPosition(isStoredAlready: Bool) async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 199, isCompleted: true)
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        if isStoredAlready {
            await env.syncPendingProgress()
            #expect(try stored(volume)?.pageIndex == 150)
        } else {
            try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        }

        let session = env.makeReaderSession(volume: volume, landAtEnd: true)
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            explicitPage: session.explicitPage,
            preferredMediaKind: session.preferredMediaKind
        )
        #expect(prepared.resolvedPageIndex == 199)
        reader.show(turn(volume, to: 199))
        reader.opened(with: prepared)
        #expect(reader.offer?.pageIndex == 150)

        reader.readerMoved(to: turn(volume, to: 198), began: 0)
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)

        reader.readerMoved(to: turn(volume, to: 197))
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.slot) == [197])
    }

    @Test("Going back offers a position stored earlier when the volume opens in the edition that has it")
    func testGoingBackIntoOtherEditionOffersStoredPosition() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        try savePending(volume, page: 199, isCompleted: true)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        server.hold(slug: "vol-1", edition: "en", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let first = try await openReader(volume, edition: "raw", at: 199)
        first.close()
        await settleSyncs(first)

        let session = env.makeReaderSession(volume: volume, landAtEnd: true)
        #expect(session.initialEditionKey == "raw")
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitPage: session.explicitPage
        )
        #expect(prepared.resolvedEditionKey == "en")
        reader.show(turn(volume, edition: "en", to: 199))
        reader.opened(with: prepared)

        #expect(reader.offer?.editionKey == "en")
        #expect(reader.offer?.pageIndex == 150)
    }

    /// Goes back to the end of a volume this device has at page 10, where a sync has stored another device's
    /// place without anyone having been shown it.
    private func goBackToEnd(of volume: Volume, storing slot: Int) async throws -> (ReaderSession, ReaderProgressSession) {
        try savePending(volume, page: 10)
        server.hold(
            slug: "vol-1",
            edition: volume.editions[0].key,
            slot: slot,
            updated: localTime.addingTimeInterval(10)
        )
        await env.syncPendingProgress()
        #expect(try stored(volume)?.pageIndex == slot)
        let session = env.makeReaderSession(volume: volume, landAtEnd: true)
        return (session, ReaderProgressSession(environment: env, session: session))
    }

    private func prepare(_ session: ReaderSession) async throws -> TaiyakuReaderPreparation {
        try await env.prepareTaiyakuReader(
            for: session.volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            explicitPage: session.explicitPage
        )
    }

    @Test(
        "A stored position nobody has seen is offered when the reader comes back to the volume's end",
        arguments: [MediaKind.comic, .epub]
    )
    func testUnshownPositionIsOfferedAtVolumeEnd(mediaKind: MediaKind) async throws {
        let volume = try addVolume("vol-1", edition: mediaKind == .epub ? "novel" : "raw", mediaKind: mediaKind)
        let (session, reader) = try await goBackToEnd(of: volume, storing: 150)
        reader.open()
        let prepared = try await prepare(session)
        reader.show(turn(volume, to: 199))
        reader.opened(with: prepared)
        #expect(reader.offer?.pageIndex == 150)
    }

    @Test("A book that tries again at its end is offered a stored position elsewhere", arguments: [150, 199])
    func testTryingAgainAtBookEndOffersStoredPosition(slot: Int) async throws {
        let volume = try addVolume("vol-1", edition: "novel", mediaKind: .epub)
        let (session, reader) = try await goBackToEnd(of: volume, storing: slot)
        // The first attempt reads the server, and the book's file cannot be loaded.
        reader.open()
        _ = try await prepare(session)
        reader.open()
        let prepared = try await prepare(session)
        reader.show(turn(volume, to: 199))
        reader.opened(with: prepared)
        #expect(reader.offer?.pageIndex == (slot == 199 ? nil : slot))
    }

    @Test(
        "A page turned back before the answer from a stored position at the volume's end is sent",
        arguments: [false, true]
    )
    func testTurningBackFromStoredPositionAtVolumeEnd(isTryingAgain: Bool) async throws {
        let volume = try addVolume("vol-1")
        let (session, reader) = try await goBackToEnd(of: volume, storing: 199)
        if isTryingAgain {
            reader.open()
            _ = try await prepare(session)
            reader.show(turn(volume, to: 199))
        }
        reader.open()
        reader.readerMoved(to: turn(volume, to: 198))
        let prepared = try await prepare(session)
        reader.show(turn(volume, to: 199))
        reader.opened(with: prepared)
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [198])
    }

    @Test("Pages read back without an answer from a stored position at the volume's end are sent by the next flush")
    func testReadingBackWithoutAnswerFromStoredPositionAtVolumeEnd() async throws {
        let volume = try addVolume("vol-1")
        let (_, reader) = try await goBackToEnd(of: volume, storing: 199)
        server.setFailing(["GET /api/works/vol-1/progress"])
        reader.open()
        reader.readerMoved(to: turn(volume, to: 198))
        reader.openedWithoutAnswer()
        reader.readerMoved(to: turn(volume, to: 180))
        reader.close()
        await settleSyncs(reader)
        server.setFailing([])

        await env.syncPendingProgress()
        #expect(server.puts.map(\.body.slot) == [180])
        let next = try await openReader(volume, at: 180)
        #expect(next.offer == nil)
    }

    @Test("A stored position at the volume's end is not offered again after an edition change before the answer")
    func testEditionChangeFromStoredPositionAtVolumeEnd() async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        let (session, reader) = try await goBackToEnd(of: volume, storing: 199)
        reader.open()
        reader.readerMoved(to: turn(volume, edition: "en", to: 199))
        let prepared = try await prepare(session)
        reader.show(turn(volume, to: 199))
        reader.opened(with: prepared)
        await settleSyncs(reader)

        reader.readerMoved(to: turn(volume, to: 198))
        await settleSyncs(reader)
        #expect(reader.offer == nil)
    }

    @Test(
        "A finish stored before a comic has found its last page is offered to the reader that opens there",
        arguments: [false, true]
    )
    func testStoredFinishIsOfferedAtUnknownEnd(changesEdition: Bool) async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"], pageCount: 0)
        let session = env.makeReaderSession(volume: volume, landAtEnd: true)
        #expect(session.explicitPage == nil)
        server.hold(slug: "vol-1", slot: 199, updated: localTime, isCompleted: true)
        _ = try await prepare(session)

        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        if changesEdition {
            reader.readerMoved(to: turn(volume, edition: "en", to: 12))
        } else {
            reader.readerMoved(to: turn(volume, to: 198))
        }
        let prepared = try await prepare(session)
        reader.show(turn(volume, to: 199))
        reader.opened(with: prepared)
        await settleSyncs(reader)
        if changesEdition {
            reader.readerMoved(to: turn(volume, to: 198))
            await settleSyncs(reader)
        }

        #expect(reader.offer?.pageIndex == 199)
        #expect(server.puts.isEmpty)
    }

    @Test("A reader opened at a chosen place is offered a newer position elsewhere", arguments: [false, true])
    func testOpeningAtChosenPlaceOffers(isBook: Bool) async throws {
        let volume = isBook
            ? try addVolume("vol-1", edition: "novel", mediaKind: .epub)
            : try addVolume("vol-1")
        server.hold(slug: "vol-1", edition: volume.editions[0].key, slot: 150, updated: localTime)
        let place = BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0)
        let session = isBook
            ? env.makeReaderSession(volume: volume, bookLocator: place)
            : env.makeReaderSession(volume: volume, page: 0)
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        reader.opened(with: try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            explicitPage: session.explicitPage
        ))

        #expect(reader.offer?.pageIndex == 150)
    }

    // MARK: - A scroll inside the page the reader opened at

    @MainActor
    private final class Page {
        var hasBeenScrolled = false
    }

    @Test("A scroll begun before the answer keeps its page, with the server's position on offer")
    func testScrollInsideOpeningPageKeepsIt() async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let page = Page()
        let reader = ReaderProgressSession(
            environment: env,
            session: env.makeReaderSession(volume: volume),
            hasBeenScrolled: { page.hasBeenScrolled }
        )
        reader.open()
        #expect(!reader.hasMoved)
        page.hasBeenScrolled = true
        #expect(reader.hasMoved)
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        #expect(reader.offer?.pageIndex == 150)

        // The same scroll goes on to the next page.
        reader.readerMoved(to: turn(volume, to: 11), began: 0)
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)

        reader.dismissOffer()
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.slot) == [11])
    }

    @Test("A scroll inside the page is not a turn: nothing is sent or left to send")
    func testScrollInsideOpeningPageIsNotSent() async throws {
        let volume = try addVolume("vol-1")
        let reader = ReaderProgressSession(
            environment: env,
            session: env.makeReaderSession(volume: volume),
            hasBeenScrolled: { true }
        )
        reader.open()
        reader.opened(with: try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        reader.close()
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume) == nil)
    }

    // MARK: - A reader that already stands at the server's position

    /// Opens the end of a volume the way going back from the next one does.
    private func openEnd(of volume: Volume) async throws -> ReaderProgressSession {
        let session = env.makeReaderSession(volume: volume, preferredMediaKind: volume.mediaKind, landAtEnd: true)
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        let prepared = try await prepare(session)
        reader.show(turn(volume, to: 199))
        reader.opened(with: prepared)
        await env.waitForPendingProgressSyncs()
        return reader
    }

    /// The app comes back to an open reader after another device has left a position.
    private func comeBack(to reader: ReaderProgressSession) async {
        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        while let check = reader.serverCheck {
            await check.value
        }
    }

    @Test("A book finished elsewhere is not offered its finish at its end, however often it is opened there")
    func testFinishIsNotOfferedAtBookEnd() async throws {
        let volume = try addVolume("vol-1", edition: "novel", mediaKind: .epub)
        server.hold(slug: "vol-1", edition: "novel", slot: 195, updated: localTime, isCompleted: true)
        for _ in 0..<2 {
            let reader = try await openEnd(of: volume)
            #expect(reader.offer == nil)
            reader.close()
            await settleSyncs(reader)
        }
        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.isCompleted == true)

        let reader = try await openEnd(of: volume)
        reader.readerMoved(to: turn(volume, to: 198))
        await settleSyncs(reader)
        #expect(server.puts.map(\.body.slot) == [198])
    }

    @Test("A finish made elsewhere is kept by a reader at the end, with or without an older offer open", arguments: [195, 199], [false, true])
    func testFinishIsKeptByReaderAtEnd(slot: Int, hasOffer: Bool) async throws {
        let volume = try addVolume("vol-1")
        try savePending(volume, page: 10)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        if hasOffer {
            server.hold(slug: "vol-1", slot: 150, updated: localTime.addingTimeInterval(10))
        }
        let reader = try await openEnd(of: volume)
        #expect(reader.offer?.pageIndex == (hasOffer ? 150 : nil))

        server.hold(slug: "vol-1", slot: slot, updated: Date().addingTimeInterval(3_600), isCompleted: true)
        await comeBack(to: reader)
        #expect(reader.offer == nil)
        reader.close()
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == slot)
        #expect(try stored(volume)?.isCompleted == true)
    }

    @Test("A turn the last reader left gives way to a newer position at the end the next one opens at", arguments: [false, true])
    func testWaitingTurnGivesWayAtEnd(isFinished: Bool) async throws {
        let volume = try addVolume("vol-1")
        try await closeReaderWithoutAnswer(volume)
        server.hold(slug: "vol-1", slot: 199, updated: Date().addingTimeInterval(3_600), isCompleted: isFinished)

        let reader = try await openEnd(of: volume)
        #expect(reader.offer == nil)
        reader.close()
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == 199)
        #expect(try stored(volume)?.isCompleted == isFinished)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("A turn waiting in the edition changed to gives way to a newer position at the end it lands on", arguments: [false, true])
    func testWaitingTurnGivesWayWhereEditionChangeLands(isFinished: Bool) async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        let reader = try await openReader(volume, edition: "raw", at: 199)
        server.setFailing(["GET /api/works/vol-1/progress"])
        reader.readerMoved(to: turn(volume, edition: "en", to: 11))
        reader.readerMoved(to: turn(volume, edition: "en", to: 12))
        while let check = reader.serverCheck {
            await check.value
        }
        server.setFailing([])
        server.hold(slug: "vol-1", edition: "en", slot: 199, updated: Date().addingTimeInterval(3_600), isCompleted: isFinished)

        var last = turn(volume, edition: "raw", to: 199)
        last.isCompleted = true
        reader.readerMoved(to: last)
        last.editionKey = "en"
        reader.readerMoved(to: last)
        await settleSyncs(reader)
        #expect(reader.offer == nil)
        #expect(server.puts.filter { $0.body.edition == "en" }.isEmpty)
        #expect(try stored(volume, edition: "en")?.pageIndex == 199)
        #expect(try stored(volume, edition: "en")?.isCompleted == isFinished)

        reader.readerMoved(to: turn(volume, edition: "en", to: 198))
        await settleSyncs(reader)
        #expect(server.puts.last?.body.slot == 198)
    }

    @Test("A finish on the screen turned to is kept, and shown in the library, when the reader has closed")
    func testFinishOnScreenIsKeptWhenReaderCloses() async throws {
        let volume = try addVolume("vol-1")
        let session = env.makeReaderSession(volume: volume)
        let reader = ReaderProgressSession(
            environment: env,
            session: session,
            isShowing: { [194, 195].contains($0.pageIndex) }
        )
        reader.open()
        reader.readerMoved(to: turn(volume, to: 194))
        server.hold(slug: "vol-1", slot: 195, updated: localTime, isCompleted: true)
        reader.close()
        env.finishReaderSession(seriesID: volume.seriesID)
        #expect(env.series.first?.unreadCount == 1)
        while let check = reader.serverCheck {
            await check.value
        }

        #expect(env.series.first?.unreadCount == 0)
        await settleSyncs(reader)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.isCompleted == true)
    }

    @Test("A finish on screen does not keep a turn in the other edition waiting", arguments: [195, 199], [false, true])
    func testOtherEditionIsSentFromFinishOnScreen(slot: Int, isClosing: Bool) async throws {
        let volume = try addVolume("vol-1", otherComics: ["en"])
        server.setFailing(["GET /api/works/vol-1/progress"])
        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.openedWithoutAnswer()
        reader.readerMoved(to: turn(volume, to: 20))
        reader.readerMoved(to: turn(volume, edition: "en", to: 30))
        reader.readerMoved(to: turn(volume, edition: "en", to: 31))
        reader.readerMoved(to: turn(volume, to: 199))
        while let check = reader.serverCheck {
            await check.value
        }
        server.setFailing([])
        server.hold(slug: "vol-1", slot: slot, updated: localTime, isCompleted: true)
        if isClosing {
            reader.close()
            while let check = reader.serverCheck {
                await check.value
            }
        } else {
            await comeBack(to: reader)
        }
        await env.waitForPendingProgressSyncs()

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.edition) == ["en"])
        #expect(server.puts.map(\.body.slot) == [31])
        #expect(try stored(volume)?.isCompleted == true)
    }

    @Test("Finishing here is sent over the same page left unfinished elsewhere", arguments: [false, true])
    func testFinishIsSentOverUnfinishedEnd(isUnderOffer: Bool) async throws {
        let volume = try addVolume("vol-1")
        let reader = try await openReader(volume, at: 100)
        var last = turn(volume, to: 199)
        last.isCompleted = true
        reader.sceneLeftForeground()
        server.hold(slug: "vol-1", slot: isUnderOffer ? 150 : 199, updated: localTime)
        if isUnderOffer {
            await comeBack(to: reader)
            #expect(reader.offer?.pageIndex == 150)
            reader.readerMoved(to: last, began: 0)
            server.hold(slug: "vol-1", slot: 199, updated: localTime.addingTimeInterval(10))
        } else {
            reader.readerMoved(to: last)
        }
        await comeBack(to: reader)
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(server.puts.map(\.body.slot) == [199])
        #expect(server.puts.last?.body.end != nil)
        #expect(try stored(volume)?.isCompleted == true)
    }

    @Test("A turn waiting in a book keeps its exact place when another device reached the same page")
    func testWaitingTurnKeepsExactPlace() async throws {
        let volume = try addVolume("vol-1", edition: "novel", mediaKind: .epub)
        let place = BookLocator(chapterIndex: 7, chapterProgress: 0.5, bookProgress: 150.0 / 199.0)
        server.setFailing(["GET /api/works/vol-1/progress"])
        let first = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        first.open()
        first.readerMoved(to: turn(volume, to: 150, locator: place))
        first.close()
        await settleSyncs(first)

        let reader = ReaderProgressSession(environment: env, session: env.makeReaderSession(volume: volume))
        reader.open()
        reader.show(turn(volume, to: 150, locator: place))
        reader.openedWithoutAnswer()
        server.setFailing([])
        server.hold(slug: "vol-1", edition: "novel", slot: 150, updated: Date().addingTimeInterval(3_600))
        await comeBack(to: reader)
        await settleSyncs(reader)

        #expect(reader.offer == nil)
        #expect(try stored(volume)?.bookLocator == place)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    // MARK: - Editions the work detail does not list

    @Test("A position in an edition the work detail does not list is neither followed nor overwritten")
    func testPositionInUnlistedEditionIsUnknown() async throws {
        let volume = try addVolume("vol-1", edition: "fr")
        try savePending(volume, page: 10)
        server.hold(slug: "vol-1", edition: "fr", slot: 150, updated: localTime.addingTimeInterval(3_600))

        await env.syncPendingProgress()
        #expect(try stored(volume)?.pageIndex == 10)

        let prepared = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prepared.resolvedPageIndex == 10)
        #expect(prepared.adoptedProgress.isEmpty)

        let reader = try await openReader(volume, at: 10)
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)
        #expect(reader.offer == nil)
        #expect(server.puts.isEmpty)
        #expect(try stored(volume)?.pageIndex == 11)
        #expect(try env.progressStore.fetchUnsyncedProgress().count == 1)

        reader.sceneLeftForeground()
        reader.sceneReturnedToForeground()
        await settleSyncs(reader)
        #expect(reader.offer == nil)
        #expect(try stored(volume)?.pageIndex == 11)
    }

    @Test("A turn in an edition the work detail did not list is still compared once it does", arguments: [false, true])
    func testUnlistedEditionIsComparedOnceListed(returning: Bool) async throws {
        let volume = try addVolume("vol-1", edition: "fr")
        try savePending(volume, page: 10)
        try env.progressStore.markSynced(volumeID: volume.id, editionKey: "fr")
        server.hold(slug: "vol-1", edition: "fr", slot: 150, updated: localTime.addingTimeInterval(3_600))
        let reader = try await openReader(volume, at: 10)
        if returning {
            reader.sceneLeftForeground()
            reader.sceneReturnedToForeground()
            await settleSyncs(reader)
        }

        server.listFrench()
        // Opening the volume elsewhere in the app reads its detail again.
        _ = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        reader.readerMoved(to: turn(volume, to: 11))
        await settleSyncs(reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
    }
}

@Suite("Reader position gate")
struct ReaderPositionGateTests {
    private let now = Date(timeIntervalSince1970: 1_797_010_000)

    private func at(_ page: Int, edition: String = "raw") -> ReadingProgress {
        ReadingProgress(
            volumeID: "v",
            editionKey: edition,
            pageIndex: page,
            totalPages: 200,
            updatedAt: Date(timeIntervalSince1970: 1_797_000_000 + Double(page))
        )
    }

    /// A reader that opened at page 10 and settled, then left the foreground.
    private func returnedGate() -> ReaderPositionGate {
        var gate = ReaderPositionGate(readsServer: true)
        _ = gate.answered(.notNewer, isOnScreen: false)
        gate.show(at(10))
        _ = gate.leaveForeground()
        return gate
    }

    private func offeringGate() -> ReaderPositionGate {
        var gate = ReaderPositionGate(readsServer: true)
        _ = gate.moved(to: at(11))
        _ = gate.answered(.newer(at(150)), isOnScreen: false)
        return gate
    }

    @Test("A reader that has not been moved follows the server")
    func testOpeningUnmoved() {
        var gate = ReaderPositionGate(readsServer: true)
        #expect(gate.answered(.newer(at(150)), isOnScreen: false) == .sendSaved)
        #expect(gate.phase == .settled)
    }

    @Test("A moved reader is offered a newer position, and its turn waits")
    func testOpeningMoved() {
        var gate = ReaderPositionGate(readsServer: true)
        #expect(gate.moved(to: at(11)) == .saveUnsent(at(11)))
        #expect(gate.answered(.newer(at(150)), isOnScreen: false) == .keepServer(at(150)))
        #expect(gate.offer == at(150))
    }

    @Test("A report of where an unmoved reader stands saves nothing and still lets it follow the server")
    func testStandingReport() {
        var gate = ReaderPositionGate(readsServer: true)
        gate.show(at(10))
        #expect(gate.moved(to: at(9), began: nil) == .none)
        #expect(gate.place == at(9))
        #expect(!gate.hasMoved)
        #expect(gate.answered(.newer(at(150)), isOnScreen: false) == .sendSaved)
        #expect(gate.moved(to: at(8), began: nil) == .none)
        #expect(gate.close() == .none)
        #expect(gate.phase == .closed)
    }

    @Test("A report of where the reader stands answers no offer and takes no accepted place back")
    func testStandingReportUnderAnOffer() {
        var gate = returnedGate()
        _ = gate.answered(.newer(at(150)), isOnScreen: false)
        #expect(gate.moved(to: at(9), began: nil) == .none)
        #expect(gate.offer == at(150))
        #expect(gate.accept() == at(150))
        #expect(gate.moved(to: at(9), began: nil) == .none)
        #expect(gate.place == at(150))
    }

    @Test("A turn to the last page is a finish when the page before it was only opened at")
    func testTurnToTheEndFromTheOpeningPage() {
        func inBook(isCompleted: Bool) -> ReadingProgress {
            var progress = at(4)
            progress.isCompleted = isCompleted
            progress.bookLocator = BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.5, blockIndex: 4)
            return progress
        }
        var gate = returnedGate()
        #expect(gate.moved(to: inBook(isCompleted: false), began: nil) == .none)
        _ = gate.answered(.newer(at(150)), isOnScreen: false)
        let end = inBook(isCompleted: true)
        #expect(gate.moved(to: end, began: .infinity) == .saveAndSend(end))
        #expect(gate.offer == nil)
    }

    @Test("Reading on at the last page a book opened at answers an offer with the finish")
    func testReadingOnAtTheEndUnderAnOffer() {
        var end = at(199)
        end.isCompleted = true
        end.bookLocator = BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 1, blockIndex: 199)
        var gate = returnedGate()
        _ = gate.moved(to: end, began: nil)
        _ = gate.answered(.newer(at(150)), isOnScreen: false)
        #expect(gate.moved(to: end, began: nil) == .none)
        #expect(gate.moved(to: end, began: .infinity) == .saveAndSend(end))
        #expect(gate.offer == nil)

        // A swipe under way when the offer appeared answers nothing, and closing sends the finish.
        var drifting = returnedGate()
        _ = drifting.moved(to: end, began: nil)
        _ = drifting.answered(.newer(at(150)), isOnScreen: false, uptime: 100)
        #expect(drifting.moved(to: end, began: 99) == .none)
        #expect(drifting.offer == at(150))
        end.updatedAt = now
        #expect(drifting.close(now: now) == .saveAndSend(end))
    }

    @Test("Nothing is offered when the local position is newer")
    func testLocalNewer() {
        var gate = ReaderPositionGate(readsServer: true)
        _ = gate.moved(to: at(11))
        #expect(gate.answered(.notNewer, isOnScreen: false) == .sendSaved)
        #expect(gate.offer == nil)
        #expect(gate.moved(to: at(12)) == .saveAndSend(at(12)))
    }

    @Test("Nothing is offered when the server's position is already on screen")
    func testSamePlace() {
        var samePage = ReaderPositionGate(readsServer: true)
        _ = samePage.moved(to: at(11))
        #expect(samePage.answered(.newer(at(11)), isOnScreen: false) == .sendSaved)
        #expect(samePage.offer == nil)

        // Page 12 shares a spread with page 11.
        var sameSpread = ReaderPositionGate(readsServer: true)
        _ = sameSpread.moved(to: at(11))
        #expect(sameSpread.answered(.newer(at(12)), isOnScreen: true) == .sendSaved)
        #expect(sameSpread.offer == nil)
    }

    @Test("Accepting goes to the server's position")
    func testAccept() {
        var gate = offeringGate()
        #expect(gate.accept() == at(150))
        #expect(gate.offer == nil)
        #expect(gate.place == at(150))
        #expect(gate.moved(to: at(151)) == .saveAndSend(at(151)))
    }

    @Test("Dismissing sends the place on screen as the newest")
    func testDismiss() {
        var gate = offeringGate()
        var kept = at(11)
        kept.updatedAt = now
        #expect(gate.dismiss(now: now) == .saveAndSend(kept))
        #expect(gate.offer == nil)
    }

    @Test("Only a further turn passes the offer, not the same page reported again")
    func testFurtherTurn() {
        var gate = offeringGate()
        #expect(gate.moved(to: at(11)) == .none)
        #expect(gate.offer == at(150))
        #expect(gate.moved(to: at(12)) == .saveAndSend(at(12)))
        #expect(gate.offer == nil)
    }

    @Test("Closing with the offer unanswered sends nothing more")
    func testClosedUnanswered() {
        var gate = offeringGate()
        _ = gate.close()
        #expect(gate.phase == .closed)
        #expect(gate.moved(to: at(12)) == .none)
    }

    @Test("Closing before the server answers waits for the answer")
    func testClosedBeforeAnswer() {
        var newer = ReaderPositionGate(readsServer: true)
        _ = newer.moved(to: at(11))
        _ = newer.close()
        #expect(newer.answered(.newer(at(150)), isOnScreen: false) == .keepServer(at(150)))
        #expect(newer.phase == .closed)

        var older = ReaderPositionGate(readsServer: true)
        _ = older.moved(to: at(11))
        _ = older.close()
        #expect(older.answered(.notNewer, isOnScreen: false) == .sendSaved)

        var unknown = ReaderPositionGate(readsServer: true)
        _ = unknown.moved(to: at(11))
        _ = unknown.close()
        #expect(unknown.answered(.unknown, isOnScreen: false) == .none)
        #expect(unknown.phase == .closed)
    }

    @Test("Coming back offers a newer position whether or not the reader has moved")
    func testReturnWithNewerPosition() {
        var unmoved = returnedGate()
        #expect(unmoved.answered(.newer(at(150)), isOnScreen: false) == .keepServer(at(150)))
        #expect(unmoved.offer == at(150))

        var moved = returnedGate()
        #expect(moved.moved(to: at(11)) == .saveUnsent(at(11)))
        #expect(moved.answered(.newer(at(150)), isOnScreen: false) == .keepServer(at(150)))
        #expect(moved.offer == at(150))
    }

    @Test("Coming back without a newer position sends the waiting turn")
    func testReturnWithoutNewerPosition() {
        var gate = returnedGate()
        _ = gate.moved(to: at(11))
        #expect(gate.answered(.notNewer, isOnScreen: false) == .sendSaved)
        #expect(gate.phase == .settled)
    }

    @Test("A failed read keeps turns waiting")
    func testFailedRead() {
        var opening = ReaderPositionGate(readsServer: true)
        _ = opening.moved(to: at(11))
        #expect(opening.answered(.unknown, isOnScreen: false) == .none)
        #expect(opening.moved(to: at(12)) == .saveUnsent(at(12)))

        var returned = returnedGate()
        #expect(returned.answered(.unknown, isOnScreen: false) == .none)
        #expect(returned.moved(to: at(11)) == .saveUnsent(at(11)))
    }

    @Test("Coming back to an open offer follows the server as it moves")
    func testReturnToOpenOffer() {
        var gate = offeringGate()
        _ = gate.leaveForeground()
        #expect(gate.answered(.unknown, isOnScreen: false) == .none)
        #expect(gate.offer == at(150))
        #expect(gate.answered(.newer(at(160)), isOnScreen: false) == .keepServer(at(160)))
        #expect(gate.offer == at(160))
    }

    @Test("An offer answered after the app left waits for the server to be read again")
    func testOfferAnsweredOutOfDate() {
        var accepted = offeringGate()
        _ = accepted.leaveForeground()
        #expect(accepted.accept() == at(150))
        #expect(accepted.phase == .unread)
        #expect(accepted.moved(to: at(151)) == .saveUnsent(at(151)))

        var dismissed = offeringGate()
        _ = dismissed.leaveForeground()
        var kept = at(11)
        kept.updatedAt = now
        #expect(dismissed.dismiss(now: now) == .saveUnsent(kept))
        #expect(dismissed.phase == .unread)

        var passed = offeringGate()
        _ = passed.leaveForeground()
        #expect(passed.moved(to: at(12)) == .saveUnsent(at(12)))
        #expect(passed.answered(.notNewer, isOnScreen: false) == .sendSaved)
    }

    @Test("An offer stands when the server has nothing newer, and is up to date again")
    func testStandingOffer() {
        var gate = offeringGate()
        _ = gate.leaveForeground()
        #expect(gate.answered(.notNewer, isOnScreen: false) == .none)
        #expect(gate.offer == at(150))
        #expect(gate.moved(to: at(12)) == .saveAndSend(at(12)))
    }

    @Test("An opening answered after the app left has to ask again")
    func testOpeningAnsweredOutOfDate() {
        var unchanged = ReaderPositionGate(readsServer: true)
        _ = unchanged.moved(to: at(11))
        _ = unchanged.leaveForeground()
        #expect(unchanged.answered(.notNewer, isOnScreen: false) == .none)
        #expect(unchanged.phase == .unread)
        #expect(unchanged.answered(.notNewer, isOnScreen: false) == .sendSaved)

        var newer = ReaderPositionGate(readsServer: true)
        _ = newer.moved(to: at(11))
        _ = newer.leaveForeground()
        #expect(newer.answered(.newer(at(150)), isOnScreen: false) == .keepServer(at(150)))
        #expect(newer.isOutOfDate)

        var unknown = ReaderPositionGate(readsServer: true)
        _ = unknown.moved(to: at(11))
        _ = unknown.leaveForeground()
        _ = unknown.answered(.unknown, isOnScreen: false)
        #expect(unknown.answered(.notNewer, isOnScreen: false) == .sendSaved)

        var closed = ReaderPositionGate(readsServer: true)
        _ = closed.moved(to: at(11))
        _ = closed.leaveForeground()
        _ = closed.close()
        #expect(closed.answered(.notNewer, isOnScreen: false) == .sendSaved)
    }

    @Test("A turn the last reader left is offered the server's position before this reader has moved")
    func testConflictingPosition() {
        var gate = ReaderPositionGate(readsServer: true)
        gate.show(at(11))
        #expect(gate.answered(.conflicting(at(150)), isOnScreen: false) == .keepServer(at(150)))
        #expect(gate.offer == at(150))

        var samePage = ReaderPositionGate(readsServer: true)
        samePage.show(at(11))
        #expect(samePage.answered(.conflicting(at(11)), isOnScreen: false) == .keepServer(at(11)))
        #expect(samePage.phase == .settled)
    }

    private func finished(_ page: Int) -> ReadingProgress {
        var progress = at(page)
        progress.isCompleted = true
        return progress
    }

    @Test("A reader at the last page has nothing to go to when the volume was finished elsewhere", arguments: [195, 199])
    func testFinishAtEnd(page: Int) {
        var opened = ReaderPositionGate(readsServer: true)
        opened.show(at(199))
        #expect(opened.answered(.newer(finished(page)), isOnScreen: false, followsServer: false) == .keepServer(finished(page)))
        #expect(opened.phase == .settled)
        #expect(opened.moved(to: at(198)) == .saveAndSend(at(198)))

        var offering = ReaderPositionGate(readsServer: true)
        offering.show(at(199))
        _ = offering.answered(.newer(at(150)), isOnScreen: false, followsServer: false)
        #expect(offering.offer == at(150))
        #expect(offering.answered(.newer(finished(page)), isOnScreen: false) == .keepServer(finished(page)))
        #expect(offering.phase == .settled)

        var elsewhere = ReaderPositionGate(readsServer: true)
        elsewhere.show(at(198))
        _ = elsewhere.answered(.newer(finished(page)), isOnScreen: false, followsServer: false)
        #expect(elsewhere.offer == finished(page))

        // Without a page count, no page is known to be the last.
        var uncounted = ReaderPositionGate(readsServer: true)
        var place = at(198)
        place.totalPages = 0
        uncounted.show(place)
        _ = uncounted.answered(.newer(finished(page)), isOnScreen: false, followsServer: false)
        #expect(uncounted.offer == finished(page))
    }

    @Test("A page turned to takes nothing back from a finish on the same screen, and a finish here is sent")
    func testTurnOverServerPositionOnScreen() {
        var unfinished = ReaderPositionGate(readsServer: true)
        _ = unfinished.moved(to: at(194))
        #expect(unfinished.answered(.newer(finished(195)), isOnScreen: true) == .keepServer(finished(195)))
        #expect(unfinished.phase == .settled)

        var finishing = ReaderPositionGate(readsServer: true)
        _ = finishing.moved(to: finished(199))
        #expect(finishing.answered(.newer(at(199)), isOnScreen: false) == .sendSaved)

        var finishedTwice = ReaderPositionGate(readsServer: true)
        _ = finishedTwice.moved(to: finished(199))
        #expect(finishedTwice.answered(.newer(finished(195)), isOnScreen: false) == .keepServer(finished(195)))

        // Landing on the last page after a change of edition finishes nothing.
        var landing = returnedGate()
        var last = finished(199)
        last.editionKey = "en"
        #expect(landing.moved(to: last) == .askAgain)
        let left = at(199, edition: "en")
        #expect(landing.answered(.newer(left), isOnScreen: false) == .keepServer(left))
        #expect(landing.phase == .settled)
    }

    @Test("The server's position on the page of a book on screen keeps the exact place")
    func testExactPlaceIsKept() {
        var place = at(150)
        place.bookLocator = BookLocator(chapterIndex: 7, chapterProgress: 0.5, bookProgress: 0.753)
        var rounded = finished(150)
        rounded.bookLocator = BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 150.0 / 199.0)
        var gate = ReaderPositionGate(readsServer: true)
        gate.show(place)

        var kept = rounded
        kept.bookLocator = place.bookLocator
        #expect(gate.answered(.newer(rounded), isOnScreen: false, followsServer: false) == .keepServer(kept))

        // The place is in view, but the page on screen is another.
        var next = rounded
        next.pageIndex = 151
        var beside = ReaderPositionGate(readsServer: true)
        beside.show(place)
        #expect(beside.answered(.newer(next), isOnScreen: true, followsServer: false) == .keepServer(next))
    }

    @Test("A place in a book whose page count is unknown is not taken for the page it is numbered as")
    func testPlaceWithoutPageCount() {
        var end = at(0)
        end.totalPages = 0
        end.bookLocator = BookLocator(chapterIndex: 9, chapterProgress: 1, bookProgress: 1)
        for answer in [ReaderPositionGate.ServerAnswer.newer(at(0)), .conflicting(at(0))] {
            var gate = ReaderPositionGate(readsServer: true)
            gate.show(end)
            #expect(gate.answered(answer, isOnScreen: false, followsServer: false) == .keepServer(at(0)))
            #expect(gate.offer == at(0))
        }

        // A comic's page is numbered without a count.
        var page = at(0)
        page.totalPages = 0
        var comic = ReaderPositionGate(readsServer: true)
        comic.show(page)
        #expect(comic.answered(.newer(at(0)), isOnScreen: false, followsServer: false) == .keepServer(at(0)))
        #expect(comic.phase == .settled)
    }

    @Test("A position already on screen settles a reader only if the server was read since the app left")
    func testPositionOnScreenOutOfDate() {
        var gate = ReaderPositionGate(readsServer: true)
        gate.show(at(199))
        _ = gate.leaveForeground()
        #expect(gate.answered(.newer(finished(199)), isOnScreen: false, followsServer: false) == .keepServer(finished(199)))
        #expect(gate.phase == .unread)
    }

    @Test("An opening can start again until the reader moves or closes")
    func testOpeningAgain() {
        let answers: [ReaderPositionGate.ServerAnswer] = [.unknown, .notNewer, .conflicting(at(150))]
        for answer in answers {
            var unmoved = ReaderPositionGate(readsServer: true)
            _ = unmoved.answered(answer, isOnScreen: false)
            #expect(unmoved.phase != .opening)
            var moved = unmoved
            unmoved.open()
            #expect(unmoved.phase == .opening)
            #expect(unmoved.offer == nil)

            _ = moved.moved(to: at(11))
            let phase = moved.phase
            moved.open()
            #expect(moved.phase == phase)
        }
        var closed = ReaderPositionGate(readsServer: true)
        _ = closed.close()
        closed.open()
        #expect(closed.phase == .closed)
        var withoutServer = ReaderPositionGate(readsServer: false)
        withoutServer.open()
        #expect(withoutServer.phase == .settled)

        var left = ReaderPositionGate(readsServer: true)
        _ = left.leaveForeground()
        left.open()
        #expect(left.answered(.notNewer, isOnScreen: false) == .sendSaved)
    }

    @Test("Dismissing is a choice that closing still waits to send")
    func testClosingAfterDismissingOutOfDateOffer() {
        var gate = returnedGate()
        _ = gate.answered(.newer(at(150)), isOnScreen: false)
        _ = gate.leaveForeground()
        _ = gate.dismiss(now: now)
        _ = gate.close()
        #expect(gate.phase == .closing)
    }

    @Test("A turn whose gesture began before the offer appeared does not answer it")
    func testTurnBegunBeforeOffer() {
        var gate = ReaderPositionGate(readsServer: true)
        _ = gate.moved(to: at(11), began: 100)
        _ = gate.answered(.newer(at(150)), isOnScreen: false, uptime: 101)
        #expect(gate.moved(to: at(12), began: 100) == .none)
        #expect(gate.moved(to: at(13), began: 101) == .none)
        #expect(gate.offer == at(150))
        #expect(gate.place == at(13))
        #expect(gate.moved(to: at(14), began: 101.1) == .saveAndSend(at(14)))
        #expect(gate.offer == nil)
    }

    @Test("A page passed by a scroll that accepting the offer cut short is not a turn")
    func testScrollCutShortByAccepting() {
        var gate = ReaderPositionGate(readsServer: true)
        _ = gate.moved(to: at(11), began: 100)
        _ = gate.answered(.newer(at(150)), isOnScreen: false, uptime: 101)
        #expect(gate.accept(uptime: 102) == at(150))
        #expect(gate.moved(to: at(12), began: 100) == .none)
        #expect(gate.place == at(150))
        #expect(gate.moved(to: at(151), began: 103) == .saveAndSend(at(151)))
    }

    @Test("Asking again about the same offer does not start it afresh, and a later position does")
    func testOfferAppearsAgain() {
        var same = ReaderPositionGate(readsServer: true)
        _ = same.moved(to: at(11), began: 100)
        _ = same.answered(.newer(at(150)), isOnScreen: false, uptime: 101)
        _ = same.answered(.newer(at(150)), isOnScreen: false, uptime: 200)
        #expect(same.moved(to: at(12), began: 150) == .saveAndSend(at(12)))

        var later = ReaderPositionGate(readsServer: true)
        _ = later.moved(to: at(11), began: 100)
        _ = later.answered(.newer(at(150)), isOnScreen: false, uptime: 101)
        _ = later.answered(.newer(at(160)), isOnScreen: false, uptime: 200)
        #expect(later.moved(to: at(12), began: 150) == .none)
        #expect(later.offer == at(160))
    }

    @Test("Closing on the last page sends it only when the reader turned to it under the offer")
    func testClosingOnLastPage() {
        var last = at(199)
        last.isCompleted = true
        var kept = last
        kept.updatedAt = now

        var underOffer = ReaderPositionGate(readsServer: true)
        _ = underOffer.moved(to: at(11), began: 100)
        _ = underOffer.answered(.newer(at(150)), isOnScreen: false, uptime: 101)
        _ = underOffer.moved(to: last, began: 100)
        #expect(underOffer.close(now: now) == .saveAndSend(kept))

        // Another device has read on since the last page was reached.
        var readOn = ReaderPositionGate(readsServer: true)
        _ = readOn.moved(to: at(11), began: 100)
        _ = readOn.answered(.newer(at(150)), isOnScreen: false, uptime: 101)
        _ = readOn.moved(to: last, began: 100)
        _ = readOn.answered(.newer(at(160)), isOnScreen: false, uptime: 102)
        #expect(readOn.close(now: now) == .none)

        // Finished and sent, and since then started again on another device.
        var restarted = ReaderPositionGate(readsServer: true)
        _ = restarted.answered(.notNewer, isOnScreen: false)
        _ = restarted.moved(to: last, began: 100)
        _ = restarted.leaveForeground()
        _ = restarted.answered(.newer(at(5)), isOnScreen: false, uptime: 101)
        #expect(restarted.close(now: now) == .none)
        #expect(restarted.phase == .closed)
    }

    @Test("Changing edition asks about the new one, whatever the reader was waiting for")
    func testChangingEdition() {
        var settled = ReaderPositionGate(readsServer: true)
        settled.show(at(10))
        _ = settled.answered(.notNewer, isOnScreen: false)
        #expect(settled.moved(to: at(10, edition: "en"), began: 100) == .askAgain)
        #expect(settled.phase == .unread)
        #expect(settled.moved(to: at(11, edition: "en"), began: 100) == .saveUnsent(at(11, edition: "en")))

        var offering = offeringGate()
        #expect(offering.moved(to: at(11, edition: "en"), began: .infinity) == .askAgain)
        #expect(offering.offer == nil)
        #expect(offering.answered(.newer(at(150, edition: "en")), isOnScreen: false)
            == .keepServer(at(150, edition: "en")))

        var opening = ReaderPositionGate(readsServer: true)
        opening.show(at(10))
        #expect(opening.moved(to: at(10, edition: "en"), began: 100) == .askAgain)
        #expect(opening.phase == .opening)
        #expect(opening.hasMoved)
        #expect(opening.answered(.newer(at(150, edition: "en")), isOnScreen: false)
            == .keepServer(at(150, edition: "en")))
    }

    @Test("The page an edition change lands on is not a turn when it is reported again or is the last")
    func testLandingPage() {
        var last = at(199, edition: "en")
        last.isCompleted = true
        var gate = ReaderPositionGate(readsServer: true)
        gate.show(at(10))
        _ = gate.answered(.notNewer, isOnScreen: false)
        _ = gate.moved(to: last, began: 100)
        #expect(gate.moved(to: last, began: 100) == .none)
        _ = gate.answered(.newer(at(150, edition: "en")), isOnScreen: false, uptime: 101)
        #expect(gate.moved(to: last, began: 102) == .none)
        #expect(gate.close(now: now) == .none)
    }

    @Test("A source without a server saves every turn at once, and the page an edition opens at")
    func testWithoutServer() {
        var gate = ReaderPositionGate(readsServer: false)
        #expect(gate.moved(to: at(11)) == .saveAndSend(at(11)))
        #expect(gate.moved(to: at(11, edition: "en")) == .saveAndSend(at(11, edition: "en")))
    }

    /// A page in the last block of a book. The pages after that block's text have the same place as the page it is on.
    private func inTheLastBlock(isCompleted: Bool = false) -> ReadingProgress {
        var progress = at(199, edition: "novel")
        progress.isCompleted = isCompleted
        progress.bookLocator = BookLocator(
            chapterIndex: 0,
            chapterProgress: 0,
            bookProgress: isCompleted ? 1 : 0.99,
            blockIndex: 199
        )
        return progress
    }

    /// A reader whose change of edition, begun at 100, landed on `landing`, and that has had the server's answer.
    private func landedGate(on landing: ReadingProgress) -> ReaderPositionGate {
        var gate = ReaderPositionGate(readsServer: true)
        _ = gate.moved(to: at(11), began: 90)
        _ = gate.answered(.notNewer, isOnScreen: false)
        #expect(gate.moved(to: landing, began: 100) == .askAgain)
        _ = gate.answered(.notNewer, isOnScreen: false)
        return gate
    }

    /// A reader on a page in the last block, turned to at 100, with an offer since 101.
    private func gateOfferingInTheLastBlock() -> ReaderPositionGate {
        var gate = ReaderPositionGate(readsServer: true)
        _ = gate.moved(to: inTheLastBlock(), began: 100)
        _ = gate.answered(.newer(at(150, edition: "novel")), isOnScreen: false, uptime: 101)
        return gate
    }

    @Test("A turn to the last page of a book is a turn, though the page landed on has the same block")
    func testFinishInTheBlockOfTheLandingPage() {
        let last = inTheLastBlock(isCompleted: true)
        var gate = landedGate(on: inTheLastBlock())
        #expect(gate.moved(to: inTheLastBlock(), began: 101) == .none)
        #expect(gate.moved(to: last, began: 102) == .saveAndSend(last))

        // Landing there finishes nothing. A turn back and forth does.
        var landing = landedGate(on: last)
        #expect(landing.moved(to: last, began: 101) == .none)
        #expect(landing.moved(to: inTheLastBlock(), began: 102) == .none)
        #expect(landing.moved(to: last, began: 103) == .saveAndSend(last))
    }

    @Test("A turn to the last page of a book answers an offer, though the page before has the same block")
    func testFinishInTheBlockOfThePageUnderAnOffer() {
        let last = inTheLastBlock(isCompleted: true)
        var turned = gateOfferingInTheLastBlock()
        #expect(turned.moved(to: inTheLastBlock(), began: 102) == .none)
        #expect(turned.moved(to: last, began: 103) == .saveAndSend(last))
        #expect(turned.offer == nil)

        // Begun before the offer appeared.
        var underWay = ReaderPositionGate(readsServer: true)
        _ = underWay.moved(to: inTheLastBlock(), began: 99)
        _ = underWay.answered(.newer(at(150, edition: "novel")), isOnScreen: false, uptime: 101)
        #expect(underWay.moved(to: last, began: 100) == .none)
        #expect(underWay.offer == at(150, edition: "novel"))
        #expect(underWay.close(now: now) == .none)

        // Back from the end, and the end reported again.
        var finished = ReaderPositionGate(readsServer: true)
        _ = finished.moved(to: last, began: 100)
        _ = finished.answered(.newer(at(150, edition: "novel")), isOnScreen: false, uptime: 101)
        #expect(finished.moved(to: last, began: 102) == .none)
        #expect(finished.moved(to: inTheLastBlock(), began: 103) == .none)
        #expect(finished.offer == at(150, edition: "novel"))
    }

    /// Going back from the next volume opens a book at its end.
    @Test("The page a book opens at answers no offer, though it is the last")
    func testOpeningAtTheEndUnderAnOffer() {
        let last = inTheLastBlock(isCompleted: true)
        var opened = ReaderPositionGate(readsServer: true)
        opened.show(inTheLastBlock())
        _ = opened.answered(.newer(at(50, edition: "novel")), isOnScreen: false, followsServer: false, uptime: 101)
        #expect(opened.moved(to: last, began: 102) == .none)
        #expect(opened.offer == at(50, edition: "novel"))
        #expect(opened.close(now: now) == .none)
    }

    /// The text can end on the page that another layout shows. The report then has the time of the last gesture.
    @Test("A new layout that shows a book's end is no turn to it")
    func testNewLayoutShowsTheEnd() {
        let last = inTheLastBlock(isCompleted: true)
        var landing = landedGate(on: inTheLastBlock())
        #expect(landing.moved(to: last, began: 100) == .none)
        var turnedAfterLanding = landedGate(on: inTheLastBlock())
        _ = turnedAfterLanding.moved(to: inTheLastBlock(), began: 101)
        #expect(turnedAfterLanding.moved(to: last, began: 101) == .none)

        var offering = gateOfferingInTheLastBlock()
        #expect(offering.moved(to: last, began: 100) == .none)
        #expect(offering.offer == at(150, edition: "novel"))
        #expect(offering.close(now: now) == .none)
        var turnedUnderOffer = gateOfferingInTheLastBlock()
        _ = turnedUnderOffer.moved(to: inTheLastBlock(), began: 102)
        #expect(turnedUnderOffer.moved(to: last, began: 102) == .none)
        #expect(turnedUnderOffer.offer == at(150, edition: "novel"))
    }

    /// The readers of comics and of EPUB files number their own pages, and report one again when its layout changes.
    @Test("Only a text block is shared by the last pages", arguments: [
        nil, BookLocator(chapterIndex: 7, chapterProgress: 1, bookProgress: 1),
    ])
    func testFinishWithoutATextBlock(_ locator: BookLocator?) {
        var before = at(199, edition: "novel")
        before.bookLocator = locator
        var last = before
        last.isCompleted = true
        var landing = landedGate(on: before)
        #expect(landing.moved(to: last, began: 102) == .none)

        var offering = ReaderPositionGate(readsServer: true)
        _ = offering.moved(to: before, began: 100)
        _ = offering.answered(.newer(at(150, edition: "novel")), isOnScreen: false, uptime: 101)
        #expect(offering.moved(to: last, began: 102) == .none)
        #expect(offering.offer == at(150, edition: "novel"))
    }

    @Test("A live 409 refusal transitions a settled gate to offering, or stays settled when on screen")
    func testLiveRefusalOnSettledGate() {
        var offering = ReaderPositionGate(readsServer: true)
        offering.show(at(10))
        #expect(offering.answered(.notNewer, isOnScreen: false) == .sendSaved)
        #expect(offering.phase == .settled)
        _ = offering.moved(to: at(11), began: 100)
        #expect(offering.refused(.conflicting(at(150)), isOnScreen: false, uptime: 101) == .keepServer(at(150)))
        #expect(offering.phase == .offering(at(150)))
        #expect(offering.offer == at(150))

        let exact = BookLocator(chapterIndex: 5, chapterProgress: 0.25, bookProgress: 0.5)
        var localBook = at(100, edition: "novel")
        localBook.bookLocator = exact
        var serverBook = at(100, edition: "novel")
        serverBook.bookLocator = BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: 0.5)
        var onScreen = ReaderPositionGate(readsServer: true)
        onScreen.show(localBook)
        _ = onScreen.answered(.notNewer, isOnScreen: false)
        let action = onScreen.refused(.conflicting(serverBook), isOnScreen: true, uptime: 101)
        var expected = serverBook
        expected.bookLocator = exact
        #expect(action == .keepServer(expected))
        #expect(onScreen.phase == .settled)
        #expect(onScreen.offer == nil)
    }
}

@Suite("Checked position saves", .serialized)
@MainActor
final class CheckedPositionSaveTests {
    let server: ProgressServerStub
    private let database: DatabaseManager
    private let suiteName: String
    private let userDefaults: UserDefaults
    let env: AppEnvironment
    let source: Source
    let localTime = Date(timeIntervalSince1970: 1_797_000_000.6)

    init(checkedSaves: Bool = true) async throws {
        let suiteName = "taiyaku.checked.test.\(UUID().uuidString)"
        let userDefaults = InMemoryUserDefaults(suiteName: suiteName)
        let database = try DatabaseManager.inMemory()
        let server = ProgressServerStub(checkedSaves: checkedSaves)
        self.server = server
        self.database = database
        self.suiteName = suiteName
        self.userDefaults = userDefaults
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        self.env = AppEnvironment(
            database: database,
            userDefaults: userDefaults,
            urlSession: URLSession(configuration: config),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await env.storedPathRewrite?.value
        self.source = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(server.host)")!)
        try env.catalogStore.upsertSources([source])
    }

    private init(server: ProgressServerStub, database: DatabaseManager, suiteName: String, userDefaults: UserDefaults) async throws {
        self.server = server
        self.database = database
        self.suiteName = suiteName
        self.userDefaults = userDefaults
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        self.env = AppEnvironment(
            database: database,
            userDefaults: userDefaults,
            urlSession: URLSession(configuration: config),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await env.storedPathRewrite?.value
        self.source = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(server.host)")!)
        try env.catalogStore.upsertSources([source])
    }

    private func cleanup() {
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    private func relaunched() async throws -> CheckedPositionSaveTests {
        try await CheckedPositionSaveTests(server: server, database: database, suiteName: suiteName, userDefaults: userDefaults)
    }

    private func addVolume(
        _ slug: String,
        edition key: String = "raw",
        mediaKind: MediaKind = .comic,
        otherComics: [String] = [],
        withNovel: Bool = false,
        pageCount: Int = 200
    ) throws -> Volume {
        let id = TaiyakuClient.volumeID(sourceID: source.id, slug: slug)
        func makeEdition(_ key: String, _ mediaKind: MediaKind, isDefault: Bool) -> Edition {
            Edition(
                id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: key),
                key: key,
                label: key,
                pageCount: pageCount,
                isDefault: isDefault,
                mediaKind: mediaKind,
                volumeID: id
            )
        }
        let editions = [makeEdition(key, mediaKind, isDefault: true)]
            + otherComics.map { makeEdition($0, .comic, isDefault: false) }
            + (withNovel ? [makeEdition("novel", .epub, isDefault: false)] : [])
        let series = Series(id: "home:series:\(slug)", sourceID: source.id, title: slug, volumeCount: 1, unreadCount: 1)
        let volume = Volume(
            id: id,
            sourceID: source.id,
            seriesID: series.id,
            title: slug,
            mediaKind: mediaKind,
            editions: editions
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: editions,
            pruneMissing: false
        )
        env.reloadFromStore()
        return volume
    }

    private func turn(
        _ volume: Volume,
        edition: String? = nil,
        to page: Int,
        isCompleted: Bool = false,
        locator: BookLocator? = nil
    ) -> ReadingProgress {
        ReadingProgress(
            volumeID: volume.id,
            editionKey: edition ?? volume.editions[0].key,
            pageIndex: page,
            totalPages: 200,
            isCompleted: isCompleted,
            updatedAt: Date(),
            bookLocator: locator
        )
    }

    private func openReader(
        _ volume: Volume,
        edition: String? = nil,
        at page: Int? = nil,
        locator: BookLocator? = nil,
        isShowing: @escaping @MainActor (ReadingProgress) -> Bool = { _ in false }
    ) async throws -> ReaderProgressSession {
        let session = env.makeReaderSession(volume: volume, editionKey: edition)
        let reader = ReaderProgressSession(environment: env, session: session, isShowing: isShowing)
        reader.open()
        let prepared = try await env.prepareTaiyakuReader(
            for: volume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            preferredMediaKind: session.preferredMediaKind
        )
        let shownPage = page ?? prepared.resolvedPageIndex
        let shownEdition = edition ?? prepared.resolvedEditionKey ?? volume.editions[0].key
        let shownLocator = locator ?? prepared.resolvedBookLocator
        reader.show(turn(volume, edition: shownEdition, to: shownPage, locator: shownLocator))
        reader.opened(with: prepared)
        await env.waitForPendingProgressSyncs()
        return reader
    }

    private func settleSyncs(_ reader: ReaderProgressSession) async {
        while let check = reader.serverCheck {
            await check.value
        }
        await env.waitForPendingProgressSyncs()
        await env.syncPendingProgress()
    }

    @Test("Opening seeds known saves, turns send save and knew, and 204 updates confirmed id")
    func testCheckedSaveSendsSaveIDAndKnewAndUpdatesOn204() async throws {
        defer { cleanup() }
        let volume = try addVolume("vol-1", otherComics: ["en"])
        // Seed an older position in "en" and a newer opening position in "raw".
        server.hold(slug: "vol-1", edition: "en", slot: 5, updated: localTime.addingTimeInterval(-60), save: "e1")
        server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: localTime, save: "w1")

        let reader = try await openReader(volume, edition: "raw", at: 10)
        // Opening at "raw" seeds "raw" (w1) without marking unseen "en" (e1) known.
        let seeded = try env.progressStore.buildTurnKnew(volumeID: volume.id)
        #expect(seeded["raw"] == ["w1"])
        #expect(seeded["en"] == nil)

        reader.readerMoved(to: turn(volume, edition: "raw", to: 11))
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.count == 1)
        let firstSave = try #require(server.puts[0].body.save)
        #expect(PositionSaveID.isValid(firstSave))
        #expect(server.puts[0].body.knew == ["raw": ["w1"]])
        #expect(server.puts[0].status == 204)

        reader.readerMoved(to: turn(volume, edition: "raw", to: 12))
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.count == 2)
        let secondSave = try #require(server.puts[1].body.save)
        #expect(secondSave != firstSave)
        #expect(server.puts[1].body.knew == ["raw": [firstSave]])
        #expect(server.puts[1].status == 204)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
        reader.close()
    }

    @Test("Live 409 while settled offers other device position and marks known only after markOfferDrawn")
    func testLive409WhileSettledOffersOtherDevicePosition() async throws {
        defer { cleanup() }
        let volume = try addVolume("vol-1")
        server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: localTime, save: "w1")
        let reader = try await openReader(volume, edition: "raw", at: 10)

        // Another device writes w2 while this reader stays settled.
        server.hold(slug: "vol-1", edition: "raw", slot: 150, updated: localTime.addingTimeInterval(60), save: "w2")

        reader.readerMoved(to: turn(volume, edition: "raw", to: 11))
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.count == 1)
        #expect(server.puts[0].status == 409)
        #expect(server.storedPosition(slug: "vol-1", edition: "raw")?.save == "w2")
        #expect(reader.offer?.pageIndex == 150)

        // Before markOfferDrawn(), w2 must NOT be in position_known_saves.
        let beforeDrawn = try env.progressStore.buildTurnKnew(volumeID: volume.id)
        #expect(beforeDrawn["raw"]?.contains("w2") != true)

        // Once the offer pill is drawn, w2 becomes known.
        reader.markOfferDrawn()
        let afterDrawn = try env.progressStore.buildTurnKnew(volumeID: volume.id)
        #expect(afterDrawn["raw"] == ["w2"])

        // Dismissing sends PUT carrying w2 in knew and succeeds with 204.
        reader.dismissOffer()
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.count == 2)
        #expect(server.puts[1].status == 204)
        #expect(server.puts[1].body.knew?["raw"] == ["w2"])
        #expect(server.storedPosition(slug: "vol-1", edition: "raw")?.slot == 11)
        #expect(reader.offer == nil)
        reader.close()
    }

    @Test("Live 409 already on screen marks known silently and preserves exact bookLocator")
    func testLive409AcceptOnScreenMarksKnownSilentlyPreservingBookLocator() async throws {
        defer { cleanup() }
        let volume = try addVolume("novel-1", edition: "novel", mediaKind: .epub)
        server.hold(slug: "novel-1", edition: "novel", slot: 10, updated: localTime, save: "w1")
        let exact = BookLocator(chapterIndex: 5, chapterProgress: 0.35, bookProgress: 100.0 / 199.0)

        let reader = try await openReader(
            volume,
            edition: "novel",
            at: 10,
            isShowing: { $0.editionKey == "novel" && $0.pageIndex == 100 }
        )
        // Another device saves slot 100 (same screen as our next turn).
        server.hold(slug: "novel-1", edition: "novel", slot: 100, updated: localTime.addingTimeInterval(60), save: "w2")

        reader.readerMoved(to: turn(volume, edition: "novel", to: 100, locator: exact))
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.count == 1)
        #expect(server.puts[0].status == 409)
        #expect(reader.offer == nil)
        #expect(try env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "novel")?.bookLocator == exact)
        #expect(try env.progressStore.buildTurnKnew(volumeID: volume.id)["novel"] == ["w2"])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Next turn carries w2 in knew and succeeds with 204.
        let nextLocator = BookLocator(chapterIndex: 5, chapterProgress: 0.45, bookProgress: 105.0 / 199.0)
        reader.readerMoved(to: turn(volume, edition: "novel", to: 105, locator: nextLocator))
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.count == 2)
        #expect(server.puts[1].status == 204)
        #expect(server.puts[1].body.knew?["novel"] == ["w2"])
        reader.close()
    }

    @Test("Equal and disagreeing clocks still refuse unknown other-device saves with 409", arguments: [TimeInterval(0), -60])
    func testEqualClockAndDisagreeingClockConflict(serverClockOffset: TimeInterval) async throws {
        defer { cleanup() }
        let volume = try addVolume("vol-1")
        server.setClock { Date().addingTimeInterval(serverClockOffset) }
        server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: Date().addingTimeInterval(serverClockOffset), save: "w1")

        let reader = try await openReader(volume, edition: "raw", at: 10)
        // Another device saves w2 stamped equal to or 60s behind local clock.
        server.hold(slug: "vol-1", edition: "raw", slot: 150, updated: Date().addingTimeInterval(serverClockOffset), save: "w2")

        reader.readerMoved(to: turn(volume, edition: "raw", to: 11))
        await env.waitForPendingProgressSyncs()

        #expect(server.puts.last?.status == 409)
        #expect(server.storedPosition(slug: "vol-1", edition: "raw")?.save == "w2")
        #expect(reader.offer?.pageIndex == 150)
        reader.close()
    }

    @Test("Concurrent same-knew race ignores superseded own save and resends when only unconfirmedOwn vanished")
    func testConcurrentSameKnewRace() async throws {
        defer { cleanup() }
        let volume = try addVolume("vol-1", otherComics: ["en"])
        // Part 1: unanswered p1 in unconfirmed_own, then p2 sent while closed against empty server -> 409 [] -> resend!
        server.setPreFlightErrors([:])
        // Simulate p1 sent (recorded in unconfirmed_own) but server dropped it (nothing stored).
        let seq1 = try env.progressStore.nextSaveSequence(volumeID: volume.id)
        try env.progressStore.recordOwnSaveSent(
            volumeID: volume.id,
            sourceID: source.id,
            editionKey: "raw",
            saveID: "p1-lost",
            seq: seq1
        )
        // Save p2 offline (knew lists only unconfirmed p1-lost) with no reader open.
        env.saveProgress(
            turn(volume, edition: "raw", to: 25),
            sourceID: source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await env.waitForPendingProgressSyncs()

        // First PUT had knew: {raw: [p1-lost]} -> 409 [], classified as .resend(dropEditions: ["raw"]) -> resent with knew: {} -> 204!
        #expect(server.puts.count == 2)
        #expect(server.puts[0].status == 409)
        #expect(server.puts[0].body.knew == ["raw": ["p1-lost"]])
        #expect(server.puts[1].status == 204)
        #expect(server.puts[1].body.knew == [:])
        #expect(server.storedPosition(slug: "vol-1", edition: "raw")?.slot == 25)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Part 2: earlier own save pOld refused with answer containing later own save pNew -> .ignore (no offer, pNew stands).
        let seqOld = try env.progressStore.nextSaveSequence(volumeID: volume.id)
        let seqNew = try env.progressStore.nextSaveSequence(volumeID: volume.id)
        let pNewID = "p-newer-own"
        try env.progressStore.recordOwnSaveConfirmed(
            volumeID: volume.id,
            sourceID: source.id,
            editionKey: "raw",
            saveID: pNewID,
            seq: seqNew
        )
        server.hold(slug: "vol-1", edition: "raw", slot: 60, updated: Date(), save: pNewID)
        try env.progressStore.saveProgress(
            turn(volume, edition: "raw", to: 30),
            needsSync: true,
            metadata: PendingProgressSaveMetadata(
                saveID: "p-older-own",
                turnKnew: ["raw": ["stale-w"]],
                mayHaveArrived: false,
                anchor: nil,
                saveSeq: seqOld
            )
        )
        await env.syncPendingProgress()

        #expect(server.puts.last?.status == 409)
        #expect(server.storedPosition(slug: "vol-1", edition: "raw")?.save == pNewID)
        #expect(try env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
    }

    @Test("Background 409 persists offer across cold offline relaunch")
    func testBackground409PersistsOfferAcrossOfflineRelaunch() async throws {
        defer { cleanup() }
        let volume = try addVolume("vol-1")
        server.hold(slug: "vol-1", edition: "raw", slot: 10, updated: localTime, save: "w1")
        let initial = try await openReader(volume, edition: "raw", at: 10)
        initial.close()

        // Go offline, turn a page, close reader.
        server.setPreFlightErrors([
            "GET /api/works/vol-1": .notConnectedToInternet,
            "GET /api/works/vol-1/progress": .notConnectedToInternet,
            "PUT /api/works/vol-1/progress": .notConnectedToInternet,
        ])
        env.saveProgress(
            turn(volume, edition: "raw", to: 11),
            sourceID: source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await env.waitForPendingProgressSyncs()

        // Another device advances to page 150 while offline; phone reconnects in background.
        server.hold(slug: "vol-1", edition: "raw", slot: 150, updated: localTime.addingTimeInterval(60), save: "w2")
        server.setPreFlightErrors([:])
        await env.syncPendingProgress()

        #expect(server.puts.last?.status == 409)
        #expect(server.storedPosition(slug: "vol-1", edition: "raw")?.save == "w2")
        let persistedOffers = try env.progressStore.fetchPendingOffers(volumeID: volume.id)
        #expect(persistedOffers.count == 1)
        #expect(persistedOffers[0].offeredPosition.pageIndex == 150)
        // Waiting turn stays on disk, and w2 is NOT yet known because offer has not been drawn.
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.pageIndex) == [11])
        #expect(try env.progressStore.buildTurnKnew(volumeID: volume.id)["raw"]?.contains("w2") != true)

        // A second background sync does not keep hammering PUT while the offer is waiting.
        let putCountBefore = server.puts.count
        await env.syncPendingProgress()
        #expect(server.puts.count == putCountBefore)

        // Cold relaunch with server offline: opening the volume surfaces the persisted offer!
        let nextLaunch = try await relaunched()
        server.setPreFlightErrors([
            "GET /api/works/vol-1": .notConnectedToInternet,
            "GET /api/works/vol-1/progress": .notConnectedToInternet,
            "PUT /api/works/vol-1/progress": .notConnectedToInternet,
        ])
        let session = nextLaunch.env.makeReaderSession(volume: volume)
        let reader = ReaderProgressSession(environment: nextLaunch.env, session: session)
        reader.open()
        reader.show(turn(volume, edition: "raw", to: 11))
        reader.openedWithoutAnswer()

        #expect(reader.offer?.pageIndex == 150)
        // Unseen close keeps the offer persisted for the next open.
        reader.close()
        #expect(try nextLaunch.env.progressStore.fetchPendingOffers(volumeID: volume.id).count == 1)
        await nextLaunch.env.storedPathRewrite?.value
    }

    @Test("Cleared on web drops waiting turn when closed, resends in open reader, and resends if only unconfirmedOwn")
    func testClearedOnWebDropsWaitingTurnButResendsInOpenReader() async throws {
        defer { cleanup() }
        // Case 1: waiting turn (reader closed) with confirmed w1 -> cleared on server -> 409 [] -> dropped.
        let volClosed = try addVolume("vol-closed")
        server.hold(slug: "vol-closed", edition: "raw", slot: 10, updated: localTime, save: "w1")
        let r1 = try await openReader(volClosed, edition: "raw", at: 10)
        r1.close()

        server.setPreFlightErrors(["PUT /api/works/vol-closed/progress": .notConnectedToInternet])
        env.saveProgress(
            turn(volClosed, edition: "raw", to: 12),
            sourceID: source.id,
            seriesID: volClosed.seriesID,
            debounceSync: false
        )
        await env.waitForPendingProgressSyncs()

        server.clear(slug: "vol-closed")
        server.setPreFlightErrors([:])
        await env.syncPendingProgress()

        let closedPuts = server.puts.filter { $0.slug == "vol-closed" }
        #expect(closedPuts.count == 1)
        #expect(closedPuts[0].status == 409)
        #expect(server.storedPosition(slug: "vol-closed", edition: "raw") == nil)
        #expect(try env.progressStore.fetchProgress(volumeID: volClosed.id, editionKey: "raw") == nil)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Case 2: open reader with confirmed w1 -> cleared on server -> 409 [] -> resends with knew: {} -> 204!
        let volOpen = try addVolume("vol-open")
        server.hold(slug: "vol-open", edition: "raw", slot: 10, updated: localTime, save: "w1")
        let r2 = try await openReader(volOpen, edition: "raw", at: 10)
        server.clear(slug: "vol-open")

        r2.readerMoved(to: turn(volOpen, edition: "raw", to: 15))
        await env.waitForPendingProgressSyncs()

        let openPuts = server.puts.filter { $0.slug == "vol-open" }
        #expect(openPuts.count == 2)
        #expect(openPuts[0].status == 409)
        #expect(openPuts[0].body.knew == ["raw": ["w1"]])
        #expect(openPuts[1].status == 204)
        #expect(openPuts[1].body.knew == [:])
        #expect(server.storedPosition(slug: "vol-open", edition: "raw")?.slot == 15)
        r2.close()
    }

    @Test("Finish omits knew on first send, keeps omitting after notConnectedToInternet, and carries turnKnew after networkConnectionLost")
    func testFinishOmitsKnewOnFirstSendThenCarriesTurnKnewOnRetryAfterMayHaveArrived() async throws {
        defer { cleanup() }
        // Part 1: offline finish failing with notConnectedToInternet keeps mayHaveArrived = false,
        // so first real send omits knew and replaces newer unknown server place (decision 4).
        let volOffline = try addVolume("vol-finish-offline")
        server.hold(slug: "vol-finish-offline", edition: "raw", slot: 10, updated: localTime, save: "w1")
        let r1 = try await openReader(volOffline, edition: "raw", at: 10)
        r1.close()

        server.setPreFlightErrors(["PUT /api/works/vol-finish-offline/progress": .notConnectedToInternet])
        env.markVolume(volOffline, completed: true)
        await env.waitForPendingProgressSyncs()

        let storedAfterNotConn = try #require(
            try env.progressStore.fetchUnsyncedStoredProgress(volumeID: volOffline.id, editionKey: "raw")
        )
        #expect(storedAfterNotConn.metadata.mayHaveArrived == false)

        // Another device moves to page 50 while offline.
        server.hold(slug: "vol-finish-offline", edition: "raw", slot: 50, updated: localTime.addingTimeInterval(30), save: "w2")
        server.setPreFlightErrors([:])
        await env.syncPendingProgress()

        let offlineFinishPuts = server.puts.filter { $0.slug == "vol-finish-offline" }
        #expect(offlineFinishPuts.count == 1)
        #expect(offlineFinishPuts[0].body.knew == nil)
        #expect(offlineFinishPuts[0].body.save != nil)
        #expect(offlineFinishPuts[0].status == 204)
        #expect(server.storedPosition(slug: "vol-finish-offline", edition: "raw")?.isCompleted == true)

        // Part 2: finish failing with networkConnectionLost flips mayHaveArrived = true on disk;
        // after relaunch, retry carries turnKnew, gets 409 against another device's later w3, and persists offer.
        let volUncertain = try addVolume("vol-finish-uncertain")
        server.hold(slug: "vol-finish-uncertain", edition: "raw", slot: 10, updated: localTime, save: "w1")
        let r2 = try await openReader(volUncertain, edition: "raw", at: 10)
        r2.close()

        server.setUnanswered(["PUT /api/works/vol-finish-uncertain/progress"], by: .failure(.networkConnectionLost))
        env.markVolume(volUncertain, completed: true)
        await env.waitForPendingProgressSyncs()

        let storedAfterLost = try #require(
            try env.progressStore.fetchUnsyncedStoredProgress(volumeID: volUncertain.id, editionKey: "raw")
        )
        #expect(storedAfterLost.metadata.mayHaveArrived == true)
        #expect(storedAfterLost.metadata.turnKnew == ["raw": ["w1"]])

        // Another device starts rereading (w3) after the finish landed.
        server.setUnanswered([])
        server.hold(slug: "vol-finish-uncertain", edition: "raw", slot: 5, updated: localTime.addingTimeInterval(120), save: "w3")

        let nextLaunch = try await relaunched()
        await nextLaunch.env.syncPendingProgress()

        let uncertainPuts = server.puts.filter { $0.slug == "vol-finish-uncertain" }
        #expect(uncertainPuts.count == 2)
        #expect(uncertainPuts[0].body.knew == nil)
        #expect(uncertainPuts[1].body.knew == ["raw": ["w1"]])
        #expect(uncertainPuts[1].status == 409)
        #expect(server.storedPosition(slug: "vol-finish-uncertain", edition: "raw")?.save == "w3")
        #expect(try nextLaunch.env.progressStore.fetchPendingOffers(volumeID: volUncertain.id).first?.offeredPosition.pageIndex == 5)
        await nextLaunch.env.storedPathRewrite?.value
    }

    @Test("Pre-upgrade row uses PR 1 comparison once, preserves exact bookLocator, then records server save id known")
    func testPreUpgradeRowUsesPR1ComparisonOnceThenBecomesKnown() async throws {
        defer { cleanup() }
        let volume = try addVolume("novel-pre", edition: "novel", mediaKind: .epub)
        let exact = BookLocator(chapterIndex: 5, chapterProgress: 0.4, bookProgress: 100.0 / 199.0)
        // Seed a pre-upgrade row (metadata == nil -> saveID == nil && turnKnew == nil).
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: volume.id,
                editionKey: "novel",
                pageIndex: 100,
                totalPages: 200,
                isCompleted: false,
                updatedAt: localTime,
                bookLocator: exact
            ),
            needsSync: true
        )
        server.hold(slug: "novel-pre", edition: "novel", slot: 100, updated: localTime.addingTimeInterval(1), save: "w1")

        await env.syncPendingProgress()

        #expect(server.puts.isEmpty)
        #expect(try env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "novel")?.bookLocator == exact)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(try env.progressStore.buildTurnKnew(volumeID: volume.id)["novel"] == ["w1"])
    }

    @Test("Old server returning positions without save ids falls back to PR 1 and omits knew")
    func testOldServerFallsBackToPR1AndOmitsKnew() async throws {
        let oldHarness = try await CheckedPositionSaveTests(checkedSaves: false)
        defer { oldHarness.cleanup() }
        let volume = try oldHarness.addVolume("vol-old")
        oldHarness.server.hold(slug: "vol-old", edition: "raw", slot: 10, updated: localTime.addingTimeInterval(-60))

        let reader = try await oldHarness.openReader(volume, edition: "raw", at: 10)
        reader.readerMoved(to: oldHarness.turn(volume, edition: "raw", to: 15))
        await oldHarness.env.waitForPendingProgressSyncs()

        #expect(oldHarness.server.puts.count == 1)
        #expect(oldHarness.server.puts[0].body.knew == nil)
        #expect(oldHarness.server.storedPosition(slug: "vol-old", edition: "raw")?.slot == 15)
        reader.close()
    }

    @Test("Offline downloaded comic captures member-page anchor and survives renumbered chapters")
    func testOfflineDownloadedComicCapturesAnchorAndSurvivesRenumberedChapters() async throws {
        defer { cleanup() }
        let volume = try addVolume("vol-chapters")
        let initialSidecar = """
        {
          "taiyaku": 1,
          "work": { "title": "Work", "reading": "rtl" },
          "editions": {
            "raw": {
              "label": "Raw",
              "members": [
                { "path": "ch2.cbz", "sha256": "ch2", "pages": 20 }
              ],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": []
        }
        """
        server.setCustomSidecar(initialSidecar, forSlug: "vol-chapters")
        // Initial detail fetch persists taiyaku_edition_layouts.
        _ = try await env.fetchTaiyakuWorkDetailThrowing(for: volume)

        // Cold relaunch (empty workDetailCache) while offline.
        let offlineLaunch = try await relaunched()
        server.setPreFlightErrors([
            "GET /api/works/vol-chapters": .notConnectedToInternet,
            "GET /api/works/vol-chapters/progress": .notConnectedToInternet,
            "PUT /api/works/vol-chapters/progress": .notConnectedToInternet,
        ])
        offlineLaunch.env.saveProgress(
            ReadingProgress(
                volumeID: volume.id,
                editionKey: "raw",
                pageIndex: 5,
                totalPages: 20,
                isCompleted: false,
                updatedAt: Date()
            ),
            sourceID: source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await offlineLaunch.env.waitForPendingProgressSyncs()

        let queued = try #require(
            try offlineLaunch.env.progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: "raw")
        )
        #expect(queued.metadata.anchor == MemberPageAnchor(sha256: "ch2", nth: 0, page: 5, half: nil))

        // Server inserts a 10-page chapter 1 before chapter 2, then phone reconnects.
        let renumberedSidecar = """
        {
          "taiyaku": 1,
          "work": { "title": "Work", "reading": "rtl" },
          "editions": {
            "raw": {
              "label": "Raw",
              "members": [
                { "path": "ch1.cbz", "sha256": "ch1", "pages": 10 },
                { "path": "ch2.cbz", "sha256": "ch2", "pages": 20 }
              ],
              "spreads": []
            }
          },
          "hub": "raw",
          "alignments": []
        }
        """
        server.setCustomSidecar(renumberedSidecar, forSlug: "vol-chapters")
        server.setPreFlightErrors([:])
        await offlineLaunch.env.syncPendingProgress()

        let put = try #require(server.puts.last)
        #expect(put.status == 204)
        #expect(put.body.at == TaiyakuMemberPageDTO(sha256: "ch2", nth: 0, page: 5, half: nil))
        #expect(put.body.slot == 15)
        await offlineLaunch.env.storedPathRewrite?.value
    }

    @Test("Permanent 404, missing edition, and empty edition clear needsSync while preserving local progress; 503 keeps waiting")
    func testPermanent404AndEmptiedEditionClearNeedsSyncPreservingLocalProgress() async throws {
        defer { cleanup() }
        // 1. 404 on GET /api/works/vol-404-detail
        let vDetail = try addVolume("vol-404-detail")
        server.setStatus(404, for: ["GET /api/works/vol-404-detail"])
        env.saveProgress(turn(vDetail, to: 12), sourceID: source.id, seriesID: vDetail.seriesID, debounceSync: false)
        await env.waitForPendingProgressSyncs()
        #expect(try env.progressStore.fetchProgress(volumeID: vDetail.id, editionKey: "raw")?.pageIndex == 12)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // 2. 404 on PUT /api/works/vol-404-put
        let vPut = try addVolume("vol-404-put")
        server.setStatus(404, for: ["PUT /api/works/vol-404-put/progress"])
        env.saveProgress(turn(vPut, to: 22), sourceID: source.id, seriesID: vPut.seriesID, debounceSync: false)
        await env.waitForPendingProgressSyncs()
        #expect(try env.progressStore.fetchProgress(volumeID: vPut.id, editionKey: "raw")?.pageIndex == 22)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // 3. 404 on GET /api/works/vol-404-progress (pre-upgrade row triggers GET /progress)
        let vGetProg = try addVolume("vol-404-progress")
        server.setStatus(404, for: ["GET /api/works/vol-404-progress/progress"])
        try env.progressStore.saveProgress(turn(vGetProg, to: 32), needsSync: true)
        await env.syncPendingProgress()
        #expect(try env.progressStore.fetchProgress(volumeID: vGetProg.id, editionKey: "raw")?.pageIndex == 32)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // 4. Missing edition after fresh detail fetch
        let vMissingEd = try addVolume("vol-missing-ed", edition: "gone")
        env.saveProgress(turn(vMissingEd, edition: "gone", to: 42), sourceID: source.id, seriesID: vMissingEd.seriesID, debounceSync: false)
        await env.waitForPendingProgressSyncs()
        #expect(try env.progressStore.fetchProgress(volumeID: vMissingEd.id, editionKey: "gone")?.pageIndex == 42)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // 5. Empty edition (totalPages == 0)
        let vEmptyEd = try addVolume("vol-empty-ed")
        server.setCustomSidecar(
            """
            {
              "taiyaku": 1,
              "work": { "title": "Work", "reading": "rtl" },
              "editions": {
                "raw": { "label": "Raw", "members": [], "spreads": [] }
              },
              "hub": "raw",
              "alignments": []
            }
            """,
            forSlug: "vol-empty-ed"
        )
        env.saveProgress(turn(vEmptyEd, to: 52), sourceID: source.id, seriesID: vEmptyEd.seriesID, debounceSync: false)
        await env.waitForPendingProgressSyncs()
        #expect(try env.progressStore.fetchProgress(volumeID: vEmptyEd.id, editionKey: "raw")?.pageIndex == 52)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Subsequent syncPendingProgress makes 0 requests for all 5 cleared volumes.
        let routes = RouteLog()
        server.setOnRequest { routes.append($0) }
        await env.syncPendingProgress()
        #expect(routes.routes.isEmpty)

        // 6. 503 on PUT keeps needsSync = 1.
        let v503 = try addVolume("vol-503")
        server.setFailing(["PUT /api/works/vol-503/progress"])
        env.saveProgress(turn(v503, to: 62), sourceID: source.id, seriesID: v503.seriesID, debounceSync: false)
        await env.waitForPendingProgressSyncs()
        #expect(try env.progressStore.fetchUnsyncedProgress().map(\.volumeID) == [v503.id])

        // 7. Source URL / credential change wipes persisted known saves and pending offers.
        try env.progressStore.recordServerPositionKnown(
            volumeID: v503.id,
            sourceID: source.id,
            editionKey: "raw",
            saveID: "old-known",
            seqFloor: 1
        )
        _ = try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: source.name,
            baseURL: source.baseURL,
            sourceCredentials: .apiKey("new-key")
        )
        #expect(try env.progressStore.buildTurnKnew(volumeID: v503.id).isEmpty)
        let resetPending = try #require(try env.progressStore.fetchUnsyncedStoredProgress(volumeID: v503.id, editionKey: "raw"))
        #expect(resetPending.metadata.turnKnew == [:])
    }

    @Test("Cold relaunch direct open on a web-cleared volume drops waiting turn without resending")
    func testColdRelaunchDirectOpenOnWebClearedVolumeDropsWaitingTurn() async throws {
        defer { cleanup() }
        let volume = try addVolume("vol-relaunch-clear")
        server.hold(slug: "vol-relaunch-clear", edition: "raw", slot: 10, updated: localTime, save: "w1")
        let initial = try await openReader(volume, edition: "raw", at: 10)
        initial.close()

        // Queue a waiting turn offline that carries confirmed w1 in turnKnew.
        server.setPreFlightErrors(["PUT /api/works/vol-relaunch-clear/progress": .notConnectedToInternet])
        env.saveProgress(
            turn(volume, edition: "raw", to: 12),
            sourceID: source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await env.waitForPendingProgressSyncs()
        let putsBefore = server.puts.count

        // Web marks the volume unread (GET /progress now answers 204 empty).
        server.clear(slug: "vol-relaunch-clear")
        server.setPreFlightErrors([:])

        // Cold relaunch (fresh AppEnvironment with empty checkedSaveSources) opens the volume directly.
        let nextLaunch = try await relaunched()
        let freshVolume = try #require(try nextLaunch.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true))
        let session = nextLaunch.env.makeReaderSession(volume: freshVolume, editionKey: "raw")
        let reader = ReaderProgressSession(environment: nextLaunch.env, session: session)
        reader.open()
        let prepared = try await nextLaunch.env.prepareTaiyakuReader(
            for: freshVolume,
            currentEditions: session.editions,
            explicitEditionKey: session.explicitEditionKey,
            preferredMediaKind: session.preferredMediaKind
        )
        reader.show(turn(freshVolume, edition: "raw", to: prepared.resolvedPageIndex))
        reader.opened(with: prepared)
        await nextLaunch.env.waitForPendingProgressSyncs()

        #expect(prepared.resolvedPageIndex == 0)
        #expect(try nextLaunch.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw") == nil)
        #expect(try nextLaunch.env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(server.puts.count == putsBefore)
        #expect(server.storedPosition(slug: "vol-relaunch-clear", edition: "raw") == nil)
        reader.close()
    }
}
