import Foundation
import GRDB
import Testing
@testable import AppUI
import CoreModels
import Storage
import TaiyakuAPI

final class LibraryMarksServerStub: @unchecked Sendable {
    struct RecordedMark: Equatable, Sendable {
        let action: LibraryMarkAction
        let works: [Int64]
        let series: [Int64]
    }

    struct RecordedPut: Sendable {
        let slug: String
        let body: TaiyakuPutProgressRequestDTO
    }

    struct WorkFixture: Sendable {
        var id: Int64
        var slug: String
        var title: String
        var volume: Double?
        var pages: Int = 200
        var editions: [(key: String, label: String, pages: Int, book: Bool)] = [("raw", "Raw", 200, false)]
        var unread: Bool = true
        var finished: Bool? = false
        var cleared: String? = nil
        var place: ServerPlace? = nil
        /// As a work is that was imported by hand: an answer for a library leaves it out.
        var isInNoLibrary = false
    }

    /// A card of the server's Continue list.
    struct ContinuingFixture: Sendable {
        var work: WorkFixture
        /// Its ID on the server. Nil for a work in no series.
        var series: Int?
        var date: Date?
        /// As from a server that tells neither the series nor the date.
        var isOfOlderServer = false
    }

    let host = "taiyaku-marks-\(UUID().uuidString.lowercased()).local"
    private let checkedSaves: Bool
    private let lock = NSLock()
    private var requestLog: [String] = []
    private var recordedMarks: [RecordedMark] = []
    private var recordedPuts: [RecordedPut] = []
    private var recordedPutStatuses: [Int] = []
    private var markStatuses: [Int] = []
    private var defaultMarkStatus: Int = 204
    private var markTransportError: URLError.Code?
    private var putTransportError: URLError.Code?
    private var loseNextPutResponse: Bool = false
    private var seriesTitle: String = "Test Series"
    private var seriesWorks: [WorkFixture] = []
    private var seriesFinishedOverride: Int?
    /// By their ID on the server, beside series 1, which `seriesWorks` has.
    private var otherSeries: [Int: [WorkFixture]] = [:]
    /// Each holds every series, with all works but those in no library.
    private var libraryIDs: [Int] = []
    private var seriesDetailStatus = 200
    private var recordedSeriesDetailQueries: [String?] = []
    private var seriesDetailsUnderWay = 0
    private var highestSeriesDetailsUnderWay = 0
    private var unfiledWorks: [WorkFixture] = []
    private var positionsBySlug: [String: [TaiyakuPositionDTO]] = [:]
    private var clearedBySlug: [String: String] = [:]
    private var beforeMarkResponse: (@Sendable (RecordedMark) -> Void)?
    private var beforeSeriesDetailResponse: (@Sendable () -> Void)?
    private var afterSeriesDetailRead: (@Sendable () -> Void)?
    private var afterLibraryRead: (@Sendable () -> Void)?
    private var seriesDetailTransportError: URLError.Code?
    private var continuing: [ContinuingFixture]?
    private var homeStatus = 200
    private var afterHomeRead: (@Sendable () -> Void)?
    private var isOffline = false
    private var beforeProgressGetResponse: (@Sendable () -> Void)?
    private var beforePutResponse: (@Sendable () -> Void)?

    init(checkedSaves: Bool = false) {
        self.checkedSaves = checkedSaves
        AppUITestURLProtocol.register(host: host) { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            return try self.handle(request)
        }
    }

    deinit {
        AppUITestURLProtocol.unregister(host: host)
    }

    var requests: [String] { lock.withLock { requestLog } }
    var marks: [RecordedMark] { lock.withLock { recordedMarks } }
    var puts: [RecordedPut] { lock.withLock { recordedPuts } }
    var putStatuses: [Int] { lock.withLock { recordedPutStatuses } }

    func resetLogs() {
        lock.withLock {
            requestLog.removeAll()
            recordedSeriesDetailQueries.removeAll()
            recordedMarks.removeAll()
            recordedPuts.removeAll()
            recordedPutStatuses.removeAll()
        }
    }

    func setPutTransportError(_ code: URLError.Code?) {
        lock.withLock { putTransportError = code }
    }

    func setLoseNextPutResponse(_ lose: Bool) {
        lock.withLock { loseNextPutResponse = lose }
    }

    func clearedID(forSlug slug: String) -> String? {
        lock.withLock { clearedBySlug[slug] }
    }

    func positions(forSlug slug: String) -> [TaiyakuPositionDTO] {
        lock.withLock { positionsBySlug[slug] ?? [] }
    }

    @discardableResult
    func markUnreadOnServer(slug: String, clearID: String = PositionSaveID.generate()) -> String {
        lock.withLock {
            positionsBySlug[slug] = nil
            clearedBySlug[slug] = clearID
            if let idx = seriesWorks.firstIndex(where: { $0.slug == slug }) {
                seriesWorks[idx].unread = true
                seriesWorks[idx].finished = false
                seriesWorks[idx].cleared = clearID
            }
            if let idx = unfiledWorks.firstIndex(where: { $0.slug == slug }) {
                unfiledWorks[idx].unread = true
                unfiledWorks[idx].finished = false
                unfiledWorks[idx].cleared = clearID
            }
            return clearID
        }
    }

    func setServerPosition(slug: String, edition: String = "raw", slot: Int, isCompleted: Bool = false, save: String? = nil) {
        lock.withLock {
            let resolvedSave = checkedSaves ? (save ?? PositionSaveID.generate()) : save
            let end: TaiyakuEndObservationDTO? = isCompleted
                ? TaiyakuEndObservationDTO(kind: "comic", at: TaiyakuMemberPageDTO(sha256: "sha-\(slug)-\(edition)", nth: 0, page: slot))
                : nil
            let dto = TaiyakuPositionDTO(
                edition: edition,
                slot: slot,
                updated: "2026-12-19 00:00:00",
                end: end,
                save: resolvedSave
            )
            var existing = positionsBySlug[slug] ?? []
            existing.removeAll { $0.edition == edition }
            existing.insert(dto, at: 0)
            positionsBySlug[slug] = existing
            if let idx = seriesWorks.firstIndex(where: { $0.slug == slug }) {
                seriesWorks[idx].unread = false
                seriesWorks[idx].finished = isCompleted
            }
            if let idx = unfiledWorks.firstIndex(where: { $0.slug == slug }) {
                unfiledWorks[idx].unread = false
                unfiledWorks[idx].finished = isCompleted
            }
        }
    }

    func setMarkStatus(_ status: Int) {
        lock.withLock {
            markTransportError = nil
            markStatuses.removeAll()
            defaultMarkStatus = status
        }
    }

    func enqueueMarkStatuses(_ statuses: [Int]) {
        lock.withLock {
            markTransportError = nil
            markStatuses = statuses
        }
    }

    func setMarkTransportError(_ code: URLError.Code?) {
        lock.withLock { markTransportError = code }
    }

    func setBeforeMarkResponse(_ hook: (@Sendable (RecordedMark) -> Void)?) {
        lock.withLock { beforeMarkResponse = hook }
    }

    func setBeforeSeriesDetailResponse(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { beforeSeriesDetailResponse = hook }
    }

    /// The hook runs once the answer is settled, so what it waits for is missing from the answer.
    func setAfterSeriesDetailRead(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { afterSeriesDetailRead = hook }
    }

    /// As `setAfterSeriesDetailRead`, for the list of series and books.
    func setAfterLibraryRead(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { afterLibraryRead = hook }
    }

    func setSeriesDetailTransportError(_ code: URLError.Code?) {
        lock.withLock { seriesDetailTransportError = code }
    }

    /// The list of works to go on with. Without one the server has no such address.
    func setContinuing(_ cards: [ContinuingFixture]?) {
        lock.withLock { continuing = cards }
    }

    func setHomeStatus(_ status: Int) {
        lock.withLock { homeStatus = status }
    }

    /// As `setAfterSeriesDetailRead`, for the list of works to go on with.
    func setAfterHomeRead(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { afterHomeRead = hook }
    }

    func setOffline(_ isOffline: Bool) {
        lock.withLock { self.isOffline = isOffline }
    }

    func setBeforeProgressGetResponse(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { beforeProgressGetResponse = hook }
    }

    func setBeforePutResponse(_ hook: (@Sendable () -> Void)?) {
        lock.withLock { beforePutResponse = hook }
    }

    func setSeriesWorks(_ works: [WorkFixture], finishedOverride: Int? = nil) {
        lock.withLock {
            seriesWorks = works
            seriesFinishedOverride = finishedOverride
        }
    }

    func setWorks(_ works: [WorkFixture], ofSeries id: Int) {
        if id == 1 {
            setSeriesWorks(works)
        } else {
            lock.withLock { otherSeries[id] = works }
        }
    }

    func setLibraries(_ ids: [Int]) {
        lock.withLock { libraryIDs = ids }
    }

    func setSeriesDetailStatus(_ status: Int) {
        lock.withLock { seriesDetailStatus = status }
    }

    /// What each request for a series named beside its ID, so for which library it asked.
    var seriesDetailQueries: [String?] { lock.withLock { recordedSeriesDetailQueries } }

    /// How many series were asked for at once, at most.
    var mostSeriesDetailsAtOnce: Int { lock.withLock { highestSeriesDetailsUnderWay } }

    func setUnfiledWorks(_ works: [WorkFixture]) {
        lock.withLock { unfiledWorks = works }
    }

    func setPositions(_ positions: [TaiyakuPositionDTO], forSlug slug: String) {
        lock.withLock { positionsBySlug[slug] = positions }
    }

    private func handle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let url = request.url ?? URL(string: "https://\(host)/")!
        let method = request.httpMethod ?? "GET"
        let path = url.path
        lock.withLock { requestLog.append("\(method) \(path)") }
        if lock.withLock({ isOffline }) { throw URLError(.notConnectedToInternet) }

        if method == "POST", path == "/api/library/marks" {
            let bodyData = AppUITestURLProtocol.readBody(from: request) ?? Data()
            let decoded = try JSONDecoder().decode(TaiyakuLibraryMarksRequestDTO.self, from: bodyData)
            let mark = RecordedMark(action: decoded.action, works: decoded.works, series: decoded.series)
            let hook = lock.withLock { () -> (@Sendable (RecordedMark) -> Void)? in
                recordedMarks.append(mark)
                return beforeMarkResponse
            }
            hook?(mark)
            let transportError = lock.withLock { markTransportError }
            if let transportError {
                throw URLError(transportError)
            }
            let status = lock.withLock { () -> Int in
                if !markStatuses.isEmpty {
                    return markStatuses.removeFirst()
                }
                return defaultMarkStatus
            }
            let responseBody: Data
            var headers: [String: String]? = nil
            switch status {
            case 204:
                responseBody = Data()
                if mark.action == .read {
                    lock.withLock {
                        for idx in seriesWorks.indices where mark.works.contains(seriesWorks[idx].id) {
                            seriesWorks[idx].unread = false
                            seriesWorks[idx].finished = true
                        }
                    }
                }
                if mark.action == .unread, !mark.works.isEmpty {
                    let clearID = PositionSaveID.generate()
                    lock.withLock {
                        for workID in mark.works {
                            if let idx = seriesWorks.firstIndex(where: { $0.id == workID }) {
                                let slug = seriesWorks[idx].slug
                                positionsBySlug[slug] = nil
                                clearedBySlug[slug] = clearID
                                seriesWorks[idx].unread = true
                                seriesWorks[idx].finished = false
                                seriesWorks[idx].cleared = clearID
                            }
                            if let idx = unfiledWorks.firstIndex(where: { $0.id == workID }) {
                                let slug = unfiledWorks[idx].slug
                                positionsBySlug[slug] = nil
                                clearedBySlug[slug] = clearID
                                unfiledWorks[idx].unread = true
                                unfiledWorks[idx].finished = false
                                unfiledWorks[idx].cleared = clearID
                            }
                        }
                    }
                    headers = ["Taiyaku-Clear": clearID]
                }
            case 409:
                responseBody = Data("work changed concurrently".utf8)
            case 400:
                responseBody = Data("invalid mark target".utf8)
            default:
                responseBody = Data()
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
            return (response, responseBody)
        }

        if method == "GET", path == "/api/library/status" {
            let libraries = lock.withLock { libraryIDs }
                .map { #"{"id":\#($0),"name":"Library \#($0)","scanned":true}"# }
                .joined(separator: ",")
            return jsonResponse(url: url, body: #"{"libraries":[\#(libraries)],"restricted":false}"#)
        }

        if method == "GET", path == "/api/library/series" {
            let snapshot = lock.withLock { (seriesTitle, seriesWorks, seriesFinishedOverride, unfiledWorks, otherSeries) }
            var cards = snapshot.1.isEmpty
                ? []
                : [seriesCardJSON(id: 1, title: snapshot.0, works: listed(snapshot.1, for: url), finishedOverride: snapshot.2)]
            cards += snapshot.4.sorted { $0.key < $1.key }
                .map { seriesCardJSON(id: $0.key, works: listed($0.value, for: url)) }
            let seriesJSON = "[" + cards.joined(separator: ",") + "]"
            let unfiledJSON = "[" + snapshot.3.map(workCardJSON).joined(separator: ",") + "]"
            lock.withLock { afterLibraryRead }?()
            return jsonResponse(url: url, body: #"{"series":\#(seriesJSON),"unfiled":\#(unfiledJSON)}"#)
        }

        if method == "GET", path == "/api/library/home" {
            let (cards, status, hook) = lock.withLock { (continuing, homeStatus, afterHomeRead) }
            hook?()
            guard let cards, status == 200 else {
                let failure = status == 200 ? 404 : status
                return (HTTPURLResponse(url: url, statusCode: failure, httpVersion: nil, headerFields: nil)!, Data())
            }
            let cardsJSON = "[" + cards.map(continuingCardJSON).joined(separator: ",") + "]"
            return jsonResponse(url: url, body: #"{"continuing":\#(cardsJSON),"added":[],"read":[]}"#)
        }

        let seriesPath = "/api/library/series/"
        if method == "GET", path.hasPrefix(seriesPath), let id = Int(path.dropFirst(seriesPath.count)) {
            lock.withLock {
                recordedSeriesDetailQueries.append(url.query)
                seriesDetailsUnderWay += 1
                highestSeriesDetailsUnderWay = max(highestSeriesDetailsUnderWay, seriesDetailsUnderWay)
            }
            defer { lock.withLock { seriesDetailsUnderWay -= 1 } }
            let hook = lock.withLock { beforeSeriesDetailResponse }
            hook?()
            if let code = lock.withLock({ seriesDetailTransportError }) {
                throw URLError(code)
            }
            let (snapshot, hookAfterRead, status) = lock.withLock {
                (
                    id == 1 ? (seriesTitle, seriesWorks, seriesFinishedOverride) : ("Series \(id)", otherSeries[id] ?? [], nil),
                    afterSeriesDetailRead,
                    seriesDetailStatus
                )
            }
            hookAfterRead?()
            guard status == 200 else {
                return (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, Data())
            }
            let works = listed(snapshot.1, for: url)
            let card = seriesCardJSON(id: id, title: snapshot.0, works: works, finishedOverride: snapshot.2)
            let worksJSON = "[" + works.map(workCardJSON).joined(separator: ",") + "]"
            return jsonResponse(url: url, body: #"{"series":\#(card),"works":\#(worksJSON)}"#)
        }

        if path.hasPrefix("/api/works/") {
            let tail = String(path.dropFirst("/api/works/".count))
            let parts = tail.split(separator: "/").map(String.init)
            guard let slug = parts.first else {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            if parts.count == 1, method == "GET" {
                let work = lock.withLock {
                    seriesWorks.first(where: { $0.slug == slug })
                        ?? unfiledWorks.first(where: { $0.slug == slug })
                }
                let editions = work?.editions ?? [("raw", "Raw", 200, false)]
                return jsonResponse(url: url, body: sidecarJSON(slug: slug, editions: editions))
            }
            if parts.count == 2, parts[1] == "progress" {
                if method == "GET" {
                    let (stored, cleared) = lock.withLock { (positionsBySlug[slug] ?? [], clearedBySlug[slug]) }
                    let hook = lock.withLock { beforeProgressGetResponse }
                    hook?()
                    if stored.isEmpty && cleared == nil {
                        return (HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
                    }
                    let encoded = try JSONEncoder().encode(TaiyakuProgressResponseDTO(positions: stored, cleared: cleared))
                    return (
                        HTTPURLResponse(
                            url: url,
                            statusCode: 200,
                            httpVersion: nil,
                            headerFields: ["Content-Type": "application/json"]
                        )!,
                        encoded
                    )
                }
                if method == "PUT" {
                    let bodyData = AppUITestURLProtocol.readBody(from: request) ?? Data()
                    let decoded = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: bodyData)
                    if let errorCode = lock.withLock({ putTransportError }) {
                        throw URLError(errorCode)
                    }
                    let putHook = lock.withLock { beforePutResponse }
                    putHook?()
                    let result: (status: Int, data: Data, lose: Bool) = try lock.withLock {
                        recordedPuts.append(RecordedPut(slug: slug, body: decoded))
                        let stored = positionsBySlug[slug] ?? []
                        let cleared = clearedBySlug[slug]
                        if checkedSaves {
                            let thisPos = stored.first(where: { $0.edition == decoded.edition })
                            let newest = stored.first
                            if let thisPos, let putSave = decoded.save, thisPos.save == putSave {
                                recordedPutStatuses.append(204)
                                return (204, Data(), false)
                            }
                            let clearUnknown: Bool = {
                                switch (decoded.knewClear, cleared) {
                                case (.id(let known), .some(let active)): return known != active
                                case (.null, .some): return true
                                default: return false
                                }
                            }()
                            func refuse() throws -> (Int, Data, Bool) {
                                recordedPutStatuses.append(409)
                                let data = try JSONEncoder().encode(TaiyakuProgressResponseDTO(positions: stored, cleared: cleared))
                                return (409, data, false)
                            }
                            if let knew = decoded.knew {
                                if clearUnknown {
                                    return try refuse()
                                }
                                func knows(_ edition: String, _ id: String) -> Bool {
                                    knew[edition]?.contains(id) ?? false
                                }
                                if let thisPos, let thisSave = thisPos.save, !knows(decoded.edition, thisSave) {
                                    return try refuse()
                                }
                                let clearedThis = thisPos == nil && !(knew[decoded.edition]?.isEmpty ?? true)
                                let clearedAll = stored.isEmpty && knew.values.contains { !$0.isEmpty }
                                if clearedThis || clearedAll {
                                    return try refuse()
                                }
                                if let newest, newest.edition != decoded.edition, newest.end != nil,
                                   let newestSave = newest.save, !knows(newest.edition, newestSave)
                                {
                                    return try refuse()
                                }
                            } else if clearUnknown {
                                return try refuse()
                            }
                        }
                        let dto = TaiyakuPositionDTO(
                            edition: decoded.edition,
                            slot: decoded.slot,
                            updated: "2026-12-19 00:00:01",
                            end: decoded.end,
                            save: checkedSaves ? (decoded.save ?? PositionSaveID.generate()) : decoded.save
                        )
                        var updated = stored
                        updated.removeAll { $0.edition == decoded.edition }
                        updated.insert(dto, at: 0)
                        positionsBySlug[slug] = updated
                        let lose = loseNextPutResponse
                        loseNextPutResponse = false
                        recordedPutStatuses.append(204)
                        return (204, Data(), lose)
                    }
                    if result.lose {
                        throw URLError(.networkConnectionLost)
                    }
                    let headers = result.status == 409 ? ["Content-Type": "application/json"] : nil
                    return (HTTPURLResponse(url: url, statusCode: result.status, httpVersion: nil, headerFields: headers)!, result.data)
                }
            }
        }

        return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
    }

    private func jsonResponse(url: URL, body: String) -> (HTTPURLResponse, Data) {
        (
            HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!,
            Data(body.utf8)
        )
    }

    private func listed(_ works: [WorkFixture], for url: URL) -> [WorkFixture] {
        url.query?.contains("library=") == true ? works.filter { !$0.isInNoLibrary } : works
    }

    private func seriesCardJSON(
        id: Int, title: String? = nil, works: [WorkFixture], finishedOverride: Int? = nil
    ) -> String {
        let finishedCount = finishedOverride ?? works.filter { $0.finished == true }.count
        let hasFinished = works.contains { $0.finished != nil } || finishedOverride != nil
        let finishedField = hasFinished ? #","finished":\#(finishedCount)"# : ""
        return """
        {
          "id": \(id),
          "title": "\(title ?? "Series \(id)")",
          "works": \(works.count),
          "editions": \(works.reduce(0) { $0 + $1.editions.count }),
          "aligned": 0,
          "added": 100,
          "unread": \(works.filter(\.unread).count)\(finishedField),
          "cover": null
        }
        """
    }

    private func continuingCardJSON(_ card: ContinuingFixture) -> String {
        guard !card.isOfOlderServer else { return workCardJSON(card.work) }
        let series = card.series.map(String.init) ?? "null"
        let date = card.date.map { "\"\($0.ISO8601Format())\"" } ?? "null"
        return workCardJSON(card.work, fields: #","series_id":\#(series),"continued_at":\#(date)"#)
    }

    private func workCardJSON(_ work: WorkFixture) -> String {
        workCardJSON(work, fields: "")
    }

    private func workCardJSON(_ work: WorkFixture, fields: String) -> String {
        let volumeJSON = work.volume.map { String($0) } ?? "null"
        let finishedField = work.finished.map { #","finished":\#($0)"# } ?? ""
        let clearedField = (work.cleared ?? lock.withLock { clearedBySlug[work.slug] }).map { #","cleared":"\#($0)""# } ?? ""
        let placeField = work.place.map { #","place":{"page":\#($0.page),"percent":\#($0.percent)}"# } ?? ""
        let opens = work.editions.first?.key ?? "raw"
        let editionsJSON = work.editions.map { ed in
            """
            {
              "key": "\(ed.key)",
              "label": "\(ed.label)",
              "members": 1,
              "pages": \(ed.pages),
              "missing": 0,
              "book": \(ed.book),
              "cover": null
            }
            """
        }.joined(separator: ",")
        return """
        {
          "id": \(work.id),
          "slug": "\(work.slug)",
          "title": "\(work.title)",
          "volume": \(volumeJSON),
          "volume_end": null,
          "aligned": false,
          "pages": \(work.pages),
          "opens": "\(opens)",
          "unread": \(work.unread)\(finishedField)\(clearedField)\(placeField)\(fields),
          "editions": [\(editionsJSON)]
        }
        """
    }

    private func sidecarJSON(
        slug: String,
        editions: [(key: String, label: String, pages: Int, book: Bool)]
    ) -> String {
        let hub = editions.first?.key ?? "raw"
        let editionsObj: String = editions.map { ed -> String in
            let bookField = ed.book ? #","book":true"# : ""
            let ext = ed.book ? "epub" : "cbz"
            return """
            "\(ed.key)": {
              "label": "\(ed.label)",
              "members": [{ "path": "\(slug)-\(ed.key).\(ext)", "sha256": "sha-\(slug)-\(ed.key)", "pages": \(ed.pages) }],
              "spreads": []\(bookField)
            }
            """
        }.joined(separator: ",")
        return """
        {
          "taiyaku": 1,
          "work": { "title": "\(slug)", "reading": "rtl" },
          "hub": "\(hub)",
          "editions": { \(editionsObj) },
          "alignments": []
        }
        """
    }
}

@Suite("Read/unread marks sync and reconciliation", .serialized)
@MainActor
struct ReadUnreadMarksTests {
    private func makeEnv(
        server: LibraryMarksServerStub? = nil
    ) async throws -> (env: AppEnvironment, source: Source, cleanup: () -> Void) {
        let suiteName = "taiyaku.test.readunread.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let env = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: defaults,
            urlSession: URLSession(configuration: config),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await env.storedPathRewrite?.value
        let source = Source(
            id: "taiyaku-1",
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://\(server?.host ?? "offline.local")")!
        )
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()
        return (env, source, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func seedSeriesAndVolume(
        in env: AppEnvironment,
        source: Source,
        seriesID: String = "taiyaku-1:series:1",
        slug: String = "vol-1",
        remoteWorkID: Int64? = 42,
        serverReadState: ServerReadState? = .unread,
        editions editionKeys: [(key: String, mediaKind: MediaKind, pages: Int)] = [
            ("raw", .comic, 200),
            ("en", .comic, 200),
        ]
    ) throws -> (Series, Volume) {
        let volumeID = TaiyakuClient.volumeID(sourceID: source.id, slug: slug)
        let editions = editionKeys.enumerated().map { index, item in
            Edition(
                id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: item.key),
                key: item.key,
                label: item.key,
                pageCount: item.pages,
                isDefault: index == 0,
                mediaKind: item.mediaKind,
                volumeID: volumeID
            )
        }
        let series = Series(
            id: seriesID,
            sourceID: source.id,
            title: "Test Series",
            volumeCount: 1,
            unreadCount: serverReadState == .finished ? 0 : 1
        )
        let volume = Volume(
            id: volumeID,
            sourceID: source.id,
            seriesID: series.id,
            title: slug,
            volumeNumber: 1,
            mediaKind: editions.first?.mediaKind ?? .comic,
            editions: editions,
            remoteWorkID: remoteWorkID,
            serverReadState: serverReadState
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: editions,
            pruneMissing: false,
            volumeServerReadStateUpdate: .replaceFromServer
        )
        env.reloadFromStore()
        return (series, volume)
    }

    @Test("Taiyaku markVolume Read & Unread posts /api/library/marks, clears progress & O916 state, and updates badge")
    func testMarkVolumeTaiyakuReadAndUnreadPostsLibraryMarksClearsProgressAndUpdatesBadge() async throws {
        let server = LibraryMarksServerStub()
        let (env, source, cleanup) = try await makeEnv(server: server)
        defer { cleanup() }

        let (series, volume) = try seedSeriesAndVolume(in: env, source: source)
        server.setSeriesWorks([.init(id: 42, slug: "vol-1", title: "vol-1", volume: 1)])
        let now = Date()
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 12, totalPages: 200, isCompleted: false, updatedAt: now),
            needsSync: false
        )
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "en", pageIndex: 30, totalPages: 200, isCompleted: false, updatedAt: now),
            needsSync: false
        )
        try env.progressStore.recordServerPositionKnown(
            volumeID: volume.id,
            sourceID: source.id,
            editionKey: "raw",
            saveID: "save-1",
            seqFloor: 1
        )
        try env.progressStore.savePendingOffer(
            PendingPositionOffer(
                volumeID: volume.id,
                sourceID: source.id,
                refusedEditionKey: "raw",
                offeredPosition: ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 40, totalPages: 200, isCompleted: false, updatedAt: now),
                offeredSaveID: "save-2",
                answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "save-2")]
            )
        )
        env.reloadFromStore()
        #expect(env.continueReading.count == 1)

        // Mark as Read.
        env.markVolume(volume, completed: true)

        // Immediate local state: zero synthetic reading_progress rows, O916 state cleared, badge updated.
        #expect(try env.progressStore.fetchProgress(volumeID: volume.id).isEmpty)
        #expect(try env.progressStore.buildTurnKnew(volumeID: volume.id).isEmpty)
        #expect(try env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
        #expect(try env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.serverReadState == .finished)
        #expect(env.series.first(where: { $0.id == series.id })?.unreadCount == 0)
        #expect(env.continueReading.isEmpty)

        await env.waitForPendingProgressSyncs()

        #expect(server.marks == [.init(action: .read, works: [42], series: [])])
        #expect(server.puts.isEmpty)
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)

        // Mark as Unread.
        let finishedVolume = try #require(try env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true))
        env.markVolume(finishedVolume, completed: false)

        #expect(try env.progressStore.fetchProgress(volumeID: volume.id).isEmpty)
        #expect(try env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.serverReadState == .unread)
        #expect(env.series.first(where: { $0.id == series.id })?.unreadCount == 1)
        #expect(env.continueReading.isEmpty)

        await env.waitForPendingProgressSyncs()

        #expect(server.marks == [
            .init(action: .read, works: [42], series: []),
            .init(action: .unread, works: [42], series: []),
        ])
        #expect(server.puts.isEmpty)
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)
    }

    @Test("Offline Read -> Unread collapses and rapid toggle while first POST is in flight keeps newer mark last")
    func testOfflineMarkToggleCollapsesAndRapidToggleDoesNotDropNewerMark() async throws {
        let server = LibraryMarksServerStub()
        let (env, source, cleanup) = try await makeEnv(server: server)
        defer { cleanup() }

        let (_, volume) = try seedSeriesAndVolume(in: env, source: source)

        // Part 1: Offline Read -> Unread collapses to one queued .unread mark.
        server.setMarkTransportError(.notConnectedToInternet)
        env.markVolume(volume, completed: true)
        await env.waitForPendingProgressSyncs()
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id)?.action == .read)

        env.markVolume(volume, completed: false)
        await env.waitForPendingProgressSyncs()
        let collapsed = try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id)
        #expect(collapsed.count == 1)
        #expect(collapsed.first?.action == .unread)

        // Reconnect and flush via syncPendingProgress (with zero unsynced reading_progress rows).
        server.resetLogs()
        server.setMarkTransportError(nil)
        server.setMarkStatus(204)
        await env.syncPendingProgress(for: source.id)

        #expect(server.marks == [.init(action: .unread, works: [42], series: [])])
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)

        // Part 2: Rapid Read -> Unread while first POST is in flight.
        server.resetLogs()
        final class FirstMarkGate: @unchecked Sendable {
            private let lock = NSLock()
            private var didHold = false
            private var entered = false
            private let releaseSemaphore = DispatchSemaphore(value: 0)

            func waitUntilEntered(timeout: Duration = .seconds(2)) async -> Bool {
                let deadline = ContinuousClock.now + timeout
                while ContinuousClock.now < deadline {
                    if lock.withLock({ entered }) {
                        return true
                    }
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return lock.withLock { entered }
            }

            func blockFirstReadIfNeeded(_ action: LibraryMarkAction) {
                let shouldHold = lock.withLock { () -> Bool in
                    guard !didHold, action == .read else { return false }
                    didHold = true
                    entered = true
                    return true
                }
                guard shouldHold else { return }
                _ = releaseSemaphore.wait(timeout: .now() + 5)
            }

            func release() {
                releaseSemaphore.signal()
            }
        }
        let gate = FirstMarkGate()
        server.setBeforeMarkResponse { mark in
            gate.blockFirstReadIfNeeded(mark.action)
        }

        env.markVolume(volume, completed: true)
        let entered = await gate.waitUntilEntered()
        #expect(entered)

        // Tap Unread while the first Read POST is still in flight.
        env.markVolume(volume, completed: false)
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id)?.action == .unread)

        // Release first Read POST so it completes with 204; it must NOT delete the newer .unread mark.
        gate.release()
        await env.waitForPendingProgressSyncs()

        #expect(server.marks == [
            .init(action: .read, works: [42], series: []),
            .init(action: .unread, works: [42], series: []),
        ])
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)
        #expect(try env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.serverReadState == .unread)
    }

    @Test("Offline Unread followed by page turn flushes mark before PUT and holds PUT when mark flush fails")
    func testOfflineUnreadFollowedByPageTurnFlushesMarkBeforePutAndHoldsPutOnMarkFailure() async throws {
        let server = LibraryMarksServerStub()
        let (env, source, cleanup) = try await makeEnv(server: server)
        defer { cleanup() }

        let (series, volume) = try seedSeriesAndVolume(in: env, source: source)
        try env.progressStore.recordServerPositionKnown(
            volumeID: volume.id,
            sourceID: source.id,
            editionKey: "raw",
            saveID: "old-save",
            seqFloor: 1
        )

        // Offline Unread fails with 503 so .unread stays queued and position_known_saves is cleared.
        server.setMarkStatus(503)
        env.markVolume(volume, completed: false)
        await env.waitForPendingProgressSyncs()
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id)?.action == .unread)
        #expect(try env.progressStore.buildTurnKnew(volumeID: volume.id).isEmpty)

        // Local page turn while /api/library/marks still returns 503.
        server.resetLogs()
        env.saveProgress(
            ReadingProgress(
                volumeID: volume.id,
                editionKey: "raw",
                pageIndex: 5,
                totalPages: 200,
                isCompleted: false,
                updatedAt: Date()
            ),
            sourceID: source.id,
            seriesID: series.id,
            refreshUI: true,
            debounceSync: false
        )
        await env.waitForPendingProgressSyncs()

        // Pending .unread mark stayed queued, serverReadState became .inProgress, and PUT was held!
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id)?.action == .unread)
        #expect(try env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.serverReadState == .inProgress)
        #expect(server.puts.isEmpty)

        // Explicit syncPendingProgress while marks still 503 must STILL hold PUT.
        server.resetLogs()
        await env.syncPendingProgress(for: source.id)
        #expect(server.puts.isEmpty)
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id)?.action == .unread)

        // Server recovers (204): syncPendingProgress flushes POST /api/library/marks BEFORE PUT progress.
        server.resetLogs()
        server.setMarkStatus(204)
        await env.syncPendingProgress(for: source.id)

        let markIndex = try #require(server.requests.firstIndex(of: "POST /api/library/marks"))
        let putIndex = try #require(server.requests.firstIndex(of: "PUT /api/works/vol-1/progress"))
        #expect(markIndex < putIndex)
        #expect(server.marks == [.init(action: .unread, works: [42], series: [])])
        #expect(server.puts.count == 1)
        #expect(server.puts.first?.body.slot == 5)
        #expect(server.puts.first?.body.knew == [:])
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Conversely: offline Read followed by local page turn drops superseded .read mark so only PUT is sent.
        server.setMarkStatus(503)
        env.markVolume(volume, completed: true)
        await env.waitForPendingProgressSyncs()
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id)?.action == .read)

        server.resetLogs()
        server.setMarkStatus(204)
        env.saveProgress(
            ReadingProgress(
                volumeID: volume.id,
                editionKey: "raw",
                pageIndex: 8,
                totalPages: 200,
                isCompleted: false,
                updatedAt: Date()
            ),
            sourceID: source.id,
            seriesID: series.id,
            refreshUI: true,
            debounceSync: false
        )
        await env.waitForPendingProgressSyncs()

        #expect(server.marks.isEmpty)
        #expect(server.puts.count == 1)
        #expect(server.puts.first?.body.slot == 8)
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)
    }

    @Test("404 falls back to legacy PUT and caches source, 409 retries once then drops + refreshes, 400 drops immediately")
    func testMarkVolume404LegacyFallback409SingleRetryAnd400Drop() async throws {
        let server = LibraryMarksServerStub()
        let (env, source, cleanup) = try await makeEnv(server: server)
        defer { cleanup() }

        let (series, volume) = try seedSeriesAndVolume(in: env, source: source)
        server.setSeriesWorks([
            .init(id: 42, slug: "vol-1", title: "vol-1", volume: 1, unread: true, finished: false),
        ])

        // 1. 404 falls back to legacy PUT and remembers source in legacyMarksSources.
        server.setMarkStatus(404)
        env.markVolume(volume, completed: true)
        await env.waitForPendingProgressSyncs()

        #expect(server.marks.count == 1)
        #expect(server.puts.count == 1)
        #expect(server.puts.first?.body.end != nil)
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)

        // Subsequent mark skips /api/library/marks and goes straight to legacy PUT.
        server.resetLogs()
        env.markVolume(volume, completed: false)
        await env.waitForPendingProgressSyncs()
        #expect(server.marks.isEmpty)
        #expect(server.puts.count == 1)
        #expect(server.puts.first?.body.slot == 0)

        // Re-saving source credentials clears legacyMarksSources.
        try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: source.name,
            baseURL: source.baseURL,
            sourceCredentials: .basic(username: "alice", password: "secret"),
            replaceCredentials: true
        )
        // Re-seed serverReadState cleared by credential change.
        try env.catalogStore.setServerReadState(.unread, forVolumeID: volume.id)

        // 2. 409 on user tap retries once; if second attempt also 409, drops pending mark, sets lastErrorMessage, refreshes series.
        server.resetLogs()
        server.enqueueMarkStatuses([409, 409])
        env.lastErrorMessage = nil
        env.markVolume(volume, completed: true)
        await env.waitForPendingProgressSyncs()

        #expect(server.marks.count == 2)
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)
        #expect(env.lastErrorMessage != nil)
        #expect(server.requests.contains("GET /api/library/series/1"))
        #expect(try env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.serverReadState == .unread)
        #expect(env.series.first(where: { $0.id == series.id })?.unreadCount == 1)

        // Next syncPendingProgress must not spin-retry the dropped 409 mark.
        server.resetLogs()
        await env.syncPendingProgress(for: source.id)
        #expect(server.marks.isEmpty)

        // 3. 400 drops pending mark immediately without retry.
        server.resetLogs()
        server.setMarkStatus(400)
        env.lastErrorMessage = nil
        env.markVolume(volume, completed: true)
        await env.waitForPendingProgressSyncs()

        #expect(server.marks.count == 1)
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)
        #expect(env.lastErrorMessage != nil)

        // 4. 401 keeps pending mark queued.
        server.resetLogs()
        server.setMarkStatus(401)
        env.markVolume(volume, completed: true)
        await env.waitForPendingProgressSyncs()
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id)?.action == .read)
    }

    @Test("OPDS and Local markVolume(completed: false) deletes all local reading_progress rows across editions")
    func testOPDSAndLocalMarkUnreadDeletesAllLocalProgressRows() async throws {
        let (env, _, cleanup) = try await makeEnv(server: nil)
        defer { cleanup() }

        for kind in [SourceKind.opds, SourceKind.local] {
            let src = Source(
                id: "src-\(kind.rawValue)",
                kind: kind,
                name: kind.rawValue,
                baseURL: kind == .opds ? URL(string: "https://opds.example.com")! : nil
            )
            try env.catalogStore.upsertSources([src])
            let series = Series(
                id: "\(src.id):series:1",
                sourceID: src.id,
                title: "Book",
                volumeCount: 1,
                unreadCount: 0
            )
            let volumeID = "\(src.id):vol:1"
            let ed1 = Edition(id: "\(volumeID):ed1", key: "ed1", label: "Ed 1", pageCount: 100, isDefault: true, mediaKind: .comic, volumeID: volumeID)
            let ed2 = Edition(id: "\(volumeID):ed2", key: "ed2", label: "Ed 2", pageCount: 100, isDefault: false, mediaKind: .comic, volumeID: volumeID)
            let volume = Volume(id: volumeID, sourceID: src.id, seriesID: series.id, title: "Vol 1", mediaKind: .comic, editions: [ed1, ed2])
            try env.catalogStore.upsertCatalog(sourceID: src.id, series: [series], volumes: [volume], editions: [ed1, ed2], pruneMissing: false)
            try env.progressStore.saveProgress(
                ReadingProgress(volumeID: volumeID, editionKey: "ed1", pageIndex: 99, totalPages: 100, isCompleted: true, updatedAt: Date()),
                needsSync: false
            )
            try env.progressStore.saveProgress(
                ReadingProgress(volumeID: volumeID, editionKey: "ed2", pageIndex: 25, totalPages: 100, isCompleted: false, updatedAt: Date()),
                needsSync: false
            )
            env.reloadFromStore()

            env.markVolume(volume, completed: false)

            #expect(try env.progressStore.fetchProgress(volumeID: volumeID).isEmpty)
            #expect(!env.continueReading.contains(where: { $0.id == volumeID }))
            #expect(env.series.first(where: { $0.id == series.id })?.unreadCount == 1)
        }
    }

    @Test(
        "Either mark takes a part-read volume out of Continue Reading at once, also offline",
        arguments: [true, false]
    )
    func eitherMarkTakesAPartReadVolumeOutOfContinueReading(completed: Bool) async throws {
        let (env, taiyaku, cleanup) = try await makeEnv(server: nil)
        defer { cleanup() }
        let opds = Source(id: "opds-1", kind: .opds, name: "OPDS", baseURL: URL(string: "https://offline.local"))
        let local = Source(id: "local-1", kind: .local, name: "Local", baseURL: nil)
        try env.catalogStore.upsertSources([opds, local])
        for source in [taiyaku, opds, local] {
            let (_, volume) = try seedSeriesAndVolume(
                in: env,
                source: source,
                seriesID: "\(source.id):series:1",
                remoteWorkID: source.kind == .taiyaku ? 42 : nil,
                serverReadState: source.kind == .taiyaku ? .unread : nil
            )
            try env.progressStore.saveProgress(
                ReadingProgress(
                    volumeID: volume.id, editionKey: "raw", pageIndex: 25, totalPages: 200, isCompleted: false,
                    updatedAt: Date()
                ),
                needsSync: false
            )
        }
        env.reloadFromStore()

        var left: Set<String> = [taiyaku.id, opds.id, local.id]
        #expect(Set(env.scopedContinueReading(for: .all, statusFilter: .all).map(\.sourceID)) == left)
        for source in [taiyaku, opds, local] {
            let volume = try #require(
                env.scopedContinueReading(for: .all, statusFilter: .all).first { $0.sourceID == source.id }
            )
            env.markVolume(volume, completed: completed)
            left.remove(source.id)
            #expect(Set(env.scopedContinueReading(for: .all, statusFilter: .all).map(\.sourceID)) == left)
        }
    }

    /// Stores a series of volumes 1 to 3, of which a Taiyaku server has finished those in `finishedElsewhere`.
    private func seedThreeVolumes(
        in env: AppEnvironment,
        source: Source,
        finishedElsewhere: Set<Int> = []
    ) throws -> [Volume] {
        let series = Series(id: "\(source.id):series:1", sourceID: source.id, title: "Series", volumeCount: 3, unreadCount: 3)
        let isTaiyaku = source.kind == .taiyaku
        let volumes = (1...3).map { number in
            let id = TaiyakuClient.volumeID(sourceID: source.id, slug: "vol-\(number)")
            return Volume(
                id: id,
                sourceID: source.id,
                seriesID: series.id,
                title: "Vol \(number)",
                volumeNumber: Double(number),
                editions: [
                    Edition(id: "\(id):raw", key: "raw", label: "Raw", pageCount: 200, isDefault: true, mediaKind: .comic, volumeID: id),
                ],
                remoteWorkID: isTaiyaku ? Int64(number) : nil,
                serverReadState: isTaiyaku ? (finishedElsewhere.contains(number) ? .finished : .unread) : nil
            )
        }
        try env.catalogStore.upsertCatalog(sourceID: source.id, series: [series], volumes: volumes)
        env.reloadFromStore()
        return volumes
    }

    @Test("Marking a volume unread again takes its series out of Continue Reading, whatever was read elsewhere")
    func markingUnreadForgetsThatTheSeriesWasReadHere() async throws {
        let (env, source, cleanup) = try await makeEnv(server: nil)
        defer { cleanup() }
        let volumes = try seedThreeVolumes(in: env, source: source, finishedElsewhere: [2])

        env.markVolume(volumes[0], completed: true)
        #expect(env.continueReading.map(\.id) == [volumes[2].id])
        env.markVolume(volumes[0], completed: false)
        #expect(env.continueReading.isEmpty)
    }

    @Test("Marking a volume read brings up the next one, also offline", arguments: [SourceKind.taiyaku, .opds, .local])
    func markingReadBringsUpTheNextVolume(kind: SourceKind) async throws {
        let (env, taiyaku, cleanup) = try await makeEnv(server: nil)
        defer { cleanup() }
        let source = switch kind {
        case .taiyaku: taiyaku
        case .opds: Source(id: "opds-1", kind: .opds, name: "OPDS", baseURL: URL(string: "https://offline.local"))
        case .local: Source(id: "local-1", kind: .local, name: "Local", baseURL: nil)
        }
        try env.catalogStore.upsertSources([source])
        let volumes = try seedThreeVolumes(in: env, source: source)
        #expect(env.continueReading.isEmpty)

        for (volume, next) in zip(volumes, [[volumes[1].id], [volumes[2].id], []]) {
            env.markVolume(volume, completed: true)
            #expect(env.continueReading.map(\.id) == next)
        }
        for volume in volumes {
            env.markVolume(volume, completed: false)
        }
        #expect(env.continueReading.isEmpty)
    }

    @Test("Series and catalog refresh flushes marks first, reconciles web Read/Unread without breaking O916, and preserves pending local marks")
    func testWebReadAndUnreadReconciliationOnSeriesAndCatalogRefreshPreservesO916Conflict() async throws {
        let server = LibraryMarksServerStub()
        let (env, source, cleanup) = try await makeEnv(server: server)
        defer { cleanup() }

        let seriesID = "taiyaku-1:series:1"
        let series = Series(id: seriesID, sourceID: source.id, title: "Test Series", volumeCount: 4, unreadCount: 4)
        let vWebReadID = TaiyakuClient.volumeID(sourceID: source.id, slug: "v-web-read")
        let vWebReadCompletedID = TaiyakuClient.volumeID(sourceID: source.id, slug: "v-web-read-epub")
        let vWebUnreadID = TaiyakuClient.volumeID(sourceID: source.id, slug: "v-web-unread")
        let vUnsyncedID = TaiyakuClient.volumeID(sourceID: source.id, slug: "v-unsynced")
        let unfiledID = TaiyakuClient.volumeID(sourceID: source.id, slug: "unfiled-book")

        func makeVol(_ id: String, slug: String, remoteID: Int64, mediaKind: MediaKind = .comic) -> Volume {
            let ed = Edition(
                id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: "raw"),
                key: "raw",
                label: "Raw",
                pageCount: 200,
                isDefault: true,
                mediaKind: mediaKind,
                volumeID: id
            )
            return Volume(
                id: id,
                sourceID: source.id,
                seriesID: seriesID,
                title: slug,
                mediaKind: mediaKind,
                editions: [ed],
                remoteWorkID: remoteID,
                serverReadState: .inProgress
            )
        }

        let volumes = [
            makeVol(vWebReadID, slug: "v-web-read", remoteID: 101),
            makeVol(vWebReadCompletedID, slug: "v-web-read-epub", remoteID: 102, mediaKind: .epub),
            makeVol(vWebUnreadID, slug: "v-web-unread", remoteID: 103),
            makeVol(vUnsyncedID, slug: "v-unsynced", remoteID: 104),
        ]
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: volumes,
            editions: volumes.flatMap(\.editions),
            pruneMissing: false,
            volumeServerReadStateUpdate: .replaceFromServer
        )

        let now = Date()
        let savedLocator = BookLocator(chapterIndex: 9, chapterProgress: 1.0, bookProgress: 1.0)
        // v-web-read: synced incomplete progress -> should be deleted on web Read, zero synthetic row created.
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vWebReadID, editionKey: "raw", pageIndex: 20, totalPages: 200, isCompleted: false, updatedAt: now),
            needsSync: false
        )
        // v-web-read-epub: synced completed EPUB row -> must keep bookLocator on web Read!
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vWebReadCompletedID, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: now, bookLocator: savedLocator),
            needsSync: false
        )
        // v-web-unread: two synced editions (one completed, one mid-read) -> both deleted on web Unread.
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vWebUnreadID, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: now),
            needsSync: false
        )
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vWebUnreadID, editionKey: "en", pageIndex: 45, totalPages: 200, isCompleted: false, updatedAt: now),
            needsSync: false
        )
        // v-unsynced: unsynced local turn + known server save -> must survive web Unread for O916 409!
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vUnsyncedID, editionKey: "raw", pageIndex: 55, totalPages: 200, isCompleted: false, updatedAt: now),
            needsSync: true,
            metadata: PendingProgressSaveMetadata(saveID: "local-save-1", turnKnew: ["raw": ["srv-save-1"]], mayHaveArrived: false, saveSeq: 1)
        )
        try env.progressStore.recordServerPositionKnown(
            volumeID: vUnsyncedID,
            sourceID: source.id,
            editionKey: "raw",
            saveID: "srv-save-1",
            seqFloor: 1
        )

        // Queue a pending mark on v-web-read so we verify refreshSeriesDetail flushes BEFORE GET /api/library/series/1.
        try env.catalogStore.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: vWebReadID, sourceID: source.id, remoteWorkID: 101, action: .read, updatedAt: now)
        )

        server.setSeriesWorks([
            .init(id: 101, slug: "v-web-read", title: "v-web-read", volume: 1, unread: false, finished: true),
            .init(id: 102, slug: "v-web-read-epub", title: "v-web-read-epub", volume: 2, editions: [("raw", "EPUB", 200, true)], unread: false, finished: true),
            // Old-server style card for v-web-unread (finished == nil, unread == true).
            .init(id: 103, slug: "v-web-unread", title: "v-web-unread", volume: 3, unread: true, finished: nil),
            .init(id: 104, slug: "v-unsynced", title: "v-unsynced", volume: 4, unread: true, finished: false),
        ], finishedOverride: 2)

        await env.refreshSeriesDetail(series: series, taiyakuLibraryID: nil, userInitiated: true)

        // Flush happened strictly BEFORE GET /api/library/series/1.
        let markIdx = try #require(server.requests.firstIndex(of: "POST /api/library/marks"))
        let seriesIdx = try #require(server.requests.firstIndex(of: "GET /api/library/series/1"))
        #expect(markIdx < seriesIdx)

        // v-web-read: synced incomplete deleted, zero synthetic row, serverReadState == .finished.
        #expect(try env.progressStore.fetchProgress(volumeID: vWebReadID).isEmpty)
        #expect(try env.catalogStore.fetchVolume(id: vWebReadID, includeEPUB: true)?.serverReadState == .finished)

        // v-web-read-epub: completed EPUB bookLocator preserved.
        let epubProgress = try env.progressStore.fetchProgress(volumeID: vWebReadCompletedID, editionKey: "raw")
        #expect(epubProgress?.isCompleted == true)
        #expect(epubProgress?.bookLocator == savedLocator)

        // v-web-unread: all synced rows across both editions deleted.
        #expect(try env.progressStore.fetchProgress(volumeID: vWebUnreadID).isEmpty)
        #expect(try env.catalogStore.fetchVolume(id: vWebUnreadID, includeEPUB: true)?.serverReadState == .unread)

        // v-unsynced: unsynced row AND position_known_saves preserved for O916 409 detection.
        #expect(try env.progressStore.fetchProgress(volumeID: vUnsyncedID, editionKey: "raw")?.pageIndex == 55)
        #expect(try env.progressStore.buildTurnKnew(volumeID: vUnsyncedID) == ["raw": ["srv-save-1"]])

        // Unfiled book reconciliation via fetchCatalogSnapshot (refreshSource).
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: unfiledID, editionKey: "raw", pageIndex: 15, totalPages: 200, isCompleted: false, updatedAt: now),
            needsSync: false
        )
        server.setUnfiledWorks([
            .init(id: 201, slug: "unfiled-book", title: "Unfiled Book", volume: nil, unread: false, finished: true),
        ])
        try await env.refreshSource(source)

        #expect(try env.progressStore.fetchProgress(volumeID: unfiledID).isEmpty)
        let unfiledVol = try #require(try env.catalogStore.fetchVolume(id: unfiledID, includeEPUB: true))
        #expect(unfiledVol.serverReadState == .finished)
        #expect(unfiledVol.isFinished == true)
        let unfiledSeries = try #require(env.series.first(where: { $0.id == "taiyaku-1:unfiled:unfiled-book" }))
        #expect(unfiledSeries.unreadCount == 0)

        // Pending offline mark survives a refresh where mark flush fails (server returns stale unreadCount).
        server.setMarkStatus(503)
        let vol3 = try #require(try env.catalogStore.fetchVolume(id: vWebUnreadID, includeEPUB: true))
        env.markVolume(vol3, completed: true)
        await env.waitForPendingProgressSyncs()
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: vWebUnreadID)?.action == .read)

        // Refresh series while /api/library/marks still fails (503) and server returns stale finishedOverride = 2.
        await env.refreshSeriesDetail(series: series, taiyakuLibraryID: nil, userInitiated: true)
        #expect(try env.catalogStore.fetchVolume(id: vWebUnreadID, includeEPUB: true)?.serverReadState == .finished)
        // 4 volumes total: v-web-read (finished), v-web-read-epub (finished), v-web-unread (pending local .finished), v-unsynced (in progress) -> 1 unread!
        #expect(env.series.first(where: { $0.id == seriesID })?.unreadCount == 1)
    }

    @Test("prepareTaiyakuReader handles 204 clear, prunes absent synced editions, and reader close preserves server-finished badges")
    func testPrepareTaiyakuReader204ClearAndEditionPruningAndReaderCloseBadge() async throws {
        let server = LibraryMarksServerStub()
        let (env, source, cleanup) = try await makeEnv(server: server)
        defer { cleanup() }

        let seriesID = "taiyaku-1:series:1"
        let series = Series(id: seriesID, sourceID: source.id, title: "Five Volume Series", volumeCount: 5, unreadCount: 3)
        var volumes: [Volume] = []
        for idx in 1...5 {
            let slug = "vol-\(idx)"
            let id = TaiyakuClient.volumeID(sourceID: source.id, slug: slug)
            let raw = Edition(id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: "raw"), key: "raw", label: "Raw", pageCount: 200, isDefault: true, mediaKind: .comic, volumeID: id)
            let en = Edition(id: TaiyakuClient.editionID(sourceID: source.id, slug: slug, key: "en"), key: "en", label: "EN", pageCount: 200, isDefault: false, mediaKind: .comic, volumeID: id)
            let state: ServerReadState = (idx == 1 || idx == 3) ? .finished : .unread
            volumes.append(Volume(
                id: id,
                sourceID: source.id,
                seriesID: seriesID,
                title: "Volume \(idx)",
                volumeNumber: Double(idx),
                mediaKind: .comic,
                editions: [raw, en],
                remoteWorkID: Int64(idx),
                serverReadState: state
            ))
        }
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: volumes,
            editions: volumes.flatMap(\.editions),
            pruneMissing: false,
            volumeServerReadStateUpdate: .replaceFromServer
        )
        server.setSeriesWorks(volumes.enumerated().map { idx, vol in
            .init(
                id: Int64(idx + 1),
                slug: "vol-\(idx + 1)",
                title: vol.title,
                volume: Double(idx + 1),
                editions: [("raw", "Raw", 200, false), ("en", "EN", 200, false)],
                unread: vol.serverReadState == .unread,
                finished: vol.serverReadState == .finished
            )
        })

        // 1. Direct prepareTaiyakuReader receiving 204 clears synced rows across editions, clears O916 state, opens at page 0.
        let vol2 = volumes[1]
        let now = Date()
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vol2.id, editionKey: "raw", pageIndex: 42, totalPages: 200, isCompleted: false, updatedAt: now),
            needsSync: false
        )
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vol2.id, editionKey: "en", pageIndex: 88, totalPages: 200, isCompleted: false, updatedAt: now),
            needsSync: false
        )
        try env.progressStore.recordServerPositionKnown(
            volumeID: vol2.id,
            sourceID: source.id,
            editionKey: "raw",
            saveID: "srv-2",
            seqFloor: 1
        )
        server.setPositions([], forSlug: "vol-2")

        let prep204 = try await env.prepareTaiyakuReader(for: vol2, currentEditions: vol2.editions)
        #expect(prep204.resolvedPageIndex == 0)
        #expect(try env.progressStore.fetchProgress(volumeID: vol2.id).isEmpty)
        #expect(try env.progressStore.buildTurnKnew(volumeID: vol2.id).isEmpty)
        #expect(try env.catalogStore.fetchVolume(id: vol2.id, includeEPUB: true)?.serverReadState == .unread)

        // 2. Non-empty remotePositions prunes synced editions absent from server and sets serverReadState from newest.
        let vol4 = volumes[3]
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vol4.id, editionKey: "raw", pageIndex: 50, totalPages: 200, isCompleted: false, updatedAt: now),
            needsSync: false
        )
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vol4.id, editionKey: "en", pageIndex: 60, totalPages: 200, isCompleted: false, updatedAt: now),
            needsSync: false
        )
        server.setPositions([
            TaiyakuPositionDTO(
                edition: "raw",
                slot: 199,
                updated: "2026-12-17T12:00:00Z",
                end: TaiyakuEndObservationDTO(kind: "last_page"),
                save: "save-end"
            ),
        ], forSlug: "vol-4")

        _ = try await env.prepareTaiyakuReader(for: vol4, currentEditions: vol4.editions)
        #expect(try env.progressStore.fetchProgress(volumeID: vol4.id, editionKey: "en") == nil)
        #expect(try env.catalogStore.fetchVolume(id: vol4.id, includeEPUB: true)?.serverReadState == .finished)

        // 3. Closing reader on Vol 2 (with Vol 1, Vol 3, Vol 4 server-finished and Vol 1 & Vol 3 having progress == nil)
        // preserves unreadCount == 2 (never clobbers to 5).
        env.finishReaderSession(seriesID: seriesID)
        #expect(env.series.first(where: { $0.id == seriesID })?.unreadCount == 2)

        // 4. Old-server response without `end` matching a completed local row keeps serverReadState == .finished.
        let vol5 = volumes[4]
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vol5.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: now),
            needsSync: false
        )
        try env.catalogStore.setServerReadState(.finished, forVolumeID: vol5.id)
        server.setPositions([
            TaiyakuPositionDTO(
                edition: "raw",
                slot: 199,
                updated: "2026-12-17T12:00:00Z",
                end: nil,
                save: nil
            ),
        ], forSlug: "vol-5")

        _ = try await env.prepareTaiyakuReader(for: vol5, currentEditions: vol5.editions)
        #expect(try env.catalogStore.fetchVolume(id: vol5.id, includeEPUB: true)?.serverReadState == .finished)
    }

    @Test("prepareTaiyakuReader skips stale server reconciliation when pending unread mark flush hits 503")
    func testPrepareTaiyakuReaderSkipsStaleServerPositionWhileUnreadMarkFlushHits503() async throws {
        let server = LibraryMarksServerStub()
        let (env, source, cleanup) = try await makeEnv(server: server)
        defer { cleanup() }

        let (series, volume) = try seedSeriesAndVolume(in: env, source: source, serverReadState: .inProgress)
        server.setSeriesWorks([
            .init(
                id: 42,
                slug: "vol-1",
                title: "vol-1",
                volume: 1,
                editions: [("raw", "Raw", 200, false), ("en", "EN", 200, false)],
                unread: false,
                finished: false
            ),
        ])
        server.setPositions([
            TaiyakuPositionDTO(
                edition: "raw",
                slot: 80,
                updated: "2026-12-17T12:00:00Z",
                end: nil,
                save: "srv-old-save"
            ),
        ], forSlug: "vol-1")

        // Queue a local .unread mark while POST /api/library/marks returns 503.
        server.setMarkStatus(503)
        env.markVolume(volume, completed: false)
        await env.waitForPendingProgressSyncs()
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id)?.action == .unread)

        // Opening the reader while marks still return 503 must open at page 0 without re-adopting
        // the stale server position or raising an O916 conflict offer.
        let prep = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prep.resolvedPageIndex == 0)
        #expect(prep.adoptedProgress.isEmpty)
        #expect(prep.conflictingProgress.isEmpty)
        #expect(prep.pendingOffersByEdition.isEmpty)
        #expect(prep.didReadServerPositions == false)
        #expect(try env.progressStore.fetchProgress(volumeID: volume.id).isEmpty)
        #expect(try env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id)?.action == .unread)
        #expect(try env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.serverReadState == .unread)

        // Even after a local turn while the .unread mark is still queued behind 503, reopening must
        // keep the local turn without raising a bogus O916 conflict offer against the stale save.
        env.saveProgress(
            ReadingProgress(
                volumeID: volume.id,
                editionKey: "raw",
                pageIndex: 5,
                totalPages: 200,
                isCompleted: false,
                updatedAt: Date()
            ),
            sourceID: source.id,
            seriesID: series.id,
            refreshUI: true,
            debounceSync: false
        )
        await env.waitForPendingProgressSyncs()
        #expect(try env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id)?.action == .unread)

        let prepAfterTurn = try await env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(prepAfterTurn.resolvedPageIndex == 5)
        #expect(prepAfterTurn.adoptedProgress.isEmpty)
        #expect(prepAfterTurn.pendingOffersByEdition.isEmpty)
        #expect(try env.progressStore.fetchPendingOffers(volumeID: volume.id).isEmpty)
    }

    @Test("storeSource credential or URL change wipes pending_library_marks and serverReadState (plus remoteWorkID on URL change)")
    func testStoreSourceCredentialOrURLChangeWipesPendingMarksAndServerReadState() async throws {
        let server = LibraryMarksServerStub()
        let (env, source, cleanup) = try await makeEnv(server: server)
        defer { cleanup() }

        let (_, volume) = try seedSeriesAndVolume(in: env, source: source, remoteWorkID: 77, serverReadState: .finished)
        try env.catalogStore.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: volume.id, sourceID: source.id, remoteWorkID: 77, action: .read, updatedAt: Date())
        )

        // Credential change wipes pending_library_marks and serverReadState, preserves remoteWorkID.
        try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: source.name,
            baseURL: source.baseURL,
            sourceCredentials: .basic(username: "bob", password: "pw"),
            replaceCredentials: true
        )
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)
        let afterCreds = try #require(try env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true))
        #expect(afterCreds.serverReadState == nil)
        #expect(afterCreds.remoteWorkID == 77)

        // Re-populate and change URL -> wipes pending_library_marks, serverReadState, AND remoteWorkID.
        try env.catalogStore.setServerReadState(.finished, forVolumeID: volume.id)
        try env.catalogStore.upsertPendingLibraryMark(
            PendingLibraryMark(volumeID: volume.id, sourceID: source.id, remoteWorkID: 77, action: .unread, updatedAt: Date())
        )
        try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: source.name,
            baseURL: URL(string: "https://other-server.local")!,
            sourceCredentials: .basic(username: "bob", password: "pw"),
            replaceCredentials: true
        )
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)
        let afterURL = try #require(try env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true))
        #expect(afterURL.serverReadState == nil)
        #expect(afterURL.remoteWorkID == nil)
    }

    @Test("In-flight library mark response from previous account on same URL is dropped on credential swap")
    func testInFlightLibraryMarkDroppedOnCredentialSwap() async throws {
        let server = LibraryMarksServerStub()
        let defaults = EphemeralUserDefaults(prefix: "taiyaku.marks.epoch")
        defer { defaults.cleanup() }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let env = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: defaults.defaults,
            urlSession: URLSession(configuration: config),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await env.storedPathRewrite?.value
        let source = Source(
            id: "taiyaku-1",
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://\(server.host)")!
        )
        try env.catalogStore.upsertSources([source])
        env.reloadFromStore()
        let (_, volume) = try seedSeriesAndVolume(in: env, source: source, remoteWorkID: 77, serverReadState: .unread)

        let (markStarted, markStartedCont) = AsyncStream<Void>.makeStream()
        let allowMarkReply = DispatchSemaphore(value: 0)
        server.setMarkStatus(404)
        server.setBeforeMarkResponse { _ in
            markStartedCont.yield()
            _ = allowMarkReply.wait(timeout: .now() + 5)
        }

        env.markVolume(volume, completed: true)
        var iter = markStarted.makeAsyncIterator()
        _ = await iter.next()

        // Switch credentials on the same baseURL while Account A's 404 mark response is in flight.
        _ = try await env.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: source.name,
            baseURL: source.baseURL,
            sourceCredentials: .basic(username: "bob", password: "pwB"),
            replaceCredentials: true
        )
        allowMarkReply.signal()
        await env.waitForPendingProgressSyncs()

        // Account A's 404 must not mark the source as legacy-marks or send a fallback PUT for Account B.
        #expect(server.puts.isEmpty)
        server.setBeforeMarkResponse(nil)
        server.setMarkStatus(204)
        server.resetLogs()
        try env.catalogStore.setServerReadState(.unread, forVolumeID: volume.id)
        env.markVolume(volume, completed: true)
        await env.waitForPendingProgressSyncs()
        #expect(server.marks.count == 1)
        #expect(server.puts.isEmpty)
    }

    // MARK: - Server clear tracking (O928)

    private func makeClearTrackingFixture(
        checkedSaves: Bool = true,
        works: [LibraryMarksServerStub.WorkFixture] = [
            .init(id: 1, slug: "vol-1", title: "Vol 1", volume: 1)
        ],
        unfiled: [LibraryMarksServerStub.WorkFixture] = []
    ) async throws -> (
        env: AppEnvironment,
        server: LibraryMarksServerStub,
        source: Source,
        series: Series,
        volumes: [Volume],
        cleanup: () -> Void
    ) {
        let server = LibraryMarksServerStub(checkedSaves: checkedSaves)
        server.setSeriesWorks(works)
        server.setUnfiledWorks(unfiled)
        let suiteName = "taiyaku.clears.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let env = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: defaults,
            urlSession: URLSession(configuration: config),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await env.storedPathRewrite?.value
        let source = try await env.saveSource(
            existingID: nil,
            kind: .taiyaku,
            name: "Home",
            baseURL: URL(string: "https://\(server.host)")!,
            sourceCredentials: nil
        )
        try await env.refreshSource(source)
        let series = try #require(env.series.first)
        if series.itemKind == .series {
            await env.refreshSeriesDetail(series: series, taiyakuLibraryID: nil, userInitiated: true)
        }
        let volumes = try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true)
        return (env, server, source, series, volumes, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @Test("Offline finish does not undo web mark as unread")
    func offlineFinishDoesNotUndoMarkAsUnread() async throws {
        let fix = try await makeClearTrackingFixture()
        defer { fix.cleanup() }
        let volume = try #require(fix.volumes.first)

        fix.server.setPutTransportError(.notConnectedToInternet)
        fix.env.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: Date()),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()

        let clearID = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c1")
        fix.server.setPutTransportError(nil)
        fix.server.resetLogs()

        await fix.env.syncPendingProgress()

        #expect(fix.server.puts.count == 1)
        let put = try #require(fix.server.puts.first)
        #expect(put.body.knew == nil)
        #expect(put.body.knewClear == .null)
        #expect(fix.server.putStatuses == [409])
        #expect(fix.server.positions(forSlug: "vol-1").isEmpty)
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw") == nil)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.serverReadState == .unread)
        #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == clearID)
    }

    @Test("A volume that the server says was marked unread no longer counts as read here")
    func anUnreadMarkThatRefusesATurnClearsTheDate() async throws {
        // With volume 2 finished elsewhere, a date left on volume 1 would bring up volume 3.
        let fix = try await makeClearTrackingFixture(works: [
            .init(id: 1, slug: "vol-1", title: "Vol 1", volume: 1),
            .init(id: 2, slug: "vol-2", title: "Vol 2", volume: 2, unread: false, finished: true),
            .init(id: 3, slug: "vol-3", title: "Vol 3", volume: 3),
        ])
        defer { fix.cleanup() }
        let volume = try #require(fix.volumes.first)
        try fix.env.catalogStore.setReadHere(Date(), forVolumeID: volume.id)
        fix.env.reloadFromStore()
        #expect(fix.env.continueReading.map(\.id) == [fix.volumes[2].id])

        fix.server.setPutTransportError(.notConnectedToInternet)
        fix.env.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: Date()),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()
        _ = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c1")
        fix.server.setPutTransportError(nil)
        await fix.env.syncPendingProgress()

        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id).isEmpty)
        #expect(try fix.env.catalogStore.fetchContinueReading(includeEPUB: true).isEmpty)
    }

    @Test("Offline finish does not overwrite post-clear reread on another device")
    func offlineFinishDoesNotOverwritePostClearReread() async throws {
        let fix = try await makeClearTrackingFixture()
        defer { fix.cleanup() }
        let volume = try #require(fix.volumes.first)

        fix.server.setPutTransportError(.notConnectedToInternet)
        fix.env.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: Date()),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()

        let clearID = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c1")
        fix.server.setServerPosition(slug: "vol-1", edition: "raw", slot: 5, isCompleted: false, save: "web-reread")
        fix.server.setPutTransportError(nil)
        fix.server.resetLogs()

        await fix.env.syncPendingProgress()

        #expect(fix.server.puts.count == 1)
        let put = try #require(fix.server.puts.first)
        #expect(put.body.knew == nil)
        #expect(put.body.knewClear == .null)
        #expect(fix.server.putStatuses == [409])
        let stored = fix.server.positions(forSlug: "vol-1")
        #expect(stored.count == 1)
        #expect(stored.first?.slot == 5)
        #expect(stored.first?.save == "web-reread")
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw") == nil)
        #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == clearID)
    }

    @Test("Offline finish still replaces newer place without mark as unread (Decision 4)")
    func offlineFinishStillReplacesNewerPlaceWithoutClear() async throws {
        let fix = try await makeClearTrackingFixture()
        defer { fix.cleanup() }
        let volume = try #require(fix.volumes.first)

        fix.server.setPutTransportError(.notConnectedToInternet)
        fix.env.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: Date()),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()

        fix.server.setServerPosition(slug: "vol-1", edition: "raw", slot: 5, isCompleted: false, save: "web-p5")
        fix.server.setPutTransportError(nil)
        fix.server.resetLogs()

        await fix.env.syncPendingProgress()

        #expect(fix.server.puts.count == 1)
        let put = try #require(fix.server.puts.first)
        #expect(put.body.knew == nil)
        #expect(put.body.knewClear == .null)
        #expect(fix.server.putStatuses == [204])
        let stored = fix.server.positions(forSlug: "vol-1")
        #expect(stored.count == 1)
        #expect(stored.first?.slot == 199)
        #expect(stored.first?.end != nil)
    }

    @Test("All-offline waiting turn does not undo mark as unread")
    func allOfflineWaitingTurnDoesNotUndoMarkAsUnread() async throws {
        let fix = try await makeClearTrackingFixture()
        defer { fix.cleanup() }
        let volume = try #require(fix.volumes.first)

        fix.server.setPutTransportError(.notConnectedToInternet)
        fix.env.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 12, totalPages: 200, isCompleted: false, updatedAt: Date()),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()

        let clearID = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c1")
        fix.server.setPutTransportError(nil)
        fix.server.resetLogs()

        await fix.env.syncPendingProgress()

        #expect(fix.server.puts.count == 1)
        let put = try #require(fix.server.puts.first)
        #expect(put.body.knew == [:])
        #expect(put.body.knewClear == .null)
        #expect(fix.server.putStatuses == [409])
        #expect(fix.server.positions(forSlug: "vol-1").isEmpty)
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw") == nil)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == clearID)
    }

    @Test("Single unanswered save waiting turn does not undo mark as unread")
    func singleUnansweredSaveWaitingTurnDoesNotUndoMarkAsUnread() async throws {
        let fix = try await makeClearTrackingFixture()
        defer { fix.cleanup() }
        let volume = try #require(fix.volumes.first)

        // First save reaches server but its response is lost, leaving save1 in unconfirmedOwn.
        fix.server.setLoseNextPutResponse(true)
        fix.env.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 1, totalPages: 200, isCompleted: false, updatedAt: Date()),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()
        let firstSaveID = try #require(fix.server.puts.first?.body.save)
        #expect(fix.server.positions(forSlug: "vol-1").first?.save == firstSaveID)

        // Turn to page 2 offline, then web marks unread (c1).
        fix.server.setPutTransportError(.notConnectedToInternet)
        fix.env.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 2, totalPages: 200, isCompleted: false, updatedAt: Date()),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()

        let clearID = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c1")
        fix.server.setPutTransportError(nil)
        fix.server.resetLogs()

        await fix.env.syncPendingProgress()

        #expect(fix.server.puts.count == 1)
        let put = try #require(fix.server.puts.first)
        #expect(put.body.knew == ["raw": [firstSaveID]])
        #expect(put.body.knewClear == .null)
        #expect(fix.server.putStatuses == [409])
        #expect(fix.server.positions(forSlug: "vol-1").isEmpty)
        #expect(try fix.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "raw") == nil)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == clearID)
    }

    @Test("Online and offline self mark as unread followed by offline reread succeeds")
    func onlineAndOfflineSelfMarkUnreadFollowedByOfflineRereadSucceeds() async throws {
        // (a) Online Mark as Unread (Taiyaku-Clear: c1) -> offline reread -> reconnect -> 204.
        do {
            let fix = try await makeClearTrackingFixture()
            defer { fix.cleanup() }
            let volume = try #require(fix.volumes.first)
            fix.server.setServerPosition(slug: "vol-1", edition: "raw", slot: 50, isCompleted: true, save: "old-save")

            fix.env.markVolume(volume, completed: false)
            await fix.env.waitForPendingProgressSyncs()
            let clearID = try #require(fix.server.clearedID(forSlug: "vol-1"))
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == clearID)

            fix.server.setPutTransportError(.notConnectedToInternet)
            fix.env.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 3, totalPages: 200, isCompleted: false, updatedAt: Date()),
                sourceID: fix.source.id,
                seriesID: volume.seriesID,
                debounceSync: false
            )
            await fix.env.waitForPendingProgressSyncs()

            fix.server.setPutTransportError(nil)
            fix.server.resetLogs()
            await fix.env.syncPendingProgress()

            #expect(fix.server.puts.count == 1)
            let put = try #require(fix.server.puts.first)
            #expect(put.body.knewClear == .id(clearID))
            #expect(fix.server.putStatuses == [204])
            #expect(fix.server.positions(forSlug: "vol-1").first?.slot == 3)
        }

        // (b) Offline Mark as Unread + offline reread -> reconnect -> flush receives Taiyaku-Clear -> PUT sends it -> 204.
        do {
            let fix = try await makeClearTrackingFixture()
            defer { fix.cleanup() }
            let volume = try #require(fix.volumes.first)
            fix.server.setServerPosition(slug: "vol-1", edition: "raw", slot: 50, isCompleted: true, save: "old-save")

            fix.server.setMarkTransportError(.notConnectedToInternet)
            fix.server.setPutTransportError(.notConnectedToInternet)
            fix.env.markVolume(volume, completed: false)
            await fix.env.waitForPendingProgressSyncs()
            #expect(try fix.env.catalogStore.hasPendingLibraryMark(volumeID: volume.id) == true)

            fix.env.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 4, totalPages: 200, isCompleted: false, updatedAt: Date()),
                sourceID: fix.source.id,
                seriesID: volume.seriesID,
                debounceSync: false
            )
            await fix.env.waitForPendingProgressSyncs()

            fix.server.setMarkTransportError(nil)
            fix.server.setPutTransportError(nil)
            fix.server.resetLogs()
            await fix.env.syncPendingProgress()

            let clearID = try #require(fix.server.clearedID(forSlug: "vol-1"))
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == clearID)
            #expect(fix.server.puts.count == 1)
            let put = try #require(fix.server.puts.first)
            #expect(put.body.knewClear == .id(clearID))
            #expect(fix.server.putStatuses == [204])
            #expect(fix.server.positions(forSlug: "vol-1").first?.slot == 4)
        }
    }

    @Test("Catalog and series refresh seed WorkCard.cleared for clean volumes without altering queued turns")
    func catalogRefreshSeedsWorkCardClearedForOfflineDownloadRead() async throws {
        // (a) Clean volume: web marks unread -> refreshSeriesDetail seeds cleared -> offline read/finish succeeds.
        do {
            let fix = try await makeClearTrackingFixture()
            defer { fix.cleanup() }
            let volume = try #require(fix.volumes.first)
            let clearID = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c-series")

            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == clearID)

            fix.server.setPutTransportError(.notConnectedToInternet)
            fix.env.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: Date()),
                sourceID: fix.source.id,
                seriesID: volume.seriesID,
                debounceSync: false
            )
            await fix.env.waitForPendingProgressSyncs()

            fix.server.setPutTransportError(nil)
            fix.server.resetLogs()
            await fix.env.syncPendingProgress()

            #expect(fix.server.puts.count == 1)
            let put = try #require(fix.server.puts.first)
            #expect(put.body.knew == nil)
            #expect(put.body.knewClear == .id(clearID))
            #expect(fix.server.putStatuses == [204])
            #expect(fix.server.positions(forSlug: "vol-1").first?.end != nil)
        }

        // (a2) Clean unfiled volume: refreshSource seeds cleared from /api/library/series unfiled cards.
        do {
            let fix = try await makeClearTrackingFixture(
                works: [],
                unfiled: [.init(id: 2, slug: "vol-1", title: "Vol 1", volume: 1)]
            )
            defer { fix.cleanup() }
            let volume = try #require(fix.volumes.first)
            let clearID = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c-catalog")

            try await fix.env.refreshSource(fix.source)
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == clearID)

            fix.server.resetLogs()
            fix.env.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 9, totalPages: 200, isCompleted: false, updatedAt: Date()),
                sourceID: fix.source.id,
                seriesID: volume.seriesID,
                debounceSync: false
            )
            await fix.env.waitForPendingProgressSyncs()

            #expect(fix.server.puts.count == 1)
            let put = try #require(fix.server.puts.first)
            #expect(put.body.knewClear == .id(clearID))
            #expect(fix.server.putStatuses == [204])
        }

        // (b) Sibling: queued pre-clear needsSync = 1 turn before refresh -> refresh does NOT seed clearID -> turn still dropped.
        do {
            let fix = try await makeClearTrackingFixture(
                works: [.init(id: 1, slug: "vol-1", title: "Vol 1", volume: 1)],
                unfiled: [.init(id: 2, slug: "solo-1", title: "Solo 1", volume: 1)]
            )
            defer { fix.cleanup() }
            let multiSeries = try #require(fix.env.series.first(where: { $0.itemKind == .series }))
            await fix.env.refreshSeriesDetail(series: multiSeries, taiyakuLibraryID: nil, userInitiated: true)
            let seriesVol = try #require(try fix.env.catalogStore.fetchVolumes(seriesID: multiSeries.id, includeEPUB: true).first)
            let soloSeries = try #require(fix.env.series.first(where: { $0.itemKind == .book }))
            let soloVolID = try #require(soloSeries.standaloneVolumeID)
            let soloVol = try #require(try fix.env.catalogStore.fetchVolume(id: soloVolID, includeEPUB: true))

            fix.server.setPutTransportError(.notConnectedToInternet)
            fix.env.saveProgress(
                ReadingProgress(volumeID: seriesVol.id, editionKey: "raw", pageIndex: 7, totalPages: 200, isCompleted: false, updatedAt: Date()),
                sourceID: fix.source.id,
                seriesID: seriesVol.seriesID,
                debounceSync: false
            )
            fix.env.saveProgress(
                ReadingProgress(volumeID: soloVol.id, editionKey: "raw", pageIndex: 3, totalPages: 200, isCompleted: false, updatedAt: Date()),
                sourceID: fix.source.id,
                seriesID: soloVol.seriesID,
                debounceSync: false
            )
            await fix.env.waitForPendingProgressSyncs()

            let seriesClear = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c-preclear")
            let soloClear = fix.server.markUnreadOnServer(slug: "solo-1", clearID: "c-preclear-solo")
            await fix.env.refreshSeriesDetail(series: multiSeries, taiyakuLibraryID: nil, userInitiated: true)
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: seriesVol.id) == nil)
            try await fix.env.refreshSource(fix.source)
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: soloVol.id) == nil)

            fix.server.setPutTransportError(nil)
            fix.server.resetLogs()
            await fix.env.syncPendingProgress()

            #expect(fix.server.puts.count == 2)
            #expect(fix.server.puts.allSatisfy { $0.body.knewClear == .null })
            #expect(fix.server.putStatuses == [409, 409])
            #expect(fix.server.positions(forSlug: "vol-1").isEmpty)
            #expect(fix.server.positions(forSlug: "solo-1").isEmpty)
            #expect(try fix.env.progressStore.fetchProgress(volumeID: seriesVol.id, editionKey: "raw") == nil)
            #expect(try fix.env.progressStore.fetchProgress(volumeID: soloVol.id, editionKey: "raw") == nil)
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: seriesVol.id) == seriesClear)
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: soloVol.id) == soloClear)
        }
    }

    @Test("Stale overlapping series refresh does not regress a newer clear learned mid-flight")
    func staleSeriesRefreshDoesNotRegressNewerClear() async throws {
        let fix = try await makeClearTrackingFixture()
        defer { fix.cleanup() }
        let volume = try #require(fix.volumes.first)
        _ = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c-stale")

        let (fetchStarted, fetchStartedCont) = AsyncStream<Void>.makeStream()
        let releaseFetch = DispatchSemaphore(value: 0)
        fix.server.setBeforeSeriesDetailResponse {
            fetchStartedCont.yield()
            _ = releaseFetch.wait(timeout: .now() + 5)
        }

        let refreshTask = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        var iter = fetchStarted.makeAsyncIterator()
        _ = await iter.next()

        // While the series refresh is in flight (having snapshotted seqFloor = 0), another clear lands
        // and the device learns it via opening the reader.
        let newerClear = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c-newer")
        let _ = try await fix.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == newerClear)

        // Note: the stub reads seriesWorks after the semaphore, so seed c-stale back to simulate a stale payload.
        _ = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c-stale")
        releaseFetch.signal()
        await refreshTask.value

        #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == newerClear)
    }

    @Test(
        "A series answer from before a volume was finished here does not take the finish back",
        arguments: [true, false]
    )
    func aSeriesAnswerFromBeforeAFinishDoesNotUndoIt(byMark: Bool) async throws {
        let fix = try await makeClearTrackingFixture(works: (1...3).map {
            .init(id: Int64($0), slug: "vol-\($0)", title: "Vol \($0)", volume: Double($0))
        })
        defer { fix.cleanup() }
        let volume = fix.volumes[0]
        fix.server.resetLogs()

        let gate = CatalogServer.Gate()
        fix.server.setAfterSeriesDetailRead { gate.pass() }
        let refresh = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        await gate.reached()

        if byMark {
            fix.env.markVolume(volume, completed: true)
        } else {
            fix.env.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: Date()),
                sourceID: fix.source.id,
                seriesID: volume.seriesID,
                debounceSync: false
            )
        }
        await fix.env.waitForPendingProgressSyncs()
        // The server has the finish, so nothing that waits here protects it from the older answer.
        #expect(fix.server.marks.count == (byMark ? 1 : 0))
        #expect(fix.server.putStatuses == (byMark ? [] : [204]))
        #expect(try !fix.env.catalogStore.hasPendingLibraryMark(volumeID: volume.id))
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
        gate.open()
        await refresh.value

        #expect(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.isFinished == true)
        #expect(fix.env.continueReading.map(\.id) == [fix.volumes[1].id])
        // The answer counts volume 1 as unread.
        #expect(fix.env.series.first?.unreadCount == 2)
        #expect(fix.server.requests.filter { $0 == "GET /api/library/series/1" }.count == 1)
    }

    @Test(
        "A finish that the server confirms while an older series answer is stored is not taken back",
        arguments: [true, false]
    )
    func aFinishConfirmedWhileASeriesIsStoredStays(byMark: Bool) async throws {
        let fix = try await makeClearTrackingFixture(works: (1...3).map {
            .init(id: Int64($0), slug: "vol-\($0)", title: "Vol \($0)", volume: Double($0))
        })
        defer { fix.cleanup() }
        let volume = fix.volumes[0]
        fix.server.resetLogs()

        let answerGate = CatalogServer.Gate(), sendGate = CatalogServer.Gate()
        fix.server.setAfterSeriesDetailRead { answerGate.pass() }
        fix.server.setBeforeMarkResponse { _ in sendGate.pass() }
        fix.server.setBeforePutResponse { sendGate.pass() }
        let refresh = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        await answerGate.reached()

        if byMark {
            fix.env.markVolume(volume, completed: true)
        } else {
            fix.env.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: Date()),
                sourceID: fix.source.id,
                seriesID: volume.seriesID,
                debounceSync: false
            )
        }
        await sendGate.reached()
        let write = HeldVolumeWrite()
        fix.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        answerGate.open()
        await write.reached()
        fix.server.setServerPosition(slug: "vol-1", slot: 199, isCompleted: true)
        sendGate.open()
        await refresh.value
        await fix.env.waitForPendingProgressSyncs()

        #expect(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.isFinished == true)
        #expect(fix.env.continueReading.map(\.id) == [fix.volumes[1].id])
        #expect(fix.server.requests.filter { $0 == "GET /api/library/series/1" }.count == 1)

        // A later answer says finished, but cannot say when the volume was read here.
        await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        #expect(fix.env.continueReading.map(\.id) == [fix.volumes[1].id])
    }

    @Test("What else an older series answer brings is shown")
    func aSeriesAnswerFromBeforeAMarkIsShown() async throws {
        func works(_ count: Int) -> [LibraryMarksServerStub.WorkFixture] {
            (1...count).map { .init(id: Int64($0), slug: "vol-\($0)", title: "Vol \($0)", volume: Double($0)) }
        }
        let fix = try await makeClearTrackingFixture(works: works(2))
        defer { fix.cleanup() }
        fix.server.setSeriesWorks(works(3))

        let answerGate = CatalogServer.Gate(), sendGate = CatalogServer.Gate()
        fix.server.setAfterSeriesDetailRead { answerGate.pass() }
        fix.server.setBeforeMarkResponse { _ in sendGate.pass() }
        let refresh = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        await answerGate.reached()
        fix.env.markVolume(fix.volumes[1], completed: true)
        await sendGate.reached()
        #expect(fix.env.continueReading.isEmpty)
        let write = HeldVolumeWrite()
        fix.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        answerGate.open()
        await write.reached()
        sendGate.open()
        await refresh.value
        await fix.env.waitForPendingProgressSyncs()

        #expect(fix.env.continueReading.map(\.title) == ["Vol 3"])
        // The answer that was stored is from before volume 2 was finished.
        #expect(fix.env.series.first?.unreadCount == 2)
        #expect(fix.env.lastErrorMessage == nil)
    }

    /// The server can take a mark in the moment between the answer and its write, which then finds no mark that waits and
    /// brings the state from before it.
    @Test("A mark stays when an older series answer is stored over it", arguments: [true, false])
    func aMarkStaysUnderAnOlderSeriesAnswer(asRead: Bool) async throws {
        let fix = try await makeClearTrackingFixture(works: (1...2).map {
            .init(id: Int64($0), slug: "vol-\($0)", title: "Vol \($0)", volume: Double($0), unread: asRead, finished: !asRead)
        })
        defer { fix.cleanup() }
        let volume = fix.volumes[0]
        let answerGate = CatalogServer.Gate(), sendGate = CatalogServer.Gate()
        fix.server.setAfterSeriesDetailRead { answerGate.pass() }
        fix.server.setBeforeMarkResponse { _ in sendGate.pass() }
        let refresh = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        await answerGate.reached()
        fix.env.markVolume(volume, completed: asRead)
        await sendGate.reached()
        // As the store is in that moment, which no test can hold.
        let mark = try #require(try fix.env.catalogStore.fetchPendingLibraryMark(volumeID: volume.id))
        _ = try fix.env.catalogStore.deletePendingLibraryMark(
            volumeID: volume.id, ifUpdatedAtAtMost: mark.updatedAt, onlyAction: mark.action
        )
        let write = HeldVolumeWrite()
        fix.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        answerGate.open()
        await write.reached()
        sendGate.open()
        await refresh.value
        await fix.env.waitForPendingProgressSyncs()

        #expect(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.isFinished == asRead)
        #expect(fix.env.series.first?.unreadCount == 1)
        #expect(fix.server.marks.count == 1)
    }

    /// Every edit of a source ends the work on it. A new name leaves the read states, so the older ones would stay.
    @Test("A mark stays when the source is renamed after an older answer was stored over it", arguments: [true, false])
    func aMarkStaysWhenTheSourceIsRenamed(asRead: Bool) async throws {
        let fix = try await makeClearTrackingFixture(works: (1...2).map {
            .init(
                id: Int64($0), slug: "vol-\($0)", title: "Vol \($0)", volume: Double($0), unread: asRead,
                finished: !asRead
            )
        })
        defer { fix.cleanup() }
        let volume = fix.volumes[0]
        let gate = CatalogServer.Gate()
        fix.server.setAfterSeriesDetailRead { gate.pass() }
        let refresh = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        await gate.reached()
        fix.env.markVolume(volume, completed: asRead)
        await fix.env.waitForPendingProgressSyncs()
        let write = HeldVolumeWrite(untilCommitted: true)
        fix.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        gate.open()
        await write.reached()
        // The edit waits for the database, and the answer is committed by then.
        _ = try await fix.env.saveSource(
            existingID: fix.source.id, kind: .taiyaku, name: "Renamed", baseURL: fix.source.baseURL,
            sourceCredentials: nil
        )
        await refresh.value

        #expect(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.isFinished == asRead)
        #expect(fix.env.series.first?.unreadCount == 1)
        #expect(fix.server.marks.count == 1)
    }

    /// A new password can be that of another reader, who has marked nothing.
    @Test("A mark is not put back once an edit has cleared the read states")
    func aMarkIsNotPutBackAfterANewPassword() async throws {
        let fix = try await makeClearTrackingFixture(works: (1...2).map {
            .init(id: Int64($0), slug: "vol-\($0)", title: "Vol \($0)", volume: Double($0))
        })
        defer { fix.cleanup() }
        let volume = fix.volumes[0]
        let gate = CatalogServer.Gate()
        fix.server.setAfterSeriesDetailRead { gate.pass() }
        let refresh = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        await gate.reached()
        fix.env.markVolume(volume, completed: true)
        await fix.env.waitForPendingProgressSyncs()
        let write = HeldVolumeWrite(untilCommitted: true)
        fix.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        gate.open()
        await write.reached()
        _ = try await fix.env.saveSource(
            existingID: fix.source.id, kind: .taiyaku, name: "Home", baseURL: fix.source.baseURL,
            sourceCredentials: .basic(username: "reader", password: UUID().uuidString), replaceCredentials: true
        )
        await refresh.value
        #expect(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.serverReadState == nil)
    }

    @Test("A mark that still waits is not taken back with the one before it")
    func aWaitingMarkStaysUnderAnOlderSeriesAnswer() async throws {
        let fix = try await makeClearTrackingFixture(works: [
            .init(id: 1, slug: "vol-1", title: "Vol 1", volume: 1, unread: false, finished: true),
        ])
        defer { fix.cleanup() }
        let volume = fix.volumes[0]
        let answerGate = CatalogServer.Gate(), unreadGate = CatalogServer.Gate(), readGate = CatalogServer.Gate()
        fix.server.setAfterSeriesDetailRead { answerGate.pass() }
        fix.server.setBeforeMarkResponse { ($0.action == .read ? readGate : unreadGate).pass() }
        let refresh = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        await answerGate.reached()
        fix.env.markVolume(volume, completed: false)
        await unreadGate.reached()
        fix.env.markVolume(volume, completed: true)
        let write = HeldVolumeWrite()
        fix.env.database.dbQueue.add(transactionObserver: write, extent: .databaseLifetime)
        answerGate.open()
        await write.reached()
        unreadGate.open()
        await refresh.value

        #expect(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.isFinished == true)
        readGate.open()
        await fix.env.waitForPendingProgressSyncs()
        #expect(fix.server.marks.map(\.action) == [.unread, .read])
    }

    /// The place that the server took last is newer than the mark, and the answer can already be from after it.
    @Test("A mark is not put back over a position that was sent after it")
    func aMarkIsNotPutBackOverANewerPosition() async throws {
        let work = LibraryMarksServerStub.WorkFixture(id: 1, slug: "vol-1", title: "Vol 1", volume: 1)
        // With a second volume known, the mark asks for nothing, and the answer that is held back is the only one.
        let next = LibraryMarksServerStub.WorkFixture(id: 2, slug: "vol-2", title: "Vol 2", volume: 2)
        let fix = try await makeClearTrackingFixture(works: [work, next])
        defer { fix.cleanup() }
        let volume = fix.volumes[0]
        var partRead = work
        partRead.unread = false
        partRead.place = ServerPlace(page: 50, percent: 25)
        fix.server.setSeriesWorks([partRead, next])
        let gate = CatalogServer.Gate()
        fix.server.setAfterSeriesDetailRead { gate.pass() }
        let refresh = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        await gate.reached()
        fix.env.markVolume(volume, completed: true)
        await fix.env.waitForPendingProgressSyncs()
        fix.env.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 49, totalPages: 200, isCompleted: false, updatedAt: Date()),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()
        #expect(fix.server.marks.count == 1)
        #expect(fix.server.putStatuses == [204])
        gate.open()
        await refresh.value

        let stored = try #require(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true))
        #expect(stored.serverReadState == .inProgress)
        #expect(stored.progress?.pageIndex == 49)
    }

    /// To know of the mark that cleared the volume would let the next turn go out over it, while the place that the mark
    /// took back is still shown here.
    @Test("What cleared a volume is learned only with the read state it left")
    func aClearIsNotLearnedFromAnAnswerThatIsNotReconciled() async throws {
        let fix = try await makeClearTrackingFixture()
        defer { fix.cleanup() }
        let volume = fix.volumes[0]
        let gate = CatalogServer.Gate()
        fix.server.setAfterSeriesDetailRead { gate.pass() }
        let refresh = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        await gate.reached()
        fix.env.saveProgress(
            ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: Date()),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()
        #expect(fix.server.putStatuses == [204])
        let clearID = fix.server.markUnreadOnServer(slug: "vol-1")
        gate.open()
        await refresh.value
        #expect(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.isFinished == true)
        #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == nil)

        // The next answer brings both.
        await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        #expect(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.isFinished == false)
        #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == clearID)
    }

    @Test("A list of books from before one was finished here does not take the finish back", arguments: [true, false])
    func aLibraryAnswerFromBeforeAFinishDoesNotUndoIt(byMark: Bool) async throws {
        let server = LibraryMarksServerStub()
        server.setUnfiledWorks([.init(id: 9, slug: "book-1", title: "Book 1", volume: nil)])
        let (env, source, cleanup) = try await makeEnv(server: server)
        defer { cleanup() }
        try await env.refreshSource(source)
        let book = try #require(env.series.first)
        #expect(book.itemKind == .book)
        let volumeID = try #require(book.standaloneVolumeID)
        let volume = try #require(try env.catalogStore.fetchVolume(id: volumeID, includeEPUB: true))

        let gate = CatalogServer.Gate()
        server.setAfterLibraryRead { gate.pass() }
        let refresh = RefreshUnderWay { try await env.refreshSource(source) }
        await gate.reached()
        if byMark {
            env.markVolume(volume, completed: true)
        } else {
            env.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true, updatedAt: Date()),
                sourceID: source.id,
                seriesID: volume.seriesID,
                debounceSync: false
            )
        }
        await env.waitForPendingProgressSyncs()
        #expect(server.marks.count == (byMark ? 1 : 0))
        #expect(server.putStatuses == (byMark ? [] : [204]))
        gate.open()
        try await refresh.end().get()

        #expect(try env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.isFinished == true)
        #expect(env.series.first?.unreadCount == 0)
        #expect(try env.catalogStore.fetchReadHere(volumeID: volume.id) != nil)
    }

    /// The server took the finish, but its answer was lost. Finding the place there settles the turn as an answer does,
    /// and a series answer from before it is just as old.
    @Test(
        "A finish found on the server is not taken back by an older series answer",
        arguments: [true, false]
    )
    func aFinishFoundOnTheServerCountsAsConfirmed(checkedSaves: Bool) async throws {
        let fix = try await makeClearTrackingFixture(checkedSaves: checkedSaves, works: (1...3).map {
            .init(id: Int64($0), slug: "vol-\($0)", title: "Vol \($0)", volume: Double($0))
        })
        defer { fix.cleanup() }
        let volume = fix.volumes[0]
        fix.server.resetLogs()
        let gate = CatalogServer.Gate()
        fix.server.setAfterSeriesDetailRead { gate.pass() }
        let refresh = Task {
            await fix.env.refreshSeriesDetail(series: fix.series, taiyakuLibraryID: nil, userInitiated: true)
        }
        await gate.reached()

        fix.server.setLoseNextPutResponse(true)
        fix.env.saveProgress(
            // Older than the time that the server gives a place, by which it is known without a save ID.
            ReadingProgress(
                volumeID: volume.id, editionKey: "raw", pageIndex: 199, totalPages: 200, isCompleted: true,
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            sourceID: fix.source.id,
            seriesID: volume.seriesID,
            debounceSync: false
        )
        await fix.env.waitForPendingProgressSyncs()
        #expect(fix.server.puts.count == 1)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().map(\.volumeID) == [volume.id])
        // A server without checked saves drops the save ID, and the place itself has to tell.
        let save = checkedSaves ? fix.server.positions(forSlug: "vol-1").first?.save : nil
        fix.server.setServerPosition(slug: "vol-1", slot: 199, isCompleted: true, save: save)

        _ = try await fix.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
        #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
        #expect(fix.server.puts.count == 1)
        // Counting the finish does not make the opening read the places again.
        #expect(fix.server.requests.filter { $0 == "GET /api/works/vol-1/progress" }.count == 1)
        gate.open()
        await refresh.value

        #expect(try fix.env.catalogStore.fetchVolume(id: volume.id, includeEPUB: true)?.isFinished == true)
        #expect(fix.env.continueReading.map(\.id) == [fix.volumes[1].id])
        #expect(fix.server.requests.filter { $0 == "GET /api/library/series/1" }.count == 1)
    }

    @Test("Marking a volume unread on a server without marks forgets when it was read here")
    func markingUnreadWithoutServerMarksForgetsTheDate() async throws {
        let server = LibraryMarksServerStub()
        server.setMarkStatus(404)
        let (env, source, cleanup) = try await makeEnv(server: server)
        defer { cleanup() }
        // With volume 2 finished elsewhere, a date left on volume 1 would bring up volume 3.
        let volumes = try seedThreeVolumes(in: env, source: source, finishedElsewhere: [2])
        env.markVolume(volumes[0], completed: true)
        await env.waitForPendingProgressSyncs()
        #expect(env.continueReading.map(\.id) == [volumes[2].id])

        env.markVolume(volumes[0], completed: false)
        await env.waitForPendingProgressSyncs()
        // The mark leaves a place at the start of the volume, which has a date of its own.
        try env.progressStore.deleteAllProgress(volumeID: volumes[0].id)
        #expect(try env.catalogStore.fetchContinueReading(includeEPUB: true).isEmpty)
    }

    @Test("Delayed reader open and delayed offer draw do not regress a newer own unread clear")
    func delayedResponsesDoNotRegressOwnUnreadClear() async throws {
        // (a) Delayed recordOfferDrawn carrying an older clearID and pre-mark seqFloor must not overwrite own clear.
        do {
            let fix = try await makeClearTrackingFixture()
            defer { fix.cleanup() }
            let volume = try #require(fix.volumes.first)
            let preMarkSeq = try fix.env.progressStore.maxConfirmedSaveSequence(volumeID: volume.id)
            let staleOffer = PendingPositionOffer(
                volumeID: volume.id,
                sourceID: fix.source.id,
                refusedEditionKey: "raw",
                offeredPosition: ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 2, totalPages: 200),
                offeredSaveID: "srv-old",
                answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "srv-old")],
                seqFloor: preMarkSeq,
                offeredClearedID: "c-stale-offer"
            )

            try fix.env.progressStore.applyOwnUnreadClear(volumeID: volume.id, sourceID: fix.source.id, clearID: "c-own")
            fix.env.recordOfferDrawn(staleOffer)
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == "c-own")
        }

        // (b) Delayed prepareTaiyakuReader GET returning c-stale must not overwrite a newer own unread clear.
        do {
            let fix = try await makeClearTrackingFixture()
            defer { fix.cleanup() }
            let volume = try #require(fix.volumes.first)
            _ = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c-stale-open")

            let (getRead, getReadCont) = AsyncStream<Void>.makeStream()
            let releaseGet = DispatchSemaphore(value: 0)
            fix.server.setBeforeProgressGetResponse {
                getReadCont.yield()
                _ = releaseGet.wait(timeout: .now() + 5)
            }

            let openTask = Task {
                try await fix.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions)
            }
            var iter = getRead.makeAsyncIterator()
            _ = await iter.next()

            try fix.env.progressStore.applyOwnUnreadClear(volumeID: volume.id, sourceID: fix.source.id, clearID: "c-own-midflight")
            releaseGet.signal()
            _ = try await openTask.value

            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == "c-own-midflight")
        }

        // (c) Delayed 409 (.drop) carrying c-stale-409 must not overwrite a newer clear learned mid-flight.
        do {
            let fix = try await makeClearTrackingFixture()
            defer { fix.cleanup() }
            let volume = try #require(fix.volumes.first)
            _ = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c-stale-409")

            let (putStarted, putStartedCont) = AsyncStream<Void>.makeStream()
            let releasePut = DispatchSemaphore(value: 0)
            fix.server.setBeforePutResponse {
                putStartedCont.yield()
                _ = releasePut.wait(timeout: .now() + 5)
            }

            fix.env.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 10, totalPages: 200, isCompleted: false, updatedAt: Date()),
                sourceID: fix.source.id,
                seriesID: volume.seriesID,
                debounceSync: false
            )
            var iter = putStarted.makeAsyncIterator()
            _ = await iter.next()

            try fix.env.progressStore.applyOwnUnreadClear(volumeID: volume.id, sourceID: fix.source.id, clearID: "c-own-409")
            releasePut.signal()
            await fix.env.waitForPendingProgressSyncs()

            #expect(fix.server.putStatuses == [409])
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == "c-own-409")
        }
    }

    @Test("On-screen sendSaved offer merges offeredClearedID into pending turn knewClear so closing and syncing returns 204")
    func onScreenSendSavedOfferMergesClearedID() async throws {
        // (a) Fresh offer with offeredClearedID updates pending knewClear so sending succeeds with 204 instead of 409 / Row 2 drop.
        do {
            let fix = try await makeClearTrackingFixture()
            defer { fix.cleanup() }
            let volume = try #require(fix.volumes.first)
            let serverClear = fix.server.markUnreadOnServer(slug: "vol-1", clearID: "c-server")
            fix.server.setServerPosition(slug: "vol-1", edition: "raw", slot: 2, isCompleted: false, save: "srv-1")

            let pendingSaveID = PositionSaveID.generate()
            try fix.env.progressStore.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 10, totalPages: 200, isCompleted: false, updatedAt: Date()),
                needsSync: true,
                metadata: PendingProgressSaveMetadata(
                    saveID: pendingSaveID,
                    turnKnew: [:],
                    mayHaveArrived: false,
                    anchor: nil,
                    saveSeq: 1,
                    knewClear: nil
                )
            )
            let offer = PendingPositionOffer(
                volumeID: volume.id,
                sourceID: fix.source.id,
                refusedEditionKey: "raw",
                offeredPosition: ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 2, totalPages: 200),
                offeredSaveID: "srv-1",
                answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "srv-1")],
                seqFloor: 0,
                offeredClearedID: serverClear
            )

            fix.env.recordKnownSaveAndMergeIntoPendingTurn(offer)
            let merged = try #require(try fix.env.progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: "raw"))
            #expect(merged.metadata.turnKnew == ["raw": ["srv-1"]])
            #expect(merged.metadata.knewClear == serverClear)

            await fix.env.syncPendingProgress()
            #expect(fix.server.putStatuses == [204])
            #expect(fix.server.puts.last?.body.knewClear == .id(serverClear))
            #expect(try fix.env.progressStore.fetchUnsyncedProgress().isEmpty)
            #expect(fix.server.positions(forSlug: "vol-1").first(where: { $0.edition == "raw" })?.slot == 10)
        }

        // (b) Stale offer carrying an older clearID after a newer own unread clear keeps the newer knewClear.
        do {
            let fix = try await makeClearTrackingFixture()
            defer { fix.cleanup() }
            let volume = try #require(fix.volumes.first)
            try fix.env.progressStore.saveProgress(
                ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 10, totalPages: 200, isCompleted: false, updatedAt: Date()),
                needsSync: true,
                metadata: PendingProgressSaveMetadata(
                    saveID: PositionSaveID.generate(),
                    turnKnew: [:],
                    mayHaveArrived: false,
                    anchor: nil,
                    saveSeq: 1,
                    knewClear: nil
                )
            )
            try fix.env.progressStore.applyOwnUnreadClear(volumeID: volume.id, sourceID: fix.source.id, clearID: "c-own")
            let staleOffer = PendingPositionOffer(
                volumeID: volume.id,
                sourceID: fix.source.id,
                refusedEditionKey: "raw",
                offeredPosition: ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: 2, totalPages: 200),
                offeredSaveID: "srv-old",
                answerPositions: [PositionSaveAnswerEntry(edition: "raw", saveID: "srv-old")],
                seqFloor: 0,
                offeredClearedID: "c-stale"
            )

            fix.env.recordKnownSaveAndMergeIntoPendingTurn(staleOffer)
            let merged = try #require(try fix.env.progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: "raw"))
            #expect(merged.metadata.knewClear == "c-own")
            #expect(try fix.env.progressStore.fetchKnownClear(volumeID: volume.id) == "c-own")
        }
    }
}

@Suite("Live server read/unread marks", .serialized)
@MainActor
struct LiveServerReadUnreadMarksTests {
    @Test(
        "End-to-end WorkCard.finished, SeriesCard.finished, POST /api/library/marks, and iOS reconciliation against live taiyaku serve",
        .enabled(if: ProcessInfo.processInfo.environment["TAIYAKU_LIVE_SERVER_URL"] != nil)
    )
    func testLiveServerReadUnreadMarks() async throws {
        let envVars = ProcessInfo.processInfo.environment
        let baseURL = try #require(envVars["TAIYAKU_LIVE_SERVER_URL"].flatMap(URL.init(string:)))
        let username = envVars["TAIYAKU_LIVE_SERVER_USER"] ?? "tester"
        let password = try #require(envVars["TAIYAKU_LIVE_SERVER_KEY"])
        let creds = TaiyakuCredentials.basic(username: username, password: password)

        let suiteName = "taiyaku.live.marks.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        let env = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: defaults,
            urlSession: .shared,
            progressSyncDebounceInterval: .milliseconds(1)
        )
        await env.storedPathRewrite?.value
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let source = try await env.saveSource(
            existingID: nil,
            kind: .taiyaku,
            name: "Live Marks",
            baseURL: baseURL,
            sourceCredentials: .basic(username: username, password: password)
        )
        let webClient = TaiyakuClient(baseURL: baseURL, credentials: creds, session: .shared)

        // 1. Initial catalog refresh loads the 2-volume comic series and standalone EPUB.
        try await env.refreshSource(source)
        let multiSeries = try #require(env.series.first(where: { $0.itemKind == .series && $0.volumeCount == 2 }))
        let standaloneSeries = try #require(env.series.first(where: { $0.itemKind == .book }))
        #expect(multiSeries.unreadCount == 2)
        #expect(standaloneSeries.unreadCount == 1)

        await env.refreshSeriesDetail(series: multiSeries, taiyakuLibraryID: nil, userInitiated: true)
        let initialVolumes = try env.catalogStore.fetchVolumes(seriesID: multiSeries.id, includeEPUB: true)
        #expect(initialVolumes.count == 2)
        let vol1 = initialVolumes[0]
        let vol2 = initialVolumes[1]
        let vol1ID = try #require(vol1.remoteWorkID)
        let vol2ID = try #require(vol2.remoteWorkID)
        #expect(vol1.serverReadState == .unread)
        #expect(vol2.serverReadState == .unread)

        // 2. Web marks Vol 1 Read via POST /api/library/marks -> iOS refreshSeriesDetail reconciles without synthetic progress.
        let webMarkRead = try await webClient.postLibraryMarks(action: .read, works: [vol1ID], series: [])
        #expect(webMarkRead == .applied(clearID: nil))

        await env.refreshSeriesDetail(series: multiSeries, taiyakuLibraryID: nil, userInitiated: true)
        let afterWebRead = try env.catalogStore.fetchVolumes(seriesID: multiSeries.id, includeEPUB: true)
        let vol1AfterWeb = try #require(afterWebRead.first(where: { $0.id == vol1.id }))
        let vol2AfterWeb = try #require(afterWebRead.first(where: { $0.id == vol2.id }))
        #expect(vol1AfterWeb.serverReadState == .finished)
        #expect(vol1AfterWeb.isFinished == true)
        #expect(try env.progressStore.fetchProgress(volumeID: vol1.id).isEmpty)
        #expect(SeriesVolumeSelector.unreadVolumes(in: afterWebRead).map(\.id) == [vol2.id])
        #expect(env.series.first(where: { $0.id == multiSeries.id })?.unreadCount == 1)

        // Verify raw server JSON exposes SeriesCard.finished == 1 and WorkCard.finished == true/false.
        let authHeader = "Basic \(Data("\(username):\(password)".utf8).base64EncodedString())"
        func fetchJSON(_ path: String) async throws -> Data {
            var req = URLRequest(url: baseURL.appendingPathComponent(path))
            req.setValue(authHeader, forHTTPHeaderField: "Authorization")
            let (data, resp) = try await URLSession.shared.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
            return data
        }
        let gridDTO = try JSONDecoder().decode(TaiyakuLibraryGridDTO.self, from: try await fetchJSON("api/library/series"))
        let serverSeriesCard = try #require(gridDTO.series.first(where: { $0.works == 2 }))
        #expect(serverSeriesCard.finished == 1)
        let detailDTO = try JSONDecoder().decode(
            TaiyakuSeriesDetailDTO.self,
            from: try await fetchJSON("api/library/series/\(serverSeriesCard.id)")
        )
        #expect(detailDTO.series.finished == 1)
        #expect(detailDTO.works.first(where: { Int64($0.id) == vol1ID })?.finished == true)
        #expect(detailDTO.works.first(where: { Int64($0.id) == vol2ID })?.finished == false)

        // 3. iOS marks Vol 2 Read via markVolume -> server reports finished == 2.
        env.markVolume(vol2AfterWeb, completed: true)
        await env.waitForPendingProgressSyncs()
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)
        let gridAfterVol2Read = try JSONDecoder().decode(TaiyakuLibraryGridDTO.self, from: try await fetchJSON("api/library/series"))
        #expect(gridAfterVol2Read.series.first(where: { $0.id == serverSeriesCard.id })?.finished == 2)
        #expect(env.series.first(where: { $0.id == multiSeries.id })?.unreadCount == 0)

        // 4. iOS marks Vol 1 Unread via markVolume -> server returns 204 on GET /progress and finished == 1.
        env.markVolume(vol1AfterWeb, completed: false)
        await env.waitForPendingProgressSyncs()
        #expect(try env.catalogStore.fetchPendingLibraryMarks(sourceID: source.id).isEmpty)
        let vol1Slug = TaiyakuClient.workSlug(fromVolumeID: vol1.id, sourceID: source.id)
        let vol1Positions = try await webClient.fetchPositions(work: vol1Slug)
        #expect(vol1Positions.isEmpty)
        let gridAfterVol1Unread = try JSONDecoder().decode(TaiyakuLibraryGridDTO.self, from: try await fetchJSON("api/library/series"))
        let updatedCard = try #require(gridAfterVol1Unread.series.first(where: { $0.id == serverSeriesCard.id }))
        #expect(updatedCard.finished == 1)
        #expect(updatedCard.unread == 1)
        #expect(env.series.first(where: { $0.id == multiSeries.id })?.unreadCount == 1)
        #expect(env.continueReading.isEmpty)

        // 5. Standalone EPUB: web Read -> iOS catalog refresh shows finished + unreadCount == 0 -> iOS Unread clears server.
        let standaloneVolID = try #require(standaloneSeries.standaloneVolumeID)
        let standaloneVol = try #require(try env.catalogStore.fetchVolume(id: standaloneVolID, includeEPUB: true))
        let standaloneWorkID = try #require(standaloneVol.remoteWorkID)
        #expect(try await webClient.postLibraryMarks(action: .read, works: [standaloneWorkID], series: []) == .applied(clearID: nil))

        try await env.refreshSource(source)
        let standaloneAfterRead = try #require(try env.catalogStore.fetchVolume(id: standaloneVolID, includeEPUB: true))
        #expect(standaloneAfterRead.isFinished == true)
        #expect(env.series.first(where: { $0.id == standaloneSeries.id })?.unreadCount == 0)

        env.markVolume(standaloneAfterRead, completed: false)
        await env.waitForPendingProgressSyncs()
        let standaloneSlug = TaiyakuClient.workSlug(fromVolumeID: standaloneVolID, sourceID: source.id)
        #expect(try await webClient.fetchPositions(work: standaloneSlug).isEmpty)
        #expect(env.series.first(where: { $0.id == standaloneSeries.id })?.unreadCount == 1)
    }
}

/// Holds the next write to `volumes` that is not made on the main actor, until the main actor waits as well: a send that
/// is confirmed meanwhile stops there, at a write of its own, before the held one can go on.
@MainActor
final class HeldVolumeWrite: TransactionObserver {
    private nonisolated let arrivals = AsyncStream<Void>.makeStream()
    private nonisolated let hasHeld = AppUITestBox(false)
    private nonisolated let hasChanged = AppUITestBox(false)
    private nonisolated let untilCommitted: Bool
    private nonisolated let mainThread = pthread_mach_thread_np(pthread_self())

    /// With `untilCommitted` the write is held once nothing can undo it any more, but before its caller goes on.
    init(untilCommitted: Bool = false) {
        self.untilCommitted = untilCommitted
    }

    func reached() async {
        for await _ in arrivals.stream { return }
    }

    nonisolated func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool {
        eventKind.tableName == "volumes"
    }

    nonisolated func databaseDidChange(with _: DatabaseEvent) {
        guard !Thread.isMainThread else { return }
        if untilCommitted {
            hasChanged.set(true)
        } else {
            hold()
        }
    }

    nonisolated func databaseDidCommit(_: Database) {
        if hasChanged.get() { hold() }
    }

    private nonisolated func hold() {
        guard !hasHeld.get() else { return }
        hasHeld.set(true)
        arrivals.continuation.yield()
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            let answer = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { answer.signal() }
            // Work queued for the main thread makes it ready to run, however long a busy Mac leaves it there. One that
            // sleeps all the same is held up by something else, which here is the database.
            var samplesAsleep = 0
            while ContinuousClock.now < deadline, answer.wait(timeout: .now() + .milliseconds(5)) == .timedOut {
                samplesAsleep = isMainThreadAsleep() ? samplesAsleep + 1 : 0
                if samplesAsleep == 100 { return }
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
        Issue.record("Nothing on the main actor waited for the database")
    }

    nonisolated func databaseDidRollback(_: Database) { hasChanged.set(false) }

    private nonisolated func isMainThreadAsleep() -> Bool {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(mainThread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS && info.run_state == TH_STATE_WAITING
    }
}
