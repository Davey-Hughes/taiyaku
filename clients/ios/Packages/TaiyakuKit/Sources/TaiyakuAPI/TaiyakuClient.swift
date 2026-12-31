import Foundation
import ImageIO
import ArchiveReader
import CoreModels
import OPDSClient

/// Credentials accepted by `taiyaku-serve`'s `Authorization: Basic` middleware.
///
/// API keys (`tyk_...`) are placed in the Basic password field so `auth.rs`
/// routes them straight to the fast SHA-256 key lookup without touching argon2.
public enum TaiyakuCredentials: Sendable, Hashable, Codable {
    case apiKey(String)
    case basic(username: String, password: String)

    /// Encoded `Authorization` header value (`Basic <base64>`).
    public var authorizationHeaderValue: String {
        let pair: String
        switch self {
        case .apiKey(let key):
            pair = ":\(key)"
        case .basic(let username, let password):
            pair = "\(username):\(password)"
        }
        let encoded = Data(pair.utf8).base64EncodedString()
        return "Basic \(encoded)"
    }
}

/// Errors raised by `TaiyakuClient` and `TaiyakuRemotePageProvider`.
public enum TaiyakuAPIError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL(String)
    case invalidResponse
    case unauthorized
    case httpStatus(Int, String)
    case pageOutOfBounds(index: Int, pageCount: Int)
    case unmappedPosition(edition: String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            // The address can hold a password.
            return "Invalid Taiyaku server URL."
        case .invalidResponse:
            return "Received an invalid response from the Taiyaku server."
        case .unauthorized:
            return "Authentication failed. Please check your API key or credentials."
        case .httpStatus(let code, let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Taiyaku server returned HTTP \(code)."
            }
            let snippet = trimmed.count > 200 ? String(trimmed.prefix(200)) + "…" : trimmed
            return "Taiyaku server returned HTTP \(code): \(snippet)"
        case .pageOutOfBounds(let index, let pageCount):
            return "Page index \(index) is out of bounds for \(pageCount) pages."
        case .unmappedPosition(let edition):
            return "The position in “\(edition)” could not be matched to the server’s pages."
        }
    }
}

/// Normalized snapshot returned by a fast grid-only Taiyaku catalog refresh.
public struct TaiyakuCatalogSnapshot: Sendable, Equatable {
    public let libraries: [TaiyakuLibrary]
    public let series: [Series]
    public let volumes: [Volume]
    public let editions: [Edition]
    public let librarySeries: [TaiyakuLibrarySeriesMembership]
    public let libraryVolumes: [TaiyakuLibraryVolumeMembership]
    public let prunableVolumeSeriesIDs: Set<String>
    public let clearedByVolumeID: [String: String]
    public let groups: [TaiyakuLibraryGroup]
    public let groupSeries: [TaiyakuGroupSeriesMembership]

    public init(
        libraries: [TaiyakuLibrary],
        series: [Series],
        volumes: [Volume],
        editions: [Edition],
        librarySeries: [TaiyakuLibrarySeriesMembership],
        libraryVolumes: [TaiyakuLibraryVolumeMembership],
        prunableVolumeSeriesIDs: Set<String>,
        clearedByVolumeID: [String: String] = [:],
        groups: [TaiyakuLibraryGroup] = [],
        groupSeries: [TaiyakuGroupSeriesMembership] = []
    ) {
        self.libraries = libraries
        self.series = series
        self.volumes = volumes
        self.editions = editions
        self.librarySeries = librarySeries
        self.libraryVolumes = libraryVolumes
        self.prunableVolumeSeriesIDs = prunableVolumeSeriesIDs
        self.clearedByVolumeID = clearedByVolumeID
        self.groups = groups
        self.groupSeries = groupSeries
    }
}

/// Hydrated series detail returned by `GET /api/library/series/{id}`.
public struct TaiyakuSeriesDetailHydration: Sendable, Equatable {
    public let series: Series
    public let volumes: [Volume]
    public let editions: [Edition]
    public let clearedByVolumeID: [String: String]

    public init(
        series: Series,
        volumes: [Volume],
        editions: [Edition],
        clearedByVolumeID: [String: String] = [:]
    ) {
        self.series = series
        self.volumes = volumes
        self.editions = editions
        self.clearedByVolumeID = clearedByVolumeID
    }
}

/// HTTP client for a native `taiyaku serve` instance.
public struct TaiyakuClient: Sendable {
    /// Request timeout for catalogue, work detail, progress, key, and reading-direction JSON endpoints.
    public static let defaultMetadataTimeout: TimeInterval = 12
    /// Request timeout for streamed comic pages, full-resolution strips, and filmstrip thumbnails.
    public static let defaultPageTimeout: TimeInterval = 30
    /// Per-request idle timeout for full archive / EPUB file downloads.
    public static let defaultFileTimeout: TimeInterval = 60
    /// How many of a server's libraries or groups are asked at once.
    public static let maxConcurrentScopeRequests = 6

    public let baseURL: URL
    public let credentials: TaiyakuCredentials?
    public let metadataTimeout: TimeInterval
    public let pageTimeout: TimeInterval
    private let session: URLSession?
    private let sessions: AuthenticatedSessionPool

    /// Requests go through the source's own session in `sessions`, or through `session` when there is one.
    public init(
        baseURL: URL,
        credentials: TaiyakuCredentials? = nil,
        session: URLSession? = nil,
        sessions: AuthenticatedSessionPool = .shared,
        metadataTimeout: TimeInterval = TaiyakuClient.defaultMetadataTimeout,
        pageTimeout: TimeInterval = TaiyakuClient.defaultPageTimeout
    ) {
        self.baseURL = baseURL
        self.credentials = credentials
        self.session = session
        self.sessions = sessions
        self.metadataTimeout = metadataTimeout
        self.pageTimeout = pageTimeout
    }

    /// A gate in front of the server may need its cookie back on every request, also when the server itself
    /// wants no sign-in.
    var authorization: SourceAuthorization? {
        SourceAuthorization(
            headerValue: credentials?.authorizationHeaderValue,
            sourceURL: baseURL,
            keepsCookies: true
        )
    }

    /// Builds a `URLRequest` with no stale HTTP cache and, when `url` is on this server, the
    /// configured `Authorization: Basic` header.
    public func authorizedRequest(
        for url: URL,
        method: String = "GET",
        timeoutInterval: TimeInterval? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url, authorization: authorization)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let timeoutInterval {
            request.timeoutInterval = effectiveTimeout(timeoutInterval)
        }
        return request
    }

    func metadataRequest(for url: URL, method: String = "GET") -> URLRequest {
        authorizedRequest(for: url, method: method, timeoutInterval: metadataTimeout)
    }

    private func effectiveTimeout(_ base: TimeInterval) -> TimeInterval {
        guard let sessionTimeout = session?.configuration.timeoutIntervalForRequest,
              sessionTimeout > 0
        else {
            return base
        }
        return min(base, sessionTimeout)
    }

    /// Page image URL (`/api/works/{work}/{edition}/pages/{index}` with optional `?w=`).
    public func pageURL(work: String, edition: String, index: Int, longEdge: Int? = nil) -> URL {
        let encodedWork = Self.percentEncodePathSegment(work)
        let encodedEdition = Self.percentEncodePathSegment(edition)
        let queryItems: [URLQueryItem] = longEdge.map { [URLQueryItem(name: "w", value: String($0))] } ?? []
        return buildEndpointURL(
            encodedPath: "/api/works/\(encodedWork)/\(encodedEdition)/pages/\(index)",
            queryItems: queryItems
        )
    }

    /// Filmstrip thumbnail URL (`/api/works/{work}/{edition}/pages/{index}/thumb` with optional `?w=`).
    public func thumbnailURL(work: String, edition: String, index: Int, longEdge: Int? = 320) -> URL {
        let encodedWork = Self.percentEncodePathSegment(work)
        let encodedEdition = Self.percentEncodePathSegment(edition)
        let queryItems: [URLQueryItem] = longEdge.map { [URLQueryItem(name: "w", value: String($0))] } ?? []
        return buildEndpointURL(
            encodedPath: "/api/works/\(encodedWork)/\(encodedEdition)/pages/\(index)/thumb",
            queryItems: queryItems
        )
    }

    /// Edition archive download URL (`/api/works/{work}/{edition}/download`).
    public func downloadURL(work: String, edition: String) -> URL {
        let encodedWork = Self.percentEncodePathSegment(work)
        let encodedEdition = Self.percentEncodePathSegment(edition)
        return buildEndpointURL(encodedPath: "/api/works/\(encodedWork)/\(encodedEdition)/download")
    }

    /// Book image URL (`/api/works/{work}/{edition}/book/images/{index}` with optional `?v=`).
    public func bookImageURL(
        work: String,
        edition: String,
        index: Int,
        imageVersion: String? = nil
    ) throws -> URL {
        guard index >= 0 else {
            throw TaiyakuAPIError.invalidURL("Book image index must be non-negative: \(index)")
        }
        guard URLComponents(url: baseURL, resolvingAgainstBaseURL: true) != nil else {
            throw TaiyakuAPIError.invalidURL(baseURL.absoluteString)
        }
        let encodedWork = Self.percentEncodePathSegment(work)
        let encodedEdition = Self.percentEncodePathSegment(edition)
        let queryItems: [URLQueryItem] = imageVersion
            .flatMap { $0.isEmpty ? nil : [URLQueryItem(name: "v", value: $0)] } ?? []
        return buildEndpointURL(
            encodedPath: "/api/works/\(encodedWork)/\(encodedEdition)/book/images/\(index)",
            queryItems: queryItems
        )
    }

    /// Builds a source-scoped `Volume.id` so multiple Taiyaku servers with identical slugs never collide.
    public static func volumeID(sourceID: String, slug: String) -> String {
        "\(sourceID):work:\(slug)"
    }

    /// Builds a source-scoped `Edition.id`.
    public static func editionID(sourceID: String, slug: String, key: String) -> String {
        "\(sourceID):work:\(slug):\(key)"
    }

    /// Extracts the raw work slug from a source-scoped `Volume.id`.
    public static func workSlug(fromVolumeID volumeID: String, sourceID: String? = nil) -> String {
        if let sourceID {
            let prefix = "\(sourceID):work:"
            if volumeID.hasPrefix(prefix) {
                return String(volumeID.dropFirst(prefix.count))
            }
        }
        if let range = volumeID.range(of: ":work:") {
            return String(volumeID[range.upperBound...])
        }
        return volumeID
    }

    /// Builds a source-scoped `TaiyakuLibrary.id`.
    public static func libraryID(sourceID: String, remoteID: Int) -> String {
        "\(sourceID):library:\(remoteID)"
    }

    public static func seriesID(sourceID: String, remoteID: Int) -> String {
        "\(sourceID):series:\(remoteID)"
    }

    public static func unfiledSeriesID(sourceID: String, slug: String) -> String {
        "\(sourceID):unfiled:\(slug)"
    }

    /// Extracts the numeric remote series ID from a source-scoped `Series.id` (`"\(sourceID):series:\(id)"`).
    public static func remoteSeriesID(fromSeriesID seriesID: String, sourceID: String? = nil) -> Int? {
        if let sourceID {
            let prefix = "\(sourceID):series:"
            guard seriesID.hasPrefix(prefix) else { return nil }
            return Int(seriesID.dropFirst(prefix.count))
        }
        guard let range = seriesID.range(of: ":series:", options: .backwards) else {
            return nil
        }
        return Int(seriesID[range.upperBound...])
    }

    /// Fetches `GET /api/library/status`, returning `nil` on `404`.
    public func fetchLibraryStatus() async throws -> TaiyakuLibraryStatusDTO? {
        let url = buildEndpointURL(encodedPath: "/api/library/status")
        let (data, response) = try await performRawRequest(metadataRequest(for: url))
        if response.statusCode == 404 {
            return nil
        }
        try validateSuccess(response, data: data)
        return try JSONDecoder().decode(TaiyakuLibraryStatusDTO.self, from: data)
    }

    /// Fetches `GET /api/library/series` (with optional `?library=` or `?group=`, which the server
    /// refuses together), returning `nil` on `404`.
    public func fetchLibraryGrid(libraryID: Int? = nil, groupID: Int? = nil) async throws -> TaiyakuLibraryGridDTO? {
        try await fetchGrid(path: "/api/library/series", queryItems: scopeQueryItems(libraryID: libraryID, groupID: groupID))
    }

    /// Searches server-indexed titles in the selected library or group, returning `nil` on `404`.
    public func searchLibrary(
        query: String,
        libraryID: Int? = nil,
        groupID: Int? = nil
    ) async throws -> TaiyakuLibraryGridDTO? {
        let queryItems = [URLQueryItem(name: "q", value: query)]
            + scopeQueryItems(libraryID: libraryID, groupID: groupID)
        return try await fetchGrid(path: "/api/library/search", queryItems: queryItems)
    }

    private func scopeQueryItems(libraryID: Int?, groupID: Int?) -> [URLQueryItem] {
        var queryItems: [URLQueryItem] = []
        if let libraryID {
            queryItems.append(URLQueryItem(name: "library", value: String(libraryID)))
        }
        if let groupID {
            queryItems.append(URLQueryItem(name: "group", value: String(groupID)))
        }
        return queryItems
    }

    private func fetchGrid(path: String, queryItems: [URLQueryItem]) async throws -> TaiyakuLibraryGridDTO? {
        let url = buildEndpointURL(encodedPath: path, queryItems: queryItems)
        let (data, response) = try await performRawRequest(metadataRequest(for: url))
        if response.statusCode == 404 {
            return nil
        }
        try validateSuccess(response, data: data)
        return try JSONDecoder().decode(TaiyakuLibraryGridDTO.self, from: data)
    }

    /// Fetches `GET /api/library/series/\(id)` (with optional `?library=\(libraryID)`), returning `nil` on a
    /// `404` from the source's own server.
    public func fetchSeriesDetail(id: Int, libraryID: Int? = nil) async throws -> TaiyakuSeriesDetailDTO? {
        let queryItems = libraryID.map { [URLQueryItem(name: "library", value: String($0))] } ?? []
        let url = buildEndpointURL(encodedPath: "/api/library/series/\(id)", queryItems: queryItems)
        let (data, response) = try await performRawRequest(metadataRequest(for: url))
        // A `nil` answer takes a library's claim on the series away, so only the source's own server
        // can give it.
        if response.statusCode == 404, cameFromOwnServer(response) != false {
            return nil
        }
        try validateSuccess(response, data: data)
        return try JSONDecoder().decode(TaiyakuSeriesDetailDTO.self, from: data)
    }

    /// Fetches the works to go on with from `GET /api/library/home`, returning `nil` for a server that gives no list to go
    /// by: a `404` of its own, no card with a date, or no card at all.
    ///
    /// Every card is returned, because a list tells by its length whether it was cut off.
    public func fetchContinueList(sourceID: String) async throws -> [ServerContinueCard]? {
        let url = buildEndpointURL(encodedPath: "/api/library/home")
        let (data, response) = try await performRawRequest(metadataRequest(for: url))
        // A `nil` answer takes the stored list away, so only the source's own server can give it.
        if response.statusCode == 404, cameFromOwnServer(response) != false {
            return nil
        }
        try validateSuccess(response, data: data)
        let cards = try JSONDecoder().decode(TaiyakuHomeListsDTO.self, from: data).continuing
        let dates = cards.map { $0.continuedAt.flatMap(Self.parseServerDate) }
        guard dates.contains(where: { $0 != nil }) else { return nil }
        return zip(cards, dates).map { card, date in
            ServerContinueCard(
                volumeID: Self.volumeID(sourceID: sourceID, slug: card.slug),
                seriesID: card.seriesID.map { Self.seriesID(sourceID: sourceID, remoteID: $0) },
                date: date ?? .distantPast,
                isUpNext: card.unread,
                place: card.place
            )
        }
    }

    /// Fetches a fast grid-only catalog snapshot using `GET /api/library/status` and
    /// `GET /api/library/series` (+ per-library `?library=N` and per-group `?group=N` grids,
    /// bounded to 6 concurrent requests) without eager `/api/library/series/{id}` fan-out. Falls back to `GET /api/works`
    /// when `/api/library/series` returns `404`.
    public func fetchCatalogSnapshot(sourceID: String) async throws -> TaiyakuCatalogSnapshot {
        async let statusTask = fetchLibraryStatus()
        async let globalGridTask = fetchLibraryGrid(libraryID: nil)
        let (status, globalGrid) = try await (statusTask, globalGridTask)

        if let globalGrid {
            return try await buildCatalogSnapshot(
                globalGrid: globalGrid,
                status: status,
                sourceID: sourceID
            )
        }
        let workSummaries = try await fetchWorkSummaries()
        return buildCatalogSnapshotFromWorkSummaries(workSummaries, sourceID: sourceID)
    }

    /// On-demand hydration for a single series (`GET /api/library/series/\(remoteSeriesID)` with optional `?library=`).
    public func fetchSeriesVolumes(
        sourceID: String,
        remoteSeriesID: Int,
        libraryRemoteID: Int? = nil
    ) async throws -> TaiyakuSeriesDetailHydration? {
        guard let detail = try await fetchSeriesDetail(id: remoteSeriesID, libraryID: libraryRemoteID) else {
            return nil
        }
        let seriesID = Self.seriesID(sourceID: sourceID, remoteID: detail.series.id)
        var volumes: [Volume] = []
        var editions: [Edition] = []
        var clearedByVolumeID: [String: String] = [:]
        var seenSlugs: Set<String> = []
        for workCard in detail.works {
            guard seenSlugs.insert(workCard.slug).inserted else { continue }
            let (volume, workEditions) = buildVolume(
                from: workCard,
                sourceID: sourceID,
                seriesID: seriesID
            )
            volumes.append(volume)
            editions.append(contentsOf: workEditions)
            if let cleared = workCard.cleared, PositionSaveID.isValid(cleared) {
                clearedByVolumeID[volume.id] = cleared
            }
        }
        let coverURL = resolveRelativeURL(detail.series.cover)
            ?? volumes.compactMap(\.coverURL).first
        let series = Series(
            id: seriesID,
            sourceID: sourceID,
            title: detail.series.title,
            coverURL: coverURL,
            volumeCount: detail.series.works,
            unreadCount: Self.unfinishedCount(for: detail.series),
            updatedAt: Date(),
            itemKind: .series,
            editionCount: max(1, detail.series.editions),
            standaloneVolumeID: nil,
            author: normalizedAuthor(detail.series.author),
            addedOrder: detail.series.added,
            finishedCount: detail.series.finished
        )
        return TaiyakuSeriesDetailHydration(
            series: series,
            volumes: volumes,
            editions: editions,
            clearedByVolumeID: clearedByVolumeID
        )
    }

    /// Fetches the server catalog via the fast grid-only `fetchCatalogSnapshot(sourceID:)`.
    public func fetchCatalog(
        sourceID: String
    ) async throws -> (series: [Series], volumes: [Volume], editions: [Edition]) {
        let snapshot = try await fetchCatalogSnapshot(sourceID: sourceID)
        return (series: snapshot.series, volumes: snapshot.volumes, editions: snapshot.editions)
    }

    /// Fetches full sidecar metadata for a single work (`GET /api/works/{slug}`).
    public func fetchWorkDetail(slug: String) async throws -> TaiyakuWorkDetail {
        let encodedSlug = Self.percentEncodePathSegment(slug)
        let url = buildEndpointURL(encodedPath: "/api/works/\(encodedSlug)")
        let (data, _) = try await performDataRequest(metadataRequest(for: url))
        return try JSONDecoder().decode(TaiyakuWorkDetail.self, from: data)
    }

    /// Fetches per-edition server positions and any active clear id (`GET /api/works/{work}/progress`).
    public func fetchProgressState(work: String) async throws -> TaiyakuProgressState {
        let encodedWork = Self.percentEncodePathSegment(work)
        let url = buildEndpointURL(encodedPath: "/api/works/\(encodedWork)/progress")
        let request = metadataRequest(for: url)
        let (data, httpResponse) = try await performRawRequest(request)

        if httpResponse.statusCode == 204 {
            return TaiyakuProgressState(positions: [], cleared: nil)
        }
        try validateSuccess(httpResponse, data: data)
        if data.isEmpty {
            return TaiyakuProgressState(positions: [], cleared: nil)
        }

        let decoded = try JSONDecoder().decode(TaiyakuProgressResponseDTO.self, from: data)
        // A position without a readable time could be the newest, so its age must not be guessed.
        guard decoded.positions.allSatisfy({ Self.parseServerDate($0.updated) != nil }) else {
            throw TaiyakuAPIError.invalidResponse
        }
        if let cleared = decoded.cleared, !PositionSaveID.isValid(cleared) {
            throw TaiyakuAPIError.invalidResponse
        }
        return TaiyakuProgressState(positions: decoded.positions, cleared: decoded.cleared)
    }

    /// Fetches raw per-edition server positions (`GET /api/works/{work}/progress`).
    public func fetchPositions(work: String) async throws -> [TaiyakuPositionDTO] {
        try await fetchProgressState(work: work).positions
    }

    /// Converts a server `TaiyakuPositionDTO` into a local `ReadingProgress`, mapping server
    /// spread-slot indices to 0-based page indices when `detail` is supplied. For book editions,
    /// populates `bookLocator` from the 0-based text block slot out of `totalPages`.
    public static func readingProgress(
        from position: TaiyakuPositionDTO,
        detail: TaiyakuWorkDetail?,
        volumeID: String
    ) -> ReadingProgress {
        let sidecarEdition = detail?.editions[position.edition]
        let pageIndex: Int
        let totalPages: Int
        let bookLocator: BookLocator?
        if let sidecarEdition, let reading = detail?.work.reading {
            pageIndex = sidecarEdition.pageIndex(forSlot: position.slot, reading: reading)
            totalPages = sidecarEdition.totalPages
            if sidecarEdition.isBook {
                let rawBookProgress: Double
                if totalPages > 1 {
                    rawBookProgress = Double(position.slot) / Double(totalPages - 1)
                } else {
                    rawBookProgress = position.slot > 0 ? 1.0 : 0.0
                }
                let clampedBookProgress = min(max(rawBookProgress, 0.0), 1.0)
                let clampedSlot = totalPages > 0
                    ? min(max(position.slot, 0), totalPages - 1)
                    : max(0, position.slot)
                bookLocator = BookLocator(
                    chapterIndex: 0,
                    chapterProgress: 0,
                    bookProgress: clampedBookProgress,
                    blockIndex: clampedSlot
                )
            } else {
                bookLocator = nil
            }
        } else {
            pageIndex = position.slot
            totalPages = 0
            bookLocator = nil
        }
        return ReadingProgress(
            volumeID: volumeID,
            editionKey: position.edition,
            pageIndex: pageIndex,
            totalPages: totalPages,
            isCompleted: position.end != nil,
            updatedAt: parseServerDate(position.updated) ?? Date.distantPast,
            bookLocator: bookLocator
        )
    }

    /// Fetches per-edition reading progress (`GET /api/works/{work}/progress`).
    /// When `detail` is supplied, converts server spread-slot indices to 0-based page indices.
    public func fetchProgress(
        work: String,
        detail: TaiyakuWorkDetail? = nil,
        volumeID: String? = nil
    ) async throws -> [ReadingProgress] {
        let positions = try await fetchPositions(work: work)
        let resolvedVolumeID = volumeID ?? work
        return positions.map { position in
            Self.readingProgress(from: position, detail: detail, volumeID: resolvedVolumeID)
        }
    }

    /// Saves a reading position (`PUT /api/works/{work}/progress`).
    ///
    /// Only `204 No Content` counts as saved and `409 Conflict` returns the server's current
    /// positions. A sign-in proxy can redirect the PUT to a login page that answers 200, and
    /// treating that as success would drop the position.
    @discardableResult
    public func putProgress(
        work: String,
        edition: String,
        slot: Int,
        at: TaiyakuMemberPageDTO? = nil,
        end: TaiyakuEndObservationDTO? = nil,
        save: String? = nil,
        knew: PositionSaveKnewMap? = nil,
        knewClear: KnewClearWire = .absent
    ) async throws -> TaiyakuPutProgressResult {
        let encodedWork = Self.percentEncodePathSegment(work)
        let url = buildEndpointURL(encodedPath: "/api/works/\(encodedWork)/progress")
        var request = metadataRequest(for: url, method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            TaiyakuPutProgressRequestDTO(
                edition: edition,
                slot: slot,
                at: at,
                end: end,
                save: save,
                knew: knew,
                knewClear: knewClear
            )
        )
        let (data, response) = try await performRawRequest(request)
        if response.statusCode == 204 {
            return .saved
        }
        if response.statusCode == 409 {
            let decoded: TaiyakuProgressResponseDTO
            do {
                decoded = try JSONDecoder().decode(TaiyakuProgressResponseDTO.self, from: data)
            } catch {
                throw TaiyakuAPIError.invalidResponse
            }
            // A position without a readable time could be the newest, so its age must not be guessed.
            guard decoded.positions.allSatisfy({ Self.parseServerDate($0.updated) != nil }) else {
                throw TaiyakuAPIError.invalidResponse
            }
            if let cleared = decoded.cleared, !PositionSaveID.isValid(cleared) {
                throw TaiyakuAPIError.invalidResponse
            }
            return .conflict(TaiyakuProgressState(positions: decoded.positions, cleared: decoded.cleared))
        }
        try validateSuccess(response, data: data)
        throw TaiyakuAPIError.invalidResponse
    }

    /// Converts a 0-based `pageIndex` (and completion status) into a server slot payload using
    /// `detail`, then sends `PUT /api/works/{work}/progress`.
    ///
    /// Throws `TaiyakuAPIError.unmappedPosition` without sending when `detail` is missing or does not
    /// cover `edition`: a bare page number loses the completion and is too low after a joined spread.
    @discardableResult
    public func putProgress(
        work: String,
        edition: String,
        pageIndex: Int,
        isCompleted: Bool,
        detail: TaiyakuWorkDetail?,
        bookProgress: Double? = nil,
        anchorOverride: TaiyakuMemberPageDTO? = nil,
        save: String? = nil,
        knew: PositionSaveKnewMap? = nil,
        knewClear: KnewClearWire = .absent
    ) async throws -> TaiyakuPutProgressResult {
        guard let payload = detail?.progressPayload(
            editionKey: edition,
            pageIndex: pageIndex,
            isCompleted: isCompleted,
            bookProgress: bookProgress,
            anchorOverride: anchorOverride,
            save: save,
            knew: knew,
            knewClear: knewClear
        ) else {
            throw TaiyakuAPIError.unmappedPosition(edition: edition)
        }
        return try await putProgress(
            work: work,
            edition: payload.edition,
            slot: payload.slot,
            at: payload.at,
            end: payload.end,
            save: payload.save,
            knew: payload.knew,
            knewClear: payload.knewClear
        )
    }

    /// Saves a `ReadingProgress` value (including `bookLocator?.bookProgress` for book editions)
    /// via `PUT /api/works/{work}/progress`.
    @discardableResult
    public func putProgress(
        work: String,
        progress: ReadingProgress,
        detail: TaiyakuWorkDetail?,
        anchorOverride: TaiyakuMemberPageDTO? = nil,
        save: String? = nil,
        knew: PositionSaveKnewMap? = nil,
        knewClear: KnewClearWire = .absent
    ) async throws -> TaiyakuPutProgressResult {
        try await putProgress(
            work: work,
            edition: progress.editionKey,
            pageIndex: progress.pageIndex,
            isCompleted: progress.isCompleted,
            detail: detail,
            bookProgress: progress.bookLocator?.bookProgress,
            anchorOverride: anchorOverride,
            save: save,
            knew: knew,
            knewClear: knewClear
        )
    }

    /// Fetches raw page image bytes from `/api/works/{work}/{edition}/pages/{index}`.
    public func fetchPageData(
        work: String,
        edition: String,
        index: Int,
        longEdge: Int? = nil
    ) async throws -> Data {
        let url = pageURL(work: work, edition: edition, index: index, longEdge: longEdge)
        let (data, _) = try await performDataRequest(
            authorizedRequest(for: url, timeoutInterval: pageTimeout)
        )
        return data
    }

    /// Fetches a small filmstrip thumbnail from `/api/works/{work}/{edition}/pages/{index}/thumb`.
    public func fetchThumbnailData(
        work: String,
        edition: String,
        index: Int,
        longEdge: Int? = 320
    ) async throws -> Data {
        let url = thumbnailURL(work: work, edition: edition, index: index, longEdge: longEdge)
        let (data, _) = try await performDataRequest(
            authorizedRequest(for: url, timeoutInterval: pageTimeout)
        )
        return data
    }

    /// Fetches the structured book document (`GET /api/works/{work}/book`).
    ///
    /// Rejects cross-origin redirects so a login redirect or foreign 403/404 cannot masquerade
    /// as an unsupported endpoint or leak credentials.
    public func fetchBook(
        work: String,
        etag: String? = nil
    ) async throws -> TaiyakuBookFetchResult {
        let encodedWork = Self.percentEncodePathSegment(work)
        let url = buildEndpointURL(encodedPath: "/api/works/\(encodedWork)/book")
        var request = metadataRequest(for: url, method: "GET")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await performRawRequest(request, rejectForeignRedirect: true)
        guard cameFromOwnServer(response) != false else {
            throw TaiyakuAPIError.invalidResponse
        }
        switch response.statusCode {
        case 200:
            let document = try JSONDecoder().decode(TaiyakuBookDocument.self, from: data)
            let responseETag = response.value(forHTTPHeaderField: "ETag")
            return .document(document, rawJSON: data, etag: responseETag)
        case 304:
            return .notModified(etag: response.value(forHTTPHeaderField: "ETag") ?? etag)
        case 401:
            throw TaiyakuAPIError.unauthorized
        case 403:
            return .unavailable(.streamingNotAllowed)
        case 404:
            return .unavailable(.endpointUnsupported)
        default:
            try validateSuccess(response, data: data)
            throw TaiyakuAPIError.invalidResponse
        }
    }

    /// Fetches an embedded book image (`GET /api/works/{work}/{edition}/book/images/{index}`).
    public func fetchBookImageData(
        work: String,
        edition: String,
        index: Int,
        imageVersion: String? = nil,
        etag: String? = nil
    ) async throws -> TaiyakuBookImageFetchResult {
        let url = try bookImageURL(
            work: work,
            edition: edition,
            index: index,
            imageVersion: imageVersion
        )
        var request = authorizedRequest(for: url, timeoutInterval: pageTimeout)
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let (data, response) = try await performRawRequest(request, rejectForeignRedirect: true)
        guard cameFromOwnServer(response) != false else {
            throw TaiyakuAPIError.invalidResponse
        }
        switch response.statusCode {
        case 200:
            let mimeType = response
                .value(forHTTPHeaderField: "Content-Type")?
                .split(separator: ";", maxSplits: 1)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedMIME = (mimeType?.isEmpty == false) ? mimeType : nil
            return .image(
                data: data,
                mimeType: normalizedMIME,
                etag: response.value(forHTTPHeaderField: "ETag")
            )
        case 304:
            return .notModified(etag: response.value(forHTTPHeaderField: "ETag") ?? etag)
        default:
            try validateSuccess(response, data: data)
            throw TaiyakuAPIError.invalidResponse
        }
    }

    /// Mints a new API key (`POST /api/keys`) using the client's configured credentials.
    public func mintAPIKey(name: String) async throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw TaiyakuAPIError.httpStatus(400, "Key name cannot be empty")
        }
        let url = buildEndpointURL(encodedPath: "/api/keys")
        var request = metadataRequest(for: url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(CreateAPIKeyRequest(name: trimmedName))
        let (data, _) = try await performDataRequest(request)
        let response = try JSONDecoder().decode(CreateAPIKeyResponse.self, from: data)
        let secret = response.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard secret.hasPrefix("tyk_"),
              secret.count > 4,
              secret.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            throw TaiyakuAPIError.invalidResponse
        }
        return secret
    }

    /// Marks works or series read/unread on the server (`POST /api/library/marks`).
    ///
    /// Only `204 No Content` counts as applied so a reverse proxy returning a `200 OK`
    /// sign-in page cannot drop a queued mark.
    public func postLibraryMarks(
        action: LibraryMarkAction,
        works: [Int64],
        series: [Int64] = []
    ) async throws -> TaiyakuPostLibraryMarksResult {
        let url = buildEndpointURL(encodedPath: "/api/library/marks")
        var request = metadataRequest(for: url, method: "POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            TaiyakuLibraryMarksRequestDTO(action: action, works: works, series: series)
        )
        let (data, response) = try await performRawRequest(request)
        switch response.statusCode {
        case 204:
            let rawClear = response.value(forHTTPHeaderField: "Taiyaku-Clear")?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let clearID = rawClear.flatMap { PositionSaveID.isValid($0) ? $0 : nil }
            return .applied(clearID: clearID)
        case 404:
            return .notSupported
        case 409:
            return .conflict(String(data: data, encoding: .utf8) ?? "")
        case 400:
            return .invalid(String(data: data, encoding: .utf8) ?? "")
        default:
            try validateSuccess(response, data: data)
            throw TaiyakuAPIError.invalidResponse
        }
    }

    // MARK: - Private Helpers

    private static func unfinishedCount(for card: TaiyakuSeriesCardDTO) -> Int {
        card.finished.map { max(0, card.works - $0) } ?? card.unread
    }

    private static func unfinishedCount(for workCard: TaiyakuWorkCardDTO) -> Int {
        workCard.finished.map { $0 ? 0 : 1 } ?? (workCard.unread ? 1 : 0)
    }

    private static func serverReadState(for workCard: TaiyakuWorkCardDTO) -> ServerReadState? {
        if workCard.finished == true {
            return .finished
        }
        if workCard.unread {
            return .unread
        }
        if workCard.finished == false {
            return .inProgress
        }
        return nil
    }

    private struct CreateAPIKeyRequest: Encodable {
        let name: String
    }

    private struct CreateAPIKeyResponse: Decodable {
        let secret: String
    }

    private func fetchWorkSummaries() async throws -> [TaiyakuWorkSummaryDTO] {
        let url = buildEndpointURL(encodedPath: "/api/works")
        let (data, _) = try await performDataRequest(metadataRequest(for: url))
        return try JSONDecoder().decode([TaiyakuWorkSummaryDTO].self, from: data)
    }

    /// Fetches the grid of each of `groups`, with the series they list and each group's own
    /// cover and counts for them. A group whose grid answers `404` has none.
    public func fetchGroupSeries(
        sourceID: String,
        groups: [TaiyakuLibraryGroup]
    ) async throws -> (series: [Series], memberships: [TaiyakuGroupSeriesMembership]) {
        let grids = try await fetchGrids(groups.map { .group($0.remoteID) })
        var rows = GridRows(sourceID: sourceID)
        let memberships = groupMemberships(of: groups, in: grids, rows: &rows)
        return (rows.series, memberships)
    }

    private enum GridScope: Hashable, Sendable {
        case library(Int)
        case group(Int)
    }

    /// The grid of each scope, at most `maxConcurrentScopeRequests` at once. A scope answering `404`
    /// is left out.
    private func fetchGrids(_ scopes: [GridScope]) async throws -> [GridScope: TaiyakuLibraryGridDTO] {
        return try await withThrowingTaskGroup(of: (GridScope, TaiyakuLibraryGridDTO?).self) { tasks in
            var waiting = scopes.makeIterator()
            func startNext() {
                guard let scope = waiting.next() else { return }
                tasks.addTask {
                    switch scope {
                    case .library(let id):
                        (scope, try await self.fetchLibraryGrid(libraryID: id))
                    case .group(let id):
                        (scope, try await self.fetchLibraryGrid(groupID: id))
                    }
                }
            }
            for _ in 0..<Self.maxConcurrentScopeRequests {
                startNext()
            }
            var grids: [GridScope: TaiyakuLibraryGridDTO] = [:]
            while let (scope, grid) = try await tasks.next() {
                grids[scope] = grid
                startNext()
            }
            return grids
        }
    }

    /// The catalog rows gathered from several grids, each series and book once.
    private struct GridRows {
        let sourceID: String
        let syncTimestamp = Date()
        var series: [Series] = []
        var seenSeriesIDs: Set<String> = []
        var volumes: [Volume] = []
        var editions: [Edition] = []
        var seenSlugs: Set<String> = []
        var prunableVolumeSeriesIDs: Set<String> = []
        var clearedByVolumeID: [String: String] = [:]
    }

    /// A series as one grid lists it, with that grid's cover and counts.
    private struct GridListing {
        let seriesID: String
        /// Set for a book outside a series.
        var volumeID: String? = nil
        let coverURL: URL?
        let volumeCount: Int
        let editionCount: Int
        let unreadCount: Int
        let author: String?
        let addedOrder: Int?
        let finishedCount: Int?
    }

    /// Adds what `grid` lists to `rows`, and returns its listings in order.
    private func add(_ grid: TaiyakuLibraryGridDTO, to rows: inout GridRows) -> [GridListing] {
        let sourceID = rows.sourceID
        var listings: [GridListing] = []
        var listedSeriesIDs: Set<String> = []

        for card in grid.series {
            let seriesID = Self.seriesID(sourceID: sourceID, remoteID: card.id)
            let coverURL = resolveRelativeURL(card.cover)
            let author = normalizedAuthor(card.author)
            if rows.seenSeriesIDs.insert(seriesID).inserted {
                rows.series.append(
                    Series(
                        id: seriesID,
                        sourceID: sourceID,
                        title: card.title,
                        coverURL: coverURL,
                        volumeCount: card.works,
                        unreadCount: Self.unfinishedCount(for: card),
                        updatedAt: rows.syncTimestamp,
                        itemKind: .series,
                        editionCount: max(1, card.editions),
                        standaloneVolumeID: nil,
                        author: author,
                        addedOrder: card.added,
                        finishedCount: card.finished
                    )
                )
            }
            if listedSeriesIDs.insert(seriesID).inserted {
                listings.append(
                    GridListing(
                        seriesID: seriesID,
                        coverURL: coverURL,
                        volumeCount: card.works,
                        editionCount: max(1, card.editions),
                        unreadCount: Self.unfinishedCount(for: card),
                        author: author,
                        addedOrder: card.added,
                        finishedCount: card.finished
                    )
                )
            }
        }

        for workCard in grid.unfiled {
            let seriesID = Self.unfiledSeriesID(sourceID: sourceID, slug: workCard.slug)
            let volumeID = Self.volumeID(sourceID: sourceID, slug: workCard.slug)
            if let cleared = workCard.cleared, PositionSaveID.isValid(cleared), rows.clearedByVolumeID[volumeID] == nil {
                rows.clearedByVolumeID[volumeID] = cleared
            }
            let coverURL: URL?
            let author: String?
            if rows.seenSlugs.insert(workCard.slug).inserted {
                let (volume, editions) = buildVolume(
                    from: workCard,
                    sourceID: sourceID,
                    seriesID: seriesID
                )
                coverURL = volume.coverURL
                author = volume.author
                if rows.seenSeriesIDs.insert(seriesID).inserted {
                    rows.series.append(
                        Series(
                            id: seriesID,
                            sourceID: sourceID,
                            title: workCard.title,
                            coverURL: volume.coverURL,
                            volumeCount: 1,
                            unreadCount: Self.unfinishedCount(for: workCard),
                            updatedAt: rows.syncTimestamp,
                            itemKind: .book,
                            editionCount: max(1, workCard.editions.count),
                            standaloneVolumeID: volume.id,
                            author: volume.author,
                            addedOrder: workCard.id,
                            finishedCount: workCard.finished.map { $0 ? 1 : 0 }
                        )
                    )
                }
                rows.prunableVolumeSeriesIDs.insert(seriesID)
                rows.volumes.append(volume)
                rows.editions.append(contentsOf: editions)
            } else {
                let preferredCover = workCard.editions.first(where: { $0.key == workCard.opens })?.cover
                    ?? workCard.editions.compactMap(\.cover).first
                coverURL = resolveRelativeURL(preferredCover)
                author = preferredAuthor(for: workCard)
            }
            if listedSeriesIDs.insert(seriesID).inserted {
                listings.append(
                    GridListing(
                        seriesID: seriesID,
                        volumeID: volumeID,
                        coverURL: coverURL,
                        volumeCount: 1,
                        editionCount: max(1, workCard.editions.count),
                        unreadCount: Self.unfinishedCount(for: workCard),
                        author: author,
                        addedOrder: workCard.id,
                        finishedCount: workCard.finished.map { $0 ? 1 : 0 }
                    )
                )
            }
        }
        return listings
    }

    private func groupMemberships(
        of groups: [TaiyakuLibraryGroup],
        in grids: [GridScope: TaiyakuLibraryGridDTO],
        rows: inout GridRows
    ) -> [TaiyakuGroupSeriesMembership] {
        var memberships: [TaiyakuGroupSeriesMembership] = []
        for group in groups {
            guard let grid = grids[.group(group.remoteID)] else { continue }
            for (sortOrder, listing) in add(grid, to: &rows).enumerated() {
                memberships.append(
                    TaiyakuGroupSeriesMembership(
                        groupID: group.id,
                        seriesID: listing.seriesID,
                        sourceID: rows.sourceID,
                        coverURL: listing.coverURL,
                        volumeCount: listing.volumeCount,
                        editionCount: listing.editionCount,
                        unreadCount: listing.unreadCount,
                        sortOrder: sortOrder,
                        author: listing.author,
                        addedOrder: listing.addedOrder,
                        finishedCount: listing.finishedCount
                    )
                )
            }
        }
        return memberships
    }

    private func buildCatalogSnapshot(
        globalGrid: TaiyakuLibraryGridDTO,
        status: TaiyakuLibraryStatusDTO?,
        sourceID: String
    ) async throws -> TaiyakuCatalogSnapshot {
        let libraryEntries = status?.libraries ?? []
        let arrangement = status?.arrangement.map {
            LibraryArrangementRows(items: $0, sourceID: sourceID, knownLibraries: Set(libraryEntries.map(\.id)))
        }
        let libraries: [TaiyakuLibrary] = libraryEntries.enumerated().map { index, entry in
            let place = arrangement?.places[entry.id]
            return TaiyakuLibrary(
                id: Self.libraryID(sourceID: sourceID, remoteID: entry.id),
                sourceID: sourceID,
                remoteID: entry.id,
                name: entry.name,
                scanned: entry.scanned,
                // A library the arrangement does not place goes after those it does.
                sortOrder: place?.sortOrder ?? (arrangement?.places.count ?? 0) + index,
                groupID: place?.groupID
            )
        }
        let groups = arrangement?.groups ?? []
        // A group with no listed library has nothing to ask for.
        let filledGroups = groups.filter { group in libraries.contains { $0.groupID == group.id } }

        let grids = try await fetchGrids(
            libraryEntries.map { .library($0.id) } + filledGroups.map { .group($0.remoteID) }
        )

        var rows = GridRows(sourceID: sourceID)
        _ = add(globalGrid, to: &rows)

        var librarySeries: [TaiyakuLibrarySeriesMembership] = []
        var libraryVolumes: [TaiyakuLibraryVolumeMembership] = []
        for library in libraries {
            guard let grid = grids[.library(library.remoteID)] else { continue }
            for (sortOrder, listing) in add(grid, to: &rows).enumerated() {
                librarySeries.append(
                    TaiyakuLibrarySeriesMembership(
                        libraryID: library.id,
                        seriesID: listing.seriesID,
                        sourceID: sourceID,
                        coverURL: listing.coverURL,
                        volumeCount: listing.volumeCount,
                        editionCount: listing.editionCount,
                        unreadCount: listing.unreadCount,
                        sortOrder: sortOrder,
                        author: listing.author,
                        addedOrder: listing.addedOrder,
                        finishedCount: listing.finishedCount
                    )
                )
                if let volumeID = listing.volumeID {
                    libraryVolumes.append(
                        TaiyakuLibraryVolumeMembership(
                            libraryID: library.id,
                            volumeID: volumeID,
                            sourceID: sourceID,
                            authorProjection: .init(listing.author)
                        )
                    )
                }
            }
        }
        let groupSeries = groupMemberships(of: filledGroups, in: grids, rows: &rows)

        return TaiyakuCatalogSnapshot(
            libraries: libraries,
            series: rows.series,
            volumes: rows.volumes,
            editions: rows.editions,
            librarySeries: librarySeries,
            libraryVolumes: libraryVolumes,
            prunableVolumeSeriesIDs: rows.prunableVolumeSeriesIDs,
            clearedByVolumeID: rows.clearedByVolumeID,
            groups: groups,
            groupSeries: groupSeries
        )
    }

    private func buildVolume(
        from workCard: TaiyakuWorkCardDTO,
        sourceID: String,
        seriesID: String
    ) -> (Volume, [Edition]) {
        let volumeID = Self.volumeID(sourceID: sourceID, slug: workCard.slug)
        let editions = buildEditions(
            sourceID: sourceID,
            slug: workCard.slug,
            volumeID: volumeID,
            editionKeys: workCard.editions.map(\.key),
            workIsBook: false,
            workCard: workCard
        )
        let mediaKind = resolveVolumeMediaKind(workIsBook: false, editions: editions)
        let preferredCover = workCard.editions.first(where: { $0.key == workCard.opens })?.cover
            ?? workCard.editions.compactMap(\.cover).first
        let volume = Volume(
            id: volumeID,
            sourceID: sourceID,
            seriesID: seriesID,
            title: workCard.title,
            volumeNumber: workCard.volume,
            volumeEnd: workCard.volumeEnd,
            coverURL: resolveRelativeURL(preferredCover),
            mediaKind: mediaKind,
            editions: editions,
            author: preferredAuthor(for: workCard),
            remoteWorkID: Int64(workCard.id),
            serverReadState: Self.serverReadState(for: workCard),
            serverPlace: workCard.place
        )
        return (volume, editions)
    }

    private func normalizedAuthor(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    private func preferredAuthor(for workCard: TaiyakuWorkCardDTO) -> String? {
        if let opensEdition = workCard.editions.first(where: { $0.key == workCard.opens }),
           let opensAuthor = normalizedAuthor(opensEdition.author)
        {
            return opensAuthor
        }
        if let editionAuthor = workCard.editions.lazy.compactMap({ normalizedAuthor($0.author) }).first {
            return editionAuthor
        }
        return normalizedAuthor(workCard.author)
    }

    private func buildCatalogSnapshotFromWorkSummaries(
        _ workSummaries: [TaiyakuWorkSummaryDTO],
        sourceID: String
    ) -> TaiyakuCatalogSnapshot {
        let syncTimestamp = Date()
        var seriesList: [Series] = []
        var seriesIDByExactTitle: [String: String] = [:]
        var seriesIDByLowerTitle: [String: String] = [:]
        var seriesIndexByID: [String: Int] = [:]
        var synthesizedSeriesIDs: Set<String> = []
        var volumes: [Volume] = []
        var allEditions: [Edition] = []
        var seenSlugs: Set<String> = []

        for summary in workSummaries {
            guard seenSlugs.insert(summary.slug).inserted else { continue }
            let coverURL = resolveRelativeURL(summary.cover)
            let volumeID = Self.volumeID(sourceID: sourceID, slug: summary.slug)
            let editionCount = max(1, summary.editions.count)
            let seriesID = resolveOrSynthesizeSeriesID(
                sourceID: sourceID,
                seriesName: summary.series,
                fallbackSlug: summary.slug,
                fallbackTitle: summary.title,
                fallbackCoverURL: coverURL,
                editionCount: editionCount,
                standaloneVolumeID: volumeID,
                // The works list carries no read state, and a volume not known to be finished counts as unread.
                unread: true,
                syncTimestamp: syncTimestamp,
                seriesList: &seriesList,
                seriesIDByExactTitle: &seriesIDByExactTitle,
                seriesIDByLowerTitle: &seriesIDByLowerTitle,
                seriesIndexByID: &seriesIndexByID,
                synthesizedSeriesIDs: &synthesizedSeriesIDs
            )

            let editions = buildEditions(
                sourceID: sourceID,
                slug: summary.slug,
                volumeID: volumeID,
                editionKeys: summary.editions,
                workIsBook: summary.book == true,
                workCard: nil
            )
            let volumeMediaKind = resolveVolumeMediaKind(
                workIsBook: summary.book == true,
                editions: editions
            )

            let volume = Volume(
                id: volumeID,
                sourceID: sourceID,
                seriesID: seriesID,
                title: summary.title,
                volumeNumber: summary.volume,
                coverURL: coverURL,
                mediaKind: volumeMediaKind,
                editions: editions
            )
            volumes.append(volume)
            allEditions.append(contentsOf: editions)
        }

        return TaiyakuCatalogSnapshot(
            libraries: [],
            series: seriesList,
            volumes: volumes,
            editions: allEditions,
            librarySeries: [],
            libraryVolumes: [],
            prunableVolumeSeriesIDs: Set(seriesList.map(\.id))
        )
    }

    func performRawRequest(
        _ request: URLRequest,
        rejectForeignRedirect: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        if let session {
            (data, response) = try await session.data(
                for: request,
                authorization: authorization,
                rejectForeignRedirect: rejectForeignRedirect
            )
        } else {
            (data, response) = try await sessions.data(
                for: request,
                authHeader: authorization,
                rejectForeignRedirect: rejectForeignRedirect
            )
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TaiyakuAPIError.invalidResponse
        }
        return (data, httpResponse)
    }

    /// Whether `response` came from the source's own server, or `nil` when the client has no server to
    /// hold it to.
    func cameFromOwnServer(_ response: HTTPURLResponse) -> Bool? {
        authorization.map { authorization in
            response.url.map { authorization.covers($0) } ?? false
        }
    }

    func performDataRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, httpResponse) = try await performRawRequest(request)
        try validateSuccess(httpResponse, data: data)
        return (data, httpResponse)
    }

    func validateSuccess(_ response: HTTPURLResponse, data: Data) throws {
        if response.statusCode == 401 {
            throw TaiyakuAPIError.unauthorized
        }
        guard (200...299).contains(response.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw TaiyakuAPIError.httpStatus(response.statusCode, body)
        }
    }

    func buildEndpointURL(
        encodedPath: String,
        queryItems: [URLQueryItem] = []
    ) -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            return baseURL
        }
        var basePath = components.percentEncodedPath
        while basePath.hasSuffix("/") {
            basePath.removeLast()
        }
        components.percentEncodedPath = basePath + encodedPath
        if !queryItems.isEmpty {
            components.queryItems = queryItems
            // The server's form decoder interprets a literal plus as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        } else {
            components.queryItems = nil
        }
        return components.url ?? baseURL
    }

    private func resolveRelativeURL(_ raw: String?) -> URL? {
        guard let raw, !raw.isEmpty else { return nil }
        if let parsed = URLComponents(string: raw), parsed.scheme != nil {
            return parsed.url
        }
        if raw.hasPrefix("/"),
           var baseComponents = URLComponents(url: baseURL, resolvingAgainstBaseURL: true),
           let rawComponents = URLComponents(string: raw)
        {
            var basePath = baseComponents.percentEncodedPath
            while basePath.hasSuffix("/") {
                basePath.removeLast()
            }
            let rawPath = rawComponents.percentEncodedPath
            if !basePath.isEmpty && !rawPath.hasPrefix(basePath + "/") {
                baseComponents.percentEncodedPath = basePath + rawPath
            } else {
                baseComponents.percentEncodedPath = rawPath
            }
            baseComponents.percentEncodedQuery = rawComponents.percentEncodedQuery
            baseComponents.percentEncodedFragment = rawComponents.percentEncodedFragment
            return baseComponents.url
        }
        return URL(string: raw, relativeTo: baseURL)?.absoluteURL
    }

    private func resolveOrSynthesizeSeriesID(
        sourceID: String,
        seriesName: String?,
        fallbackSlug: String,
        fallbackTitle: String,
        fallbackCoverURL: URL?,
        editionCount: Int,
        standaloneVolumeID: String,
        unread: Bool,
        syncTimestamp: Date,
        seriesList: inout [Series],
        seriesIDByExactTitle: inout [String: String],
        seriesIDByLowerTitle: inout [String: String],
        seriesIndexByID: inout [String: Int],
        synthesizedSeriesIDs: inout Set<String>
    ) -> String {
        if let name = seriesName, !name.isEmpty {
            if let existing = seriesIDByExactTitle[name] ?? seriesIDByLowerTitle[name.lowercased()] {
                if let idx = seriesIndexByID[existing] {
                    if seriesList[idx].coverURL == nil {
                        seriesList[idx].coverURL = fallbackCoverURL
                    }
                    if synthesizedSeriesIDs.contains(existing) {
                        seriesList[idx].volumeCount += 1
                        seriesList[idx].editionCount += editionCount
                        if unread {
                            seriesList[idx].unreadCount += 1
                        }
                    }
                }
                return existing
            }
            let synthesizedID = "\(sourceID):series:title:\(name)"
            let synthesized = Series(
                id: synthesizedID,
                sourceID: sourceID,
                title: name,
                coverURL: fallbackCoverURL,
                volumeCount: 1,
                unreadCount: unread ? 1 : 0,
                updatedAt: syncTimestamp,
                itemKind: .series,
                editionCount: editionCount,
                standaloneVolumeID: nil
            )
            seriesIndexByID[synthesizedID] = seriesList.count
            seriesList.append(synthesized)
            synthesizedSeriesIDs.insert(synthesizedID)
            seriesIDByExactTitle[name] = synthesizedID
            seriesIDByLowerTitle[name.lowercased()] = synthesizedID
            return synthesizedID
        }

        let standaloneID = Self.unfiledSeriesID(sourceID: sourceID, slug: fallbackSlug)
        if seriesIndexByID[standaloneID] == nil {
            let standalone = Series(
                id: standaloneID,
                sourceID: sourceID,
                title: fallbackTitle,
                coverURL: fallbackCoverURL,
                volumeCount: 1,
                unreadCount: unread ? 1 : 0,
                updatedAt: syncTimestamp,
                itemKind: .book,
                editionCount: editionCount,
                standaloneVolumeID: standaloneVolumeID
            )
            seriesIndexByID[standaloneID] = seriesList.count
            seriesList.append(standalone)
            synthesizedSeriesIDs.insert(standaloneID)
        }
        return standaloneID
    }

    private func buildEditions(
        sourceID: String,
        slug: String,
        volumeID: String,
        editionKeys: [String],
        workIsBook: Bool,
        workCard: TaiyakuWorkCardDTO?
    ) -> [Edition] {
        let cardsByKey = Dictionary(
            uniqueKeysWithValues: (workCard?.editions ?? []).map { ($0.key, $0) }
        )
        let keys = editionKeys.isEmpty ? (workCard?.editions.map(\.key) ?? []) : editionKeys
        let defaultKey = workCard?.opens ?? keys.first
        let hasMatchedDefault = defaultKey.map { keys.contains($0) } ?? false

        return keys.enumerated().map { index, key in
            let card = cardsByKey[key]
            let isBook = workIsBook || (card?.book == true)
            let isDefault = hasMatchedDefault ? (defaultKey == key) : (index == 0)
            return Edition(
                id: Self.editionID(sourceID: sourceID, slug: slug, key: key),
                key: key,
                label: card?.label ?? key,
                pageCount: card?.pages ?? 0,
                isDefault: isDefault,
                mediaKind: isBook ? .epub : .comic,
                downloadState: .remote,
                volumeID: volumeID,
                remoteURL: downloadURL(work: slug, edition: key)
            )
        }
    }

    private func resolveVolumeMediaKind(workIsBook: Bool, editions: [Edition]) -> MediaKind {
        if workIsBook {
            return .epub
        }
        if !editions.isEmpty && editions.allSatisfy({ $0.mediaKind == .epub }) {
            return .epub
        }
        return .comic
    }

    /// Percent-encodes a single URL path segment (RFC 3986 unreserved characters only).
    static func percentEncodePathSegment(_ text: String) -> String {
        let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)
        var result = ""
        result.reserveCapacity(text.utf8.count)
        for byte in text.utf8 {
            let isUnreserved =
                (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x2D // -
                || byte == 0x2E // .
                || byte == 0x5F // _
                || byte == 0x7E // ~
            if isUnreserved {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result.append("%")
                result.append(Character(UnicodeScalar(hexDigits[Int(byte >> 4)])))
                result.append(Character(UnicodeScalar(hexDigits[Int(byte & 0x0F)])))
            }
        }
        return result
    }

    /// Parses SQLite `datetime('now')` (`yyyy-MM-dd HH:mm:ss` UTC) or ISO 8601 timestamps.
    public static func parseServerDate(_ text: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) {
            return date
        }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: text) {
            return date
        }

        let sqliteFormatter = DateFormatter()
        sqliteFormatter.locale = Locale(identifier: "en_US_POSIX")
        sqliteFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        sqliteFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return sqliteFormatter.date(from: text)
    }
}

/// Streams individual comic pages from a remote Taiyaku server on demand.
public struct TaiyakuRemotePageProvider: PageProvider, Sendable {
    public let client: TaiyakuClient
    public let work: String
    public let edition: String
    public let pageCount: Int
    public let longEdge: Int?

    public init(
        client: TaiyakuClient,
        work: String,
        edition: String,
        pageCount: Int,
        longEdge: Int? = nil
    ) {
        self.client = client
        self.work = work
        self.edition = edition
        self.pageCount = pageCount
        self.longEdge = longEdge
    }

    public var fittedLongEdge: Int? { longEdge }

    public func pageData(at index: Int) async throws -> Data {
        try await fetchPage(at: index, longEdge: longEdge)
    }

    public func originalPageData(at index: Int) async throws -> Data {
        try await fetchPage(at: index, longEdge: nil)
    }

    public func thumbnailData(at index: Int) async throws -> Data {
        guard index >= 0 && index < pageCount else {
            throw TaiyakuAPIError.pageOutOfBounds(index: index, pageCount: pageCount)
        }
        return try await client.fetchThumbnailData(
            work: work,
            edition: edition,
            index: index,
            longEdge: 320
        )
    }

    public func smallPageData(at index: Int) async throws -> Data {
        try await fetchPage(at: index, longEdge: 512)
    }

    private func fetchPage(at index: Int, longEdge: Int?) async throws -> Data {
        guard index >= 0 && index < pageCount else {
            throw TaiyakuAPIError.pageOutOfBounds(index: index, pageCount: pageCount)
        }
        return try await client.fetchPageData(
            work: work,
            edition: edition,
            index: index,
            longEdge: longEdge
        )
    }

    public func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? {
        let data = try await pageData(at: index)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0,
              height > 0
        else {
            return nil
        }
        return (width: width, height: height)
    }
}
