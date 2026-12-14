import Foundation
import ImageIO
import ArchiveReader
import CoreModels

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

    public var errorDescription: String? {
        switch self {
        case .invalidURL(let raw):
            return "Invalid Taiyaku server URL: \(raw)"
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
        }
    }
}

/// HTTP client for a native `taiyaku serve` instance.
public struct TaiyakuClient: Sendable {
    public let baseURL: URL
    public let credentials: TaiyakuCredentials?
    private let session: URLSession

    public init(
        baseURL: URL,
        credentials: TaiyakuCredentials? = nil,
        session: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.credentials = credentials
        self.session = session
    }

    /// Builds a `URLRequest` with the configured `Authorization: Basic` header.
    public func authorizedRequest(for url: URL, method: String = "GET") -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let credentials {
            request.setValue(credentials.authorizationHeaderValue, forHTTPHeaderField: "Authorization")
        }
        return request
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

    /// Edition archive download URL (`/api/works/{work}/{edition}/download`).
    public func downloadURL(work: String, edition: String) -> URL {
        let encodedWork = Self.percentEncodePathSegment(work)
        let encodedEdition = Self.percentEncodePathSegment(edition)
        return buildEndpointURL(encodedPath: "/api/works/\(encodedWork)/\(encodedEdition)/download")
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

    /// Fetches the server catalog from `GET /api/library/series` + `/api/library/series/{id}`,
    /// falling back to `GET /api/works` when `/api/library/series` returns `404`.
    public func fetchCatalog(
        sourceID: String
    ) async throws -> (series: [Series], volumes: [Volume], editions: [Edition]) {
        if let grid = try await fetchLibraryGridIfAvailable() {
            return try await buildCatalogFromLibraryGrid(grid, sourceID: sourceID)
        }
        let workSummaries = try await fetchWorkSummaries()
        return buildCatalogFromWorkSummaries(workSummaries, sourceID: sourceID)
    }

    /// Fetches full sidecar metadata for a single work (`GET /api/works/{slug}`).
    public func fetchWorkDetail(slug: String) async throws -> TaiyakuWorkDetail {
        let encodedSlug = Self.percentEncodePathSegment(slug)
        let url = buildEndpointURL(encodedPath: "/api/works/\(encodedSlug)")
        let (data, _) = try await performDataRequest(authorizedRequest(for: url))
        return try JSONDecoder().decode(TaiyakuWorkDetail.self, from: data)
    }

    /// Fetches raw per-edition server positions (`GET /api/works/{work}/progress`).
    public func fetchPositions(work: String) async throws -> [TaiyakuPositionDTO] {
        let encodedWork = Self.percentEncodePathSegment(work)
        let url = buildEndpointURL(encodedPath: "/api/works/\(encodedWork)/progress")
        let request = authorizedRequest(for: url)
        let (data, httpResponse) = try await performRawRequest(request)

        if httpResponse.statusCode == 204 {
            return []
        }
        try validateSuccess(httpResponse, data: data)
        if data.isEmpty {
            return []
        }

        let decoded = try JSONDecoder().decode(TaiyakuProgressResponseDTO.self, from: data)
        return decoded.positions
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
                bookLocator = BookLocator(
                    chapterIndex: 0,
                    chapterProgress: 0,
                    bookProgress: clampedBookProgress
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
    public func putProgress(
        work: String,
        edition: String,
        slot: Int,
        at: TaiyakuMemberPageDTO? = nil,
        end: TaiyakuEndObservationDTO? = nil
    ) async throws {
        let encodedWork = Self.percentEncodePathSegment(work)
        let url = buildEndpointURL(encodedPath: "/api/works/\(encodedWork)/progress")
        var request = authorizedRequest(for: url, method: "PUT")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            TaiyakuPutProgressRequestDTO(edition: edition, slot: slot, at: at, end: end)
        )
        _ = try await performDataRequest(request)
    }

    /// Converts a 0-based `pageIndex` (and completion status) into a server slot payload using
    /// `detail` when available, then sends `PUT /api/works/{work}/progress`.
    public func putProgress(
        work: String,
        edition: String,
        pageIndex: Int,
        isCompleted: Bool,
        detail: TaiyakuWorkDetail?,
        bookProgress: Double? = nil
    ) async throws {
        if let payload = detail?.progressPayload(
            editionKey: edition,
            pageIndex: pageIndex,
            isCompleted: isCompleted,
            bookProgress: bookProgress
        ) {
            try await putProgress(
                work: work,
                edition: payload.edition,
                slot: payload.slot,
                at: payload.at,
                end: payload.end
            )
            return
        }
        try await putProgress(work: work, edition: edition, slot: max(0, pageIndex))
    }

    /// Saves a `ReadingProgress` value (including `bookLocator?.bookProgress` for book editions)
    /// via `PUT /api/works/{work}/progress`.
    public func putProgress(
        work: String,
        progress: ReadingProgress,
        detail: TaiyakuWorkDetail?
    ) async throws {
        try await putProgress(
            work: work,
            edition: progress.editionKey,
            pageIndex: progress.pageIndex,
            isCompleted: progress.isCompleted,
            detail: detail,
            bookProgress: progress.bookLocator?.bookProgress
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
        let (data, _) = try await performDataRequest(authorizedRequest(for: url))
        return data
    }

    /// Mints a new API key (`POST /api/keys`) using the client's configured credentials.
    public func mintAPIKey(name: String) async throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw TaiyakuAPIError.httpStatus(400, "Key name cannot be empty")
        }
        let url = buildEndpointURL(encodedPath: "/api/keys")
        var request = authorizedRequest(for: url, method: "POST")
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

    // MARK: - Private Helpers

    private struct CreateAPIKeyRequest: Encodable {
        let name: String
    }

    private struct CreateAPIKeyResponse: Decodable {
        let secret: String
    }

    private func fetchLibraryGridIfAvailable() async throws -> TaiyakuLibraryGridDTO? {
        let url = buildEndpointURL(encodedPath: "/api/library/series")
        let (data, response) = try await performRawRequest(authorizedRequest(for: url))
        if response.statusCode == 404 {
            return nil
        }
        try validateSuccess(response, data: data)
        return try JSONDecoder().decode(TaiyakuLibraryGridDTO.self, from: data)
    }

    private func fetchSeriesDetailIfPresent(id: Int) async throws -> TaiyakuSeriesDetailDTO? {
        let url = buildEndpointURL(encodedPath: "/api/library/series/\(id)")
        let (data, response) = try await performRawRequest(authorizedRequest(for: url))
        if response.statusCode == 404 {
            return nil
        }
        try validateSuccess(response, data: data)
        return try JSONDecoder().decode(TaiyakuSeriesDetailDTO.self, from: data)
    }

    private func fetchWorkSummaries() async throws -> [TaiyakuWorkSummaryDTO] {
        let url = buildEndpointURL(encodedPath: "/api/works")
        let (data, _) = try await performDataRequest(authorizedRequest(for: url))
        return try JSONDecoder().decode([TaiyakuWorkSummaryDTO].self, from: data)
    }

    private func buildCatalogFromLibraryGrid(
        _ grid: TaiyakuLibraryGridDTO,
        sourceID: String
    ) async throws -> (series: [Series], volumes: [Volume], editions: [Edition]) {
        var detailsBySeriesID: [Int: TaiyakuSeriesDetailDTO] = [:]
        let cards = grid.series
        if !cards.isEmpty {
            let maxConcurrency = 6
            try await withThrowingTaskGroup(of: (Int, TaiyakuSeriesDetailDTO?).self) { group in
                var iterator = cards.makeIterator()
                for _ in 0..<min(maxConcurrency, cards.count) {
                    if let card = iterator.next() {
                        group.addTask {
                            (card.id, try await self.fetchSeriesDetailIfPresent(id: card.id))
                        }
                    }
                }
                while let (seriesID, detail) = try await group.next() {
                    if let detail {
                        detailsBySeriesID[seriesID] = detail
                    }
                    if let nextCard = iterator.next() {
                        group.addTask {
                            (nextCard.id, try await self.fetchSeriesDetailIfPresent(id: nextCard.id))
                        }
                    }
                }
            }
        }

        let syncTimestamp = Date()
        var seriesList: [Series] = []
        var volumes: [Volume] = []
        var allEditions: [Edition] = []
        var seenSlugs: Set<String> = []

        for card in grid.series {
            guard let detail = detailsBySeriesID[card.id] else { continue }
            let seriesID = "\(sourceID):series:\(card.id)"
            var seriesVolumes: [Volume] = []

            for workCard in detail.works {
                guard seenSlugs.insert(workCard.slug).inserted else { continue }
                let (volume, editions) = buildVolume(
                    from: workCard,
                    sourceID: sourceID,
                    seriesID: seriesID
                )
                seriesVolumes.append(volume)
                volumes.append(volume)
                allEditions.append(contentsOf: editions)
            }

            let volumeCount = detail.series.works
            let unreadCount = detail.series.unread
            let coverURL = resolveRelativeURL(detail.series.cover ?? card.cover)
                ?? seriesVolumes.compactMap(\.coverURL).first

            seriesList.append(
                Series(
                    id: seriesID,
                    sourceID: sourceID,
                    title: detail.series.title,
                    coverURL: coverURL,
                    volumeCount: volumeCount,
                    unreadCount: unreadCount,
                    updatedAt: syncTimestamp
                )
            )
        }

        for workCard in grid.unfiled {
            guard seenSlugs.insert(workCard.slug).inserted else { continue }
            let seriesID = "\(sourceID):unfiled:\(workCard.slug)"
            let (volume, editions) = buildVolume(
                from: workCard,
                sourceID: sourceID,
                seriesID: seriesID
            )
            seriesList.append(
                Series(
                    id: seriesID,
                    sourceID: sourceID,
                    title: workCard.title,
                    coverURL: volume.coverURL,
                    volumeCount: 1,
                    unreadCount: workCard.unread ? 1 : 0,
                    updatedAt: syncTimestamp
                )
            )
            volumes.append(volume)
            allEditions.append(contentsOf: editions)
        }

        return (series: seriesList, volumes: volumes, editions: allEditions)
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
            coverURL: resolveRelativeURL(preferredCover),
            mediaKind: mediaKind,
            editions: editions
        )
        return (volume, editions)
    }

    private func buildCatalogFromWorkSummaries(
        _ workSummaries: [TaiyakuWorkSummaryDTO],
        sourceID: String
    ) -> (series: [Series], volumes: [Volume], editions: [Edition]) {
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
            let seriesID = resolveOrSynthesizeSeriesID(
                sourceID: sourceID,
                seriesName: summary.series,
                fallbackSlug: summary.slug,
                fallbackTitle: summary.title,
                fallbackCoverURL: coverURL,
                unread: false,
                syncTimestamp: syncTimestamp,
                seriesList: &seriesList,
                seriesIDByExactTitle: &seriesIDByExactTitle,
                seriesIDByLowerTitle: &seriesIDByLowerTitle,
                seriesIndexByID: &seriesIndexByID,
                synthesizedSeriesIDs: &synthesizedSeriesIDs
            )

            let volumeID = Self.volumeID(sourceID: sourceID, slug: summary.slug)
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

        return (series: seriesList, volumes: volumes, editions: allEditions)
    }

    private func performRawRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TaiyakuAPIError.invalidResponse
        }
        return (data, httpResponse)
    }

    private func performDataRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, httpResponse) = try await performRawRequest(request)
        try validateSuccess(httpResponse, data: data)
        return (data, httpResponse)
    }

    private func validateSuccess(_ response: HTTPURLResponse, data: Data) throws {
        if response.statusCode == 401 {
            throw TaiyakuAPIError.unauthorized
        }
        guard (200...299).contains(response.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw TaiyakuAPIError.httpStatus(response.statusCode, body)
        }
    }

    private func buildEndpointURL(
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
                updatedAt: syncTimestamp
            )
            seriesIndexByID[synthesizedID] = seriesList.count
            seriesList.append(synthesized)
            synthesizedSeriesIDs.insert(synthesizedID)
            seriesIDByExactTitle[name] = synthesizedID
            seriesIDByLowerTitle[name.lowercased()] = synthesizedID
            return synthesizedID
        }

        let standaloneID = "\(sourceID):unfiled:\(fallbackSlug)"
        if seriesIndexByID[standaloneID] == nil {
            let standalone = Series(
                id: standaloneID,
                sourceID: sourceID,
                title: fallbackTitle,
                coverURL: fallbackCoverURL,
                volumeCount: 1,
                unreadCount: unread ? 1 : 0,
                updatedAt: syncTimestamp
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

    public func pageData(at index: Int) async throws -> Data {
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
