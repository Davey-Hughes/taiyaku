import Foundation
import ImageIO
import ArchiveReader
import CoreModels

/// Unified OPDS 2.0 and OPDS 1.2/PSE client supporting Komga, Stump, and arbitrary OPDS feeds.
public struct OPDSAdapter: Sendable {
    private static let acceptHeader =
        "application/opds+json, application/atom+xml;q=0.9, application/xml;q=0.8, */*;q=0.5"
    private static let maxChildCrawlConcurrency = 6

    private let session: URLSession?
    private let maxDepth: Int
    private let maxFeeds: Int
    private let maxPagesPerFeed: Int
    private let v2Parser = OPDS2Parser()
    private let v1Parser = OPDS1Parser()

    public init(
        session: URLSession? = nil,
        maxDepth: Int = 4,
        maxFeeds: Int = 200,
        maxPagesPerFeed: Int = 50
    ) {
        self.session = session
        self.maxDepth = maxDepth
        self.maxFeeds = maxFeeds
        self.maxPagesPerFeed = maxPagesPerFeed
    }

    /// Detects OPDS 2.0 vs OPDS 1.2 from `Content-Type` with body-sniffing fallback, preferring OPDS 2.0.
    public static func detectVersion(contentType: String?, data: Data) -> OPDSVersion? {
        if let contentType {
            let mediaType = contentType
                .split(separator: ";", maxSplits: 1)
                .first
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""

            if mediaType == "application/opds+json"
                || mediaType == "application/json"
                || mediaType.hasSuffix("+json")
            {
                return .v2
            }
            if mediaType == "application/atom+xml"
                || mediaType == "application/xml"
                || mediaType == "text/xml"
                || mediaType.hasSuffix("+xml")
            {
                return .v1
            }
        }

        // Body sniffing fallback (skip optional UTF-8 BOM and leading whitespace).
        var index = data.startIndex
        if data.count >= 3,
           data[index] == 0xEF,
           data[data.index(index, offsetBy: 1)] == 0xBB,
           data[data.index(index, offsetBy: 2)] == 0xBF
        {
            index = data.index(index, offsetBy: 3)
        }
        while index < data.endIndex {
            let byte = data[index]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                index = data.index(after: index)
                continue
            }
            if byte == 0x7B { // '{'
                return .v2
            }
            if byte == 0x3C { // '<'
                return .v1
            }
            break
        }
        return nil
    }

    /// Fetches and parses a single OPDS feed, auto-detecting OPDS 2.0 vs OPDS 1.2.
    public func detectAndFetchFeed(
        url: URL,
        authHeader: SourceAuthorization?,
        allowCookies: Bool = true
    ) async throws -> (version: OPDSVersion, feed: OPDSFeed) {
        var request = URLRequest(url: url, authorization: authHeader)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if !allowCookies {
            request.httpShouldHandleCookies = false
        }
        request.setValue(Self.acceptHeader, forHTTPHeaderField: "Accept")

        let (data, response): (Data, URLResponse)
        if let session {
            (data, response) = try await session.data(for: request, authorization: authHeader)
        } else {
            (data, response) = try await AuthenticatedSessionPool.shared.data(
                for: request,
                authHeader: authHeader,
                allowCookies: allowCookies
            )
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OPDSError.invalidResponse
        }
        try Self.validateSuccess(httpResponse, data: data)

        let effectiveBaseURL = httpResponse.url ?? url
        let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")

        guard let version = Self.detectVersion(contentType: contentType, data: data) else {
            throw OPDSError.unsupportedFormat
        }

        switch version {
        case .v2:
            let feed = try v2Parser.parse(data: data, baseURL: effectiveBaseURL)
            return (version: .v2, feed: feed)
        case .v1:
            let feed = try v1Parser.parse(data: data, baseURL: effectiveBaseURL)
            return (version: .v1, feed: feed)
        }
    }

    /// Fetches a standalone OPDS 2.0 / Readium WebPub / Divina publication manifest.
    public func fetchPublicationManifest(
        url: URL,
        authHeader: SourceAuthorization?
    ) async throws -> OPDSPublication {
        var request = URLRequest(url: url, authorization: authHeader)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(
            "application/opds-publication+json, application/divina+json, application/webpub+json, application/json;q=0.8, */*;q=0.5",
            forHTTPHeaderField: "Accept"
        )

        let (data, response): (Data, URLResponse)
        if let session {
            (data, response) = try await session.data(for: request, authorization: authHeader)
        } else {
            (data, response) = try await AuthenticatedSessionPool.shared.data(
                for: request,
                authHeader: authHeader
            )
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OPDSError.invalidResponse
        }
        try Self.validateSuccess(httpResponse, data: data)
        return try v2Parser.parsePublication(data: data, baseURL: httpResponse.url ?? url)
    }

    /// Crawls an OPDS catalog (Komga, Stump, or standard OPDS 2.0/1.2) and normalizes it
    /// into unified `Series` -> `Volume` + `Edition` models.
    public func buildLibraryIndex(
        rootURL: URL,
        sourceID: String,
        authHeader: SourceAuthorization?
    ) async throws -> (series: [Series], volumes: [Volume], editions: [Edition]) {
        var state = CrawlState()
        try await crawlFeed(
            url: rootURL,
            depth: 0,
            seriesContext: nil,
            isRoot: true,
            authHeader: authHeader,
            state: &state
        )

        return normalize(collected: state.collected, sourceID: sourceID)
    }

    /// Creates a `PageProvider` for streaming pages from an `OPDSPublication`.
    public func makePageProvider(
        for publication: OPDSPublication,
        authHeader: SourceAuthorization?
    ) throws -> OPDSRemotePageProvider {
        try OPDSRemotePageProvider(
            publication: publication,
            authHeader: authHeader,
            session: session
        )
    }

    /// Creates a `PageProvider` for streaming pages from persisted `OPDSStreamMetadata`.
    public func makePageProvider(
        for streamMetadata: OPDSStreamMetadata,
        fallbackPageCount: Int = 0,
        authHeader: SourceAuthorization?
    ) throws -> OPDSRemotePageProvider {
        try OPDSRemotePageProvider(
            streamMetadata: streamMetadata,
            fallbackPageCount: fallbackPageCount,
            authHeader: authHeader,
            session: session
        )
    }

    // MARK: - Crawling

    private struct SeriesContext: Sendable {
        let id: String?
        let title: String
        let coverURL: URL?
    }

    private struct CollectedPublication {
        var publication: OPDSPublication
        var seriesContext: SeriesContext?
    }

    private struct CrawlState {
        var visitedURLs: Set<String> = []
        var fetchedFeedCount = 0
        var collected: [CollectedPublication] = []
        var collectedIndexByID: [String: Int] = [:]

        mutating func recordPublications(from feed: OPDSFeed, seriesContext: SeriesContext?) {
            for publication in feed.publications {
                record(publication, seriesContext: seriesContext)
            }
            for group in feed.groups {
                for publication in group.publications {
                    record(publication, seriesContext: seriesContext)
                }
            }
        }

        mutating func record(_ publication: OPDSPublication, seriesContext: SeriesContext?) {
            let key = publication.id
            if let existingIndex = collectedIndexByID[key] {
                collected[existingIndex] = merge(
                    existing: collected[existingIndex],
                    incoming: CollectedPublication(publication: publication, seriesContext: seriesContext)
                )
            } else {
                collectedIndexByID[key] = collected.count
                collected.append(CollectedPublication(publication: publication, seriesContext: seriesContext))
            }
        }

        private func merge(
            existing: CollectedPublication,
            incoming: CollectedPublication
        ) -> CollectedPublication {
            let lhs = existing.publication
            let rhs = incoming.publication
            let mergedLinks = lhs.links.isEmpty ? rhs.links : mergeUnique(lhs.links, rhs.links)
            let mergedImages = lhs.images.isEmpty ? rhs.images : lhs.images
            let mergedOrder = lhs.readingOrder.isEmpty ? rhs.readingOrder : lhs.readingOrder

            let lhsHasAuthors = lhs.authors.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let mergedPub = OPDSPublication(
                id: lhs.id,
                title: lhs.title.isEmpty ? rhs.title : lhs.title,
                authors: lhsHasAuthors ? lhs.authors : rhs.authors,
                summary: lhs.summary ?? rhs.summary,
                updatedAt: lhs.updatedAt ?? rhs.updatedAt,
                pageCount: lhs.pageCount ?? rhs.pageCount,
                series: lhs.series ?? rhs.series,
                links: mergedLinks,
                images: mergedImages,
                readingOrder: mergedOrder
            )
            return CollectedPublication(
                publication: mergedPub,
                seriesContext: existing.seriesContext ?? incoming.seriesContext
            )
        }

        private func mergeUnique(_ first: [OPDSLink], _ second: [OPDSLink]) -> [OPDSLink] {
            var result = first
            var seen = Set(first.map { "\($0.href.absoluteString)|\($0.rels.joined(separator: ","))" })
            for link in second {
                let key = "\(link.href.absoluteString)|\(link.rels.joined(separator: ","))"
                if seen.insert(key).inserted {
                    result.append(link)
                }
            }
            return result
        }
    }

    private func crawlFeed(
        url: URL,
        depth: Int,
        seriesContext: SeriesContext?,
        isRoot: Bool,
        authHeader: SourceAuthorization?,
        state: inout CrawlState
    ) async throws {
        var currentURL: URL? = url
        var pagesFetched = 0
        var accumulatedNavigation: [OPDSLink] = []
        var accumulatedGroups: [OPDSGroup] = []

        while let pageURL = currentURL,
              pagesFetched < maxPagesPerFeed,
              state.fetchedFeedCount < maxFeeds
        {
            try Task.checkCancellation()

            let canonical = Self.canonicalURLKey(pageURL)
            guard state.visitedURLs.insert(canonical).inserted else {
                break
            }
            state.fetchedFeedCount += 1
            pagesFetched += 1

            let feed: OPDSFeed
            do {
                let fetched = try await detectAndFetchFeed(url: pageURL, authHeader: authHeader)
                feed = fetched.feed
            } catch OPDSError.unauthorized {
                throw OPDSError.unauthorized
            } catch let refusal as ForeignServerRefusal where ForeignServerRefusal.isRefusal(refusal.statusCode) {
                // Leaving the list out would take its books out of the library.
                throw refusal
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw urlError
            } catch {
                if isRoot && pagesFetched == 1 {
                    throw error
                }
                break
            }

            state.recordPublications(from: feed, seriesContext: seriesContext)

            accumulatedNavigation.append(contentsOf: feed.navigation)
            accumulatedGroups.append(contentsOf: feed.groups)

            currentURL = feed.nextURL
        }

        try await crawlChildren(
            navigation: accumulatedNavigation,
            groups: accumulatedGroups,
            depth: depth,
            parentSeriesContext: seriesContext,
            authHeader: authHeader,
            state: &state
        )
    }

    private struct ChildFirstPageResult: Sendable {
        let index: Int
        let feed: OPDSFeed?
    }

    private func crawlChildren(
        navigation: [OPDSLink],
        groups: [OPDSGroup],
        depth: Int,
        parentSeriesContext: SeriesContext?,
        authHeader: SourceAuthorization?,
        state: inout CrawlState
    ) async throws {
        guard depth < maxDepth, maxPagesPerFeed > 0, state.fetchedFeedCount < maxFeeds else {
            return
        }

        let children = selectNavigationTargets(
            navigation: navigation,
            groups: groups,
            depth: depth,
            visited: state.visitedURLs
        )
        guard !children.isEmpty else {
            return
        }

        var fetchedByIndex: [Int: OPDSFeed] = [:]
        var nextChildIndex = 0

        try await withThrowingTaskGroup(of: ChildFirstPageResult.self) { group in
            var inFlight = 0
            while inFlight < Self.maxChildCrawlConcurrency {
                try Task.checkCancellation()
                guard let next = reserveNextChild(
                    children: children,
                    nextIndex: &nextChildIndex,
                    state: &state
                ) else {
                    break
                }
                inFlight += 1
                group.addTask {
                    try await self.fetchChildFirstPage(
                        index: next.index,
                        url: next.target.url,
                        authHeader: authHeader
                    )
                }
            }

            while let result = try await group.next() {
                inFlight -= 1
                if let feed = result.feed {
                    fetchedByIndex[result.index] = feed
                }
                try Task.checkCancellation()
                if let next = reserveNextChild(
                    children: children,
                    nextIndex: &nextChildIndex,
                    state: &state
                ) {
                    inFlight += 1
                    group.addTask {
                        try await self.fetchChildFirstPage(
                            index: next.index,
                            url: next.target.url,
                            authHeader: authHeader
                        )
                    }
                }
            }
        }

        for index in children.indices {
            try Task.checkCancellation()
            guard let firstFeed = fetchedByIndex[index] else { continue }
            let target = children[index]
            let childSeriesContext = target.seriesContext ?? parentSeriesContext

            state.recordPublications(from: firstFeed, seriesContext: childSeriesContext)

            var accumulatedNavigation = firstFeed.navigation
            var accumulatedGroups = firstFeed.groups
            var currentURL = firstFeed.nextURL
            var pagesFetched = 1

            while let pageURL = currentURL,
                  pagesFetched < maxPagesPerFeed,
                  state.fetchedFeedCount < maxFeeds
            {
                try Task.checkCancellation()

                let canonical = Self.canonicalURLKey(pageURL)
                guard state.visitedURLs.insert(canonical).inserted else {
                    break
                }
                state.fetchedFeedCount += 1
                pagesFetched += 1

                let pageFeed: OPDSFeed
                do {
                    let fetched = try await detectAndFetchFeed(url: pageURL, authHeader: authHeader)
                    pageFeed = fetched.feed
                } catch OPDSError.unauthorized {
                    throw OPDSError.unauthorized
                } catch let refusal as ForeignServerRefusal where ForeignServerRefusal.isRefusal(refusal.statusCode) {
                    throw refusal
                } catch is CancellationError {
                    throw CancellationError()
                } catch let urlError as URLError where urlError.code == .cancelled {
                    throw urlError
                } catch {
                    break
                }

                state.recordPublications(from: pageFeed, seriesContext: childSeriesContext)
                accumulatedNavigation.append(contentsOf: pageFeed.navigation)
                accumulatedGroups.append(contentsOf: pageFeed.groups)
                currentURL = pageFeed.nextURL
            }

            try await crawlChildren(
                navigation: accumulatedNavigation,
                groups: accumulatedGroups,
                depth: depth + 1,
                parentSeriesContext: childSeriesContext,
                authHeader: authHeader,
                state: &state
            )
        }
    }

    private func reserveNextChild(
        children: [NavigationTarget],
        nextIndex: inout Int,
        state: inout CrawlState
    ) -> (index: Int, target: NavigationTarget)? {
        while nextIndex < children.count, state.fetchedFeedCount < maxFeeds {
            let index = nextIndex
            nextIndex += 1
            let target = children[index]
            let canonical = Self.canonicalURLKey(target.url)
            if state.visitedURLs.insert(canonical).inserted {
                state.fetchedFeedCount += 1
                return (index, target)
            }
        }
        return nil
    }

    private func fetchChildFirstPage(
        index: Int,
        url: URL,
        authHeader: SourceAuthorization?
    ) async throws -> ChildFirstPageResult {
        try Task.checkCancellation()
        do {
            let fetched = try await detectAndFetchFeed(url: url, authHeader: authHeader)
            return ChildFirstPageResult(index: index, feed: fetched.feed)
        } catch OPDSError.unauthorized {
            throw OPDSError.unauthorized
        } catch let refusal as ForeignServerRefusal where ForeignServerRefusal.isRefusal(refusal.statusCode) {
            throw refusal
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw urlError
        } catch {
            return ChildFirstPageResult(index: index, feed: nil)
        }
    }

    private struct NavigationTarget {
        let url: URL
        let seriesContext: SeriesContext?
    }

    private func selectNavigationTargets(
        navigation: [OPDSLink],
        groups: [OPDSGroup],
        depth: Int,
        visited: Set<String>
    ) -> [NavigationTarget] {
        let crawlableNav = navigation.filter { link in
            isCrawlableNavigationLink(link, visited: visited)
        }

        // At catalog hub levels, prefer canonical "All Series" / "Series" links to avoid
        // redundantly crawling shelves ("Keep Reading", "Latest", "On Deck") and duplicates.
        let seriesHubs = crawlableNav.filter(Self.isSeriesHubLink)
        if !seriesHubs.isEmpty {
            return seriesHubs.map { NavigationTarget(url: $0.href, seriesContext: nil) }
        }

        let catalogHubs = crawlableNav.filter(Self.isCatalogSectionHubLink)
        if depth == 0 && !catalogHubs.isEmpty {
            let preferred = catalogHubs.filter { link in
                let title = (link.title ?? "").lowercased()
                let path = link.href.path.lowercased()
                return title == "libraries" || title == "works" || title == "books"
                    || path.hasSuffix("/libraries") || path.hasSuffix("/works") || path.hasSuffix("/books")
            }
            if !preferred.isEmpty {
                return preferred.map { NavigationTarget(url: $0.href, seriesContext: nil) }
            }
        }

        var targets: [NavigationTarget] = []
        var queuedKeys = visited

        // Navigation links inside a series list (e.g. /opds/v1.2/series or /opds/v2/series)
        // represent individual series entries and carry title + cover context.
        for link in crawlableNav {
            let key = Self.canonicalURLKey(link.href)
            guard queuedKeys.insert(key).inserted else { continue }
            let context = Self.seriesContextIfApplicable(from: link)
            targets.append(NavigationTarget(url: link.href, seriesContext: context))
        }

        // Also inspect group navigation items (e.g. Komga OPDS 2.0 "Series" groups).
        for group in groups {
            for link in group.navigation where isCrawlableNavigationLink(link, visited: queuedKeys) {
                let key = Self.canonicalURLKey(link.href)
                guard queuedKeys.insert(key).inserted else { continue }
                let context = Self.seriesContextIfApplicable(from: link)
                targets.append(NavigationTarget(url: link.href, seriesContext: context))
            }
        }

        return targets
    }

    private func isCrawlableNavigationLink(_ link: OPDSLink, visited: Set<String>) -> Bool {
        guard !link.templated else { return false }
        guard link.isFeedLink else { return false }

        let ignoredRels: Set<String> = [
            "self", "start", "previous", "prev", "first", "last",
            "search", "alternate", "authenticate", "logout",
            "http://opds-spec.org/facet", "http://opds-spec.org/shelf",
        ]
        if link.rels.contains(where: { ignoredRels.contains($0.lowercased()) }) {
            return false
        }

        let key = Self.canonicalURLKey(link.href)
        return !visited.contains(key)
    }

    private static func isSeriesHubLink(_ link: OPDSLink) -> Bool {
        let title = (link.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let path = link.href.path.lowercased()
        if title == "all series" || title == "series" {
            return true
        }
        return path.hasSuffix("/series")
    }

    private static func isCatalogSectionHubLink(_ link: OPDSLink) -> Bool {
        let title = (link.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hubTitles: Set<String> = [
            "libraries", "all libraries", "works", "all works", "books", "all books",
            "keep reading", "on deck", "latest", "latest series", "latest books",
            "new series", "updated series", "recently added", "read lists", "collections",
            "publishers", "browse", "catalog",
        ]
        return hubTitles.contains(title)
    }

    private static func seriesContextIfApplicable(from link: OPDSLink) -> SeriesContext? {
        guard let title = link.title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty,
              !isCatalogSectionHubLink(link),
              !isSeriesHubLink(link)
        else {
            return nil
        }
        return SeriesContext(id: link.identifier, title: title, coverURL: link.coverURL)
    }

    private static func canonicalURLKey(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url.absoluteString
        }
        components.fragment = nil
        return components.url?.absoluteString ?? url.absoluteString
    }

    /// Builds a deterministic, source-scoped `Series.id` for an OPDS publication using the same
    /// precedence as catalog normalization: explicit publication series metadata, then crawl
    /// navigation context, then a per-publication standalone identifier.
    public static func seriesID(
        sourceID: String,
        publication: OPDSPublication,
        contextID: String? = nil,
        contextTitle: String? = nil
    ) -> String {
        if let seriesInfo = publication.series {
            let trimmedName = seriesInfo.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty {
                let trimmedIdentifier = seriesInfo.identifier?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let rawKey = (trimmedIdentifier?.isEmpty == false)
                    ? trimmedIdentifier!
                    : trimmedName.lowercased()
                return "\(sourceID):series:\(rawKey)"
            }
        }
        if let contextID {
            let trimmedID = contextID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedID.isEmpty {
                return "\(sourceID):series:\(trimmedID)"
            }
        }
        if let contextTitle {
            let trimmedTitle = contextTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTitle.isEmpty {
                return "\(sourceID):series:\(trimmedTitle.lowercased())"
            }
        }
        return "\(sourceID):standalone:\(publication.id)"
    }

    // MARK: - Library Normalization

    private func normalize(
        collected: [CollectedPublication],
        sourceID: String
    ) -> (series: [Series], volumes: [Volume], editions: [Edition]) {
        var seriesList: [Series] = []
        var seriesIndexByKey: [String: Int] = [:]
        var hasExplicitSeriesCover: Set<String> = []
        var bestCoverVolumeNumber: [String: Double] = [:]
        var volumes: [Volume] = []
        var editions: [Edition] = []

        for item in collected {
            let pub = item.publication
            let volumeNumber = pub.series?.position ?? Self.extractVolumeNumber(from: pub.title)
            let volumeID = "\(sourceID):vol:\(pub.id)"
            let primaryAuthor = pub.primaryAuthor
            let resolvedSeriesID = Self.seriesID(
                sourceID: sourceID,
                publication: pub,
                contextID: item.seriesContext?.id,
                contextTitle: item.seriesContext?.title
            )
            let trimmedSeriesName = pub.series?.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedContextID = item.seriesContext?.id?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedContextTitle = item.seriesContext?.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasContextSeries = !(trimmedContextID ?? "").isEmpty || !(trimmedContextTitle ?? "").isEmpty
            let seriesID: String

            if let seriesTitle = trimmedSeriesName, !seriesTitle.isEmpty {
                seriesID = ensureSeries(
                    key: resolvedSeriesID,
                    seriesID: resolvedSeriesID,
                    sourceID: sourceID,
                    title: seriesTitle,
                    explicitCoverURL: item.seriesContext?.coverURL,
                    fallbackCoverURL: pub.coverURL,
                    author: primaryAuthor,
                    volumeNumber: volumeNumber,
                    updatedAt: pub.updatedAt,
                    itemKind: .series,
                    editionCount: 1,
                    standaloneVolumeID: nil,
                    seriesList: &seriesList,
                    seriesIndexByKey: &seriesIndexByKey,
                    hasExplicitSeriesCover: &hasExplicitSeriesCover,
                    bestCoverVolumeNumber: &bestCoverVolumeNumber
                )
            } else if let context = item.seriesContext, hasContextSeries {
                let displayTitle = (trimmedContextTitle?.isEmpty == false)
                    ? trimmedContextTitle!
                    : (trimmedContextID ?? pub.title)
                seriesID = ensureSeries(
                    key: resolvedSeriesID,
                    seriesID: resolvedSeriesID,
                    sourceID: sourceID,
                    title: displayTitle,
                    explicitCoverURL: context.coverURL,
                    fallbackCoverURL: pub.coverURL,
                    author: primaryAuthor,
                    volumeNumber: volumeNumber,
                    updatedAt: pub.updatedAt,
                    itemKind: .series,
                    editionCount: 1,
                    standaloneVolumeID: nil,
                    seriesList: &seriesList,
                    seriesIndexByKey: &seriesIndexByKey,
                    hasExplicitSeriesCover: &hasExplicitSeriesCover,
                    bestCoverVolumeNumber: &bestCoverVolumeNumber
                )
            } else {
                seriesID = ensureSeries(
                    key: resolvedSeriesID,
                    seriesID: resolvedSeriesID,
                    sourceID: sourceID,
                    title: pub.title,
                    explicitCoverURL: nil,
                    fallbackCoverURL: pub.coverURL,
                    author: primaryAuthor,
                    volumeNumber: volumeNumber,
                    updatedAt: pub.updatedAt,
                    itemKind: .book,
                    editionCount: 1,
                    standaloneVolumeID: volumeID,
                    seriesList: &seriesList,
                    seriesIndexByKey: &seriesIndexByKey,
                    hasExplicitSeriesCover: &hasExplicitSeriesCover,
                    bestCoverVolumeNumber: &bestCoverVolumeNumber
                )
            }

            let mediaKind = pub.mediaKind
            let editionKey = "default"
            let primaryAcq = pub.primaryAcquisitionLink
            let remoteURL = primaryAcq?.href ?? pub.pseStreamLink?.href ?? pub.readingOrder.first?.href

            let edition = Edition(
                id: "\(volumeID):\(editionKey)",
                key: editionKey,
                label: Self.editionLabel(for: primaryAcq, mediaKind: mediaKind),
                pageCount: pub.effectivePageCount,
                isDefault: true,
                mediaKind: mediaKind,
                downloadState: .remote,
                volumeID: volumeID,
                remoteURL: remoteURL,
                streamMetadata: pub.streamMetadata
            )

            let volume = Volume(
                id: volumeID,
                sourceID: sourceID,
                seriesID: seriesID,
                title: pub.title,
                volumeNumber: volumeNumber,
                coverURL: pub.coverURL,
                mediaKind: mediaKind,
                editions: [edition],
                author: primaryAuthor
            )
            volumes.append(volume)
            editions.append(edition)
        }

        return (series: seriesList, volumes: volumes, editions: editions)
    }

    private func ensureSeries(
        key: String,
        seriesID: String,
        sourceID: String,
        title: String,
        explicitCoverURL: URL?,
        fallbackCoverURL: URL?,
        author: String?,
        volumeNumber: Double?,
        updatedAt: Date?,
        itemKind: CatalogItemKind,
        editionCount: Int,
        standaloneVolumeID: String?,
        seriesList: inout [Series],
        seriesIndexByKey: inout [String: Int],
        hasExplicitSeriesCover: inout Set<String>,
        bestCoverVolumeNumber: inout [String: Double]
    ) -> String {
        if let idx = seriesIndexByKey[key] {
            seriesList[idx].volumeCount += 1
            seriesList[idx].editionCount += max(1, editionCount)
            if seriesList[idx].volumeCount > 1 {
                seriesList[idx].itemKind = .series
                seriesList[idx].standaloneVolumeID = nil
            }
            if seriesList[idx].author == nil, let author {
                seriesList[idx].author = author
            }
            if let explicitCoverURL, !hasExplicitSeriesCover.contains(key) {
                seriesList[idx].coverURL = explicitCoverURL
                hasExplicitSeriesCover.insert(key)
            } else if !hasExplicitSeriesCover.contains(key), let fallbackCoverURL {
                if seriesList[idx].coverURL == nil {
                    seriesList[idx].coverURL = fallbackCoverURL
                    if let volumeNumber {
                        bestCoverVolumeNumber[key] = volumeNumber
                    }
                } else if let volumeNumber {
                    let currentBest = bestCoverVolumeNumber[key]
                    if currentBest == nil || volumeNumber < currentBest! {
                        seriesList[idx].coverURL = fallbackCoverURL
                        bestCoverVolumeNumber[key] = volumeNumber
                    }
                }
            }
            if let updatedAt, updatedAt > seriesList[idx].updatedAt {
                seriesList[idx].updatedAt = updatedAt
            }
            return seriesList[idx].id
        }

        let initialCover: URL?
        if let explicitCoverURL {
            initialCover = explicitCoverURL
            hasExplicitSeriesCover.insert(key)
        } else {
            initialCover = fallbackCoverURL
            if fallbackCoverURL != nil, let volumeNumber {
                bestCoverVolumeNumber[key] = volumeNumber
            }
        }

        let series = Series(
            id: seriesID,
            sourceID: sourceID,
            title: title,
            coverURL: initialCover,
            volumeCount: 1,
            unreadCount: 0,
            updatedAt: updatedAt ?? Date(),
            itemKind: itemKind,
            editionCount: max(1, editionCount),
            standaloneVolumeID: standaloneVolumeID,
            author: author
        )
        seriesIndexByKey[key] = seriesList.count
        seriesList.append(series)
        return seriesID
    }

    private static func editionLabel(for link: OPDSLink?, mediaKind: MediaKind) -> String {
        if let media = link?.normalizedMediaType {
            switch media {
            case "application/epub+zip", "application/epub":
                return "EPUB"
            case "application/vnd.comicbook+zip", "application/x-cbz", "application/cbz":
                return "CBZ"
            case "application/vnd.comicbook-rar", "application/vnd.comicbook+rar", "application/x-cbr":
                return "CBR"
            case "application/pdf":
                return "PDF"
            default:
                break
            }
        }
        return mediaKind == .epub ? "EPUB" : "Default"
    }

    private static func extractVolumeNumber(from title: String) -> Double? {
        let pattern = #"(?i)(?:\bvol(?:ume)?\.?\s*|#)(\d+(?:\.\d+)?)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(title.startIndex..<title.endIndex, in: title)
        guard let match = regex.firstMatch(in: title, range: range),
              match.numberOfRanges >= 2,
              let numRange = Range(match.range(at: 1), in: title)
        else {
            return nil
        }
        return Double(title[numRange])
    }

    fileprivate static func validateSuccess(_ response: HTTPURLResponse, data: Data) throws {
        if response.statusCode == 401 {
            throw OPDSError.unauthorized
        }
        guard (200...299).contains(response.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw OPDSError.httpStatus(response.statusCode, body)
        }
    }
}

/// Streams comic pages on demand from either OPDS 2.0 `readingOrder`/`images` links
/// or an OPDS-PSE `pse:stream` `{pageNumber}` URI template.
public struct OPDSRemotePageProvider: PageProvider, Sendable {
    private enum Mode: Sendable {
        case pageLinks([OPDSLink])
        case pseTemplate(template: String, pageCount: Int, zeroBased: Bool)
    }

    private let mode: Mode
    private let authHeader: SourceAuthorization?
    private let session: URLSession?

    /// Initializes a provider backed by an ordered list of OPDS 2.0 page image links.
    public init(
        pageLinks: [OPDSLink],
        authHeader: SourceAuthorization? = nil,
        session: URLSession? = nil
    ) {
        self.mode = .pageLinks(pageLinks)
        self.authHeader = authHeader
        self.session = session
    }

    /// Initializes a provider backed by an OPDS-PSE `pse:stream` URI template containing `{pageNumber}`.
    public init(
        pseStreamTemplate: String,
        pageCount: Int,
        zeroBased: Bool = true,
        authHeader: SourceAuthorization? = nil,
        session: URLSession? = nil
    ) {
        self.mode = .pseTemplate(
            template: pseStreamTemplate,
            pageCount: max(0, pageCount),
            zeroBased: zeroBased
        )
        self.authHeader = authHeader
        self.session = session
    }

    /// Initializes a provider from an `OPDSPublication`, preferring OPDS 2.0 `readingOrder`,
    /// then OPDS-PSE `pse:stream`. Throws `OPDSError.missingStreamTemplate` when neither is
    /// present so callers fall back to downloading the acquisition archive or fetching `manifestLink`.
    public init(
        publication: OPDSPublication,
        authHeader: SourceAuthorization? = nil,
        session: URLSession? = nil
    ) throws {
        if !publication.readingOrder.isEmpty {
            self.init(pageLinks: publication.readingOrder, authHeader: authHeader, session: session)
            return
        }
        if let pse = publication.pseStreamLink,
           let template = pse.hrefTemplate
        {
            let count = pse.pageCount ?? publication.pageCount ?? 0
            let zeroBased = !template.lowercased().contains("zero_based=false")
            self.init(
                pseStreamTemplate: template,
                pageCount: count,
                zeroBased: zeroBased,
                authHeader: authHeader,
                session: session
            )
            return
        }
        throw OPDSError.missingStreamTemplate
    }

    /// Initializes a provider from persisted `OPDSStreamMetadata` (preferring `readingOrder`,
    /// then OPDS-PSE `pse:stream`). Throws `OPDSError.missingStreamTemplate` when neither is usable.
    public init(
        streamMetadata: OPDSStreamMetadata,
        fallbackPageCount: Int = 0,
        authHeader: SourceAuthorization? = nil,
        session: URLSession? = nil
    ) throws {
        if !streamMetadata.readingOrder.isEmpty {
            let links = streamMetadata.readingOrder.map { entry in
                OPDSLink(href: entry.url, width: entry.width, height: entry.height)
            }
            self.init(pageLinks: links, authHeader: authHeader, session: session)
            return
        }
        if let template = streamMetadata.pseStreamTemplate, !template.isEmpty {
            let count = max(streamMetadata.psePageCount ?? 0, fallbackPageCount)
            self.init(
                pseStreamTemplate: template,
                pageCount: count,
                zeroBased: streamMetadata.pseZeroBased,
                authHeader: authHeader,
                session: session
            )
            return
        }
        throw OPDSError.missingStreamTemplate
    }

    public var pageCount: Int {
        switch mode {
        case .pageLinks(let links):
            return links.count
        case .pseTemplate(_, let pageCount, _):
            return pageCount
        }
    }

    public func pageData(at index: Int) async throws -> Data {
        let url = try pageURL(at: index)
        var request = URLRequest(url: url, authorization: authHeader)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response): (Data, URLResponse)
        if let session {
            (data, response) = try await session.data(for: request, authorization: authHeader)
        } else {
            (data, response) = try await AuthenticatedSessionPool.shared.data(
                for: request,
                authHeader: authHeader
            )
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OPDSError.invalidResponse
        }
        try OPDSAdapter.validateSuccess(httpResponse, data: data)
        return data
    }

    public func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? {
        guard index >= 0 && index < pageCount else {
            throw OPDSError.pageOutOfBounds(index: index, pageCount: pageCount)
        }
        if case .pageLinks(let links) = mode {
            let link = links[index]
            if let width = link.width, let height = link.height, width > 0, height > 0 {
                return (width: width, height: height)
            }
        }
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

    /// Resolves the concrete URL for page `index`.
    public func pageURL(at index: Int) throws -> URL {
        guard index >= 0 && index < pageCount else {
            throw OPDSError.pageOutOfBounds(index: index, pageCount: pageCount)
        }
        switch mode {
        case .pageLinks(let links):
            return links[index].href
        case .pseTemplate(let template, _, let zeroBased):
            let pageNumber = zeroBased ? index : (index + 1)
            let expanded = template
                .replacingOccurrences(of: "{pageNumber}", with: String(pageNumber))
                .replacingOccurrences(of: "%7BpageNumber%7D", with: String(pageNumber), options: .caseInsensitive)
                .replacingOccurrences(of: "{maxWidth}", with: "")
                .replacingOccurrences(of: "%7BmaxWidth%7D", with: "", options: .caseInsensitive)
            guard let url = URL(string: expanded) else {
                throw OPDSError.invalidURL(expanded)
            }
            return url
        }
    }
}
