import Foundation
import ImageIO
import ArchiveReader
import CoreModels

/// Unified OPDS 2.0 and OPDS 1.2/PSE client supporting Komga, Stump, and arbitrary OPDS feeds.
public struct OPDSAdapter: Sendable {
    /// Request timeout for OPDS catalog feeds and publication manifests.
    public static let defaultMetadataTimeout: TimeInterval = 12

    private static let acceptHeader =
        "application/opds+json, application/atom+xml;q=0.9, application/xml;q=0.8, */*;q=0.5"
    private static let maxChildCrawlConcurrency = 6
    /// Two rounds of requests at once before giving up on an unresponsive server.
    private static let maxUnansweredInARow = 12
    /// A linked catalog can be a public one, whose server is not the person's to read from end to end.
    private static let maxRequestsToALinkedServer = 200
    private static let maxPause: TimeInterval = 60
    /// What OPDS Authentication 1.0 and its drafts call a sign-in document.
    private static let signInTypes: Set<String> = [
        "application/opds-authentication+json", "application/vnd.opds.authentication.v1.0+json",
    ]

    private let session: URLSession?
    private let sessions: AuthenticatedSessionPool
    private let maxDepth: Int
    private let maxFeeds: Int
    private let maxPagesPerFeed: Int
    /// How long a crawl waits in all for servers that ask it to slow down.
    private let maxPauseInAll: TimeInterval
    private let metadataTimeout: TimeInterval
    private let v2Parser = OPDS2Parser()
    private let v1Parser = OPDS1Parser()

    /// The limits only end a crawl of a catalog that has no end. Servers list as few as 20 series to
    /// a page, and each series is a feed of its own, so a library of 5,000 series takes 5,250 feeds.
    public init(
        session: URLSession? = nil,
        sessions: AuthenticatedSessionPool = .shared,
        maxDepth: Int = 8,
        maxFeeds: Int = 20_000,
        maxPagesPerFeed: Int = 2_000,
        maxPauseInAll: TimeInterval = 600,
        metadataTimeout: TimeInterval = OPDSAdapter.defaultMetadataTimeout
    ) {
        self.session = session
        self.sessions = sessions
        self.maxDepth = maxDepth
        self.maxFeeds = maxFeeds
        self.maxPagesPerFeed = maxPagesPerFeed
        self.maxPauseInAll = maxPauseInAll
        self.metadataTimeout = metadataTimeout
    }

    private func effectiveMetadataTimeout() -> TimeInterval {
        guard let sessionTimeout = session?.configuration.timeoutIntervalForRequest,
              sessionTimeout > 0
        else {
            return metadataTimeout
        }
        return min(metadataTimeout, sessionTimeout)
    }

    /// Detects OPDS 2.0 vs OPDS 1.2 from `Content-Type` with body-sniffing fallback, preferring OPDS 2.0.
    public static func detectVersion(contentType: String?, data: Data) -> OPDSVersion? {
        if let contentType {
            let mediaType = mediaType(of: contentType)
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

    private static func mediaType(of contentType: String) -> String {
        contentType
            .split(separator: ";", maxSplits: 1)
            .first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
    }

    /// Fetches and parses a single OPDS feed, auto-detecting OPDS 2.0 vs OPDS 1.2.
    public func detectAndFetchFeed(
        url: URL,
        authHeader: SourceAuthorization?,
        allowCookies: Bool = true
    ) async throws -> (version: OPDSVersion, feed: OPDSFeed) {
        let (data, response) = try await requestFeed(url: url, authHeader: authHeader, allowCookies: allowCookies)
        return try readFeed(data, response: response, requestedURL: url)
    }

    private func requestFeed(
        url: URL,
        authHeader: SourceAuthorization?,
        allowCookies: Bool
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, authorization: authHeader)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = effectiveMetadataTimeout()
        if !allowCookies {
            request.httpShouldHandleCookies = false
        }
        request.setValue(Self.acceptHeader, forHTTPHeaderField: "Accept")

        let (data, response): (Data, URLResponse)
        if let session {
            (data, response) = try await session.data(for: request, authorization: authHeader)
        } else {
            (data, response) = try await sessions.data(
                for: request,
                authHeader: authHeader,
                allowCookies: allowCookies
            )
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OPDSError.invalidResponse
        }
        return (data, httpResponse)
    }

    private func readFeed(
        _ data: Data,
        response: HTTPURLResponse,
        requestedURL: URL
    ) throws -> (version: OPDSVersion, feed: OPDSFeed) {
        try Self.validateSuccess(response, data: data)

        let effectiveBaseURL = response.url ?? requestedURL
        let contentType = response.value(forHTTPHeaderField: "Content-Type")
        if let contentType, Self.signInTypes.contains(Self.mediaType(of: contentType)) {
            throw OPDSError.unauthorized
        }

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
        request.timeoutInterval = effectiveMetadataTimeout()
        request.setValue(
            "application/opds-publication+json, application/divina+json, application/webpub+json, application/json;q=0.8, */*;q=0.5",
            forHTTPHeaderField: "Accept"
        )

        let (data, response): (Data, URLResponse)
        if let session {
            (data, response) = try await session.data(for: request, authorization: authHeader)
        } else {
            (data, response) = try await sessions.data(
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
    ///
    /// Throws when the root cannot be read. Any other feed that fails leaves a gap in the result.
    public func buildLibraryIndex(
        rootURL: URL,
        sourceID: String,
        authHeader: SourceAuthorization?
    ) async throws -> OPDSLibraryIndex {
        var state = CrawlState(traffic: CrawlTraffic(
            maxRequestsToALinkedServer: Self.maxRequestsToALinkedServer, maxPauseInAll: maxPauseInAll
        ))
        state.addOwnServer(of: rootURL)
        state.visitedURLs.insert(Self.canonicalURLKey(rootURL))
        state.fetchedFeedCount = 1
        let root = try await fetchFeed(
            url: rootURL, isOnOwnServer: true, authHeader: authHeader, traffic: state.traffic
        ).get()
        state.addOwnServer(of: root.baseURL)
        state.record(root, seriesContext: nil)
        let links = try await crawlNextPages(after: root, seriesContext: nil, authHeader: authHeader, state: &state)
        let targets = selectNavigationTargets(
            navigation: links.navigation,
            groups: links.groups,
            depth: 0,
            namesSeries: true,
            holdsSeries: CatalogList.holdsSeries(at: rootURL),
            state: &state
        )
        try await crawl(targets, depth: 0, parentSeriesContext: nil, authHeader: authHeader, state: &state)

        // Last, because a series that such a list leads to is then already read under its own name.
        while let (depth, lists) = state.nextListsSetAside() {
            try await crawl(lists, depth: depth, parentSeriesContext: nil, authHeader: authHeader, state: &state)
        }

        // Another way may have led to a feed that was left out at first.
        state.gaps.reachedLimit = !state.beyondLimit.isSubset(of: state.visitedURLs)
        state.gaps.passedOverLists = state.hasCutOffGroup || !state.passedOver.isSubset(of: state.visitedURLs)
        state.gaps.limitedServers = state.serversAtLimit.sorted()
        let catalog = normalize(collected: state.collected, sourceID: sourceID)
        let lists = state.visitedURLs.union(state.beyondLimit).subtracting([rootURL, root.baseURL].map(Self.canonicalURLKey))
        let addresses = lists.compactMap(URL.init(string:)).map { authHeader?.address(for: $0) ?? $0 }
        return OPDSLibraryIndex(
            series: catalog.series,
            volumes: catalog.volumes,
            editions: catalog.editions,
            feedCount: state.fetchedFeedCount,
            gaps: state.gaps,
            servers: Set(addresses.compactMap(WebOrigin.init))
        )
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

    /// The requests of one crawl, server by server.
    private actor CrawlTraffic {
        private let maxRequestsToALinkedServer: Int
        private var requestCounts: [String: Int] = [:]
        private var pauses: CrawlPauses

        init(maxRequestsToALinkedServer: Int, maxPauseInAll: TimeInterval) {
            self.maxRequestsToALinkedServer = maxRequestsToALinkedServer
            pauses = CrawlPauses(maxInAll: maxPauseInAll)
        }

        /// Waits while the server has asked for a pause. Throws `ServerLimitReached` when it has had all
        /// the requests it may get.
        func admitRequest(to url: URL, isOnOwnServer: Bool) async throws {
            while let end = pauses.end(for: WebOrigin(url)), end > .now {
                try await Task.sleep(until: end, clock: .continuous)
            }
            let host = OPDSAdapter.host(of: url)
            guard isOnOwnServer || requestCounts[host, default: 0] < maxRequestsToALinkedServer else {
                throw ServerLimitReached()
            }
            requestCounts[host, default: 0] += 1
        }

        /// Returns whether the crawl can wait that long.
        func pause(_ url: URL, for seconds: TimeInterval) -> Bool {
            pauses.add(seconds, for: WebOrigin(url), at: .now)
        }
    }

    private struct ServerLimitReached: Error {}

    private struct CrawlState {
        let traffic: CrawlTraffic
        /// Behind a proxy, a server can write its own links with another scheme or port than the person
        /// typed, so only the host tells whose server it is.
        private var ownHosts: Set<String> = []
        var visitedURLs: Set<String> = []
        var fetchedFeedCount = 0
        var collected: [CollectedPublication] = []
        var collectedIndexByID: [String: Int] = [:]
        var gaps = OPDSCrawlGaps()
        /// The addresses a limit kept the crawl from, and those it cannot follow.
        var beyondLimit: Set<String> = []
        var passedOver: Set<String> = []
        /// Whether a group showed only some of its entries and no way to the others.
        var hasCutOffGroup = false
        var serversAtLimit: Set<String> = []
        /// Lists that may only repeat what the crawl reads elsewhere, by depth.
        private var listsSetAside: [Int: [NavigationTarget]] = [:]
        private var unnamedListsSetAside: [Int: [NavigationTarget]] = [:]
        private var unansweredInARow: [WebOrigin?: Int] = [:]

        init(traffic: CrawlTraffic) {
            self.traffic = traffic
        }

        mutating func addOwnServer(of url: URL) {
            ownHosts.insert(OPDSAdapter.host(of: url))
        }

        func isOnOwnServer(_ url: URL) -> Bool {
            ownHosts.contains(OPDSAdapter.host(of: url))
        }

        mutating func record(_ feed: OPDSFeed, seriesContext: SeriesContext?) {
            // After a redirect, a link to the new address leads to what was just read.
            visitedURLs.insert(OPDSAdapter.canonicalURLKey(feed.baseURL))
            gaps.unreadableItems += feed.unreadableItemCount
            for publication in feed.publications {
                record(publication, seriesContext: seriesContext)
            }
            for group in feed.groups {
                for publication in group.publications {
                    record(publication, seriesContext: seriesContext)
                }
            }
        }

        mutating func setAside(_ list: NavigationTarget, depth: Int) {
            if list.namesSeries {
                listsSetAside[depth, default: []].append(list)
            } else {
                unnamedListsSetAside[depth, default: []].append(list)
            }
        }

        /// Those that name a series come first, for the same reason that all of these come last.
        mutating func nextListsSetAside() -> (depth: Int, lists: [NavigationTarget])? {
            if let depth = listsSetAside.keys.min() {
                return (depth, listsSetAside.removeValue(forKey: depth) ?? [])
            }
            if let depth = unnamedListsSetAside.keys.min() {
                return (depth, unnamedListsSetAside.removeValue(forKey: depth) ?? [])
            }
            return nil
        }

        /// The feed, or `nil` once its failure is noted.
        mutating func unlessFailed(_ result: Result<OPDSFeed, any Error>, from url: URL) -> OPDSFeed? {
            switch result {
            case .success(let feed):
                return feed
            case .failure(is ServerLimitReached):
                return nil
            case .failure(let error):
                gaps.failedFeeds += 1
                let linkedServer = isOnOwnServer(url) ? nil : WebOrigin(url)
                gaps.failureReason = gaps.failureReason ?? OPDSCrawlGaps.reason(for: error, linkedServer: linkedServer)
                if OPDSCrawlGaps.isLostConnection(error, isLinkedServer: linkedServer != nil) {
                    gaps.lostConnection = true
                }
                return nil
            }
        }

        /// Counts by server, so that a linked catalog that is down does not end the crawl of the source.
        mutating func noteAnswer(_ result: Result<OPDSFeed, any Error>, from url: URL) {
            if case .failure(is ServerLimitReached) = result {
                fetchedFeedCount -= 1
                serversAtLimit.insert(OPDSAdapter.host(of: url))
            } else if case .failure(let error) = result, OPDSAdapter.isServerUnavailable(error) {
                unansweredInARow[WebOrigin(url), default: 0] += 1
            } else {
                unansweredInARow[WebOrigin(url)] = 0
            }
        }

        func hasGivenUp(on url: URL) -> Bool {
            unansweredInARow[WebOrigin(url), default: 0] >= OPDSAdapter.maxUnansweredInARow
        }

        func isAtLimit(_ url: URL) -> Bool {
            serversAtLimit.contains(OPDSAdapter.host(of: url))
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

    /// Fetches a feed for the crawl, which can go on without it. Throws only when the crawl is cancelled.
    private func fetchFeed(
        url: URL,
        isOnOwnServer: Bool,
        authHeader: SourceAuthorization?,
        traffic: CrawlTraffic
    ) async throws -> Result<OPDSFeed, any Error> {
        var tries = 0
        while true {
            try Task.checkCancellation()
            tries += 1
            // A linked server may keep no list of the source's own waiting.
            let canTryAgain = isOnOwnServer && tries == 1
            do {
                try await traffic.admitRequest(to: url, isOnOwnServer: isOnOwnServer)
                let (data, response) = try await requestFeed(url: url, authHeader: authHeader, allowCookies: true)
                if isOnOwnServer, let seconds = Self.pause(askedForBy: response) {
                    let canWait = await traffic.pause(url, for: seconds)
                    // The second try can come too early, because the server rounds or wants more than `maxPause`.
                    let cameTooEarly = tries == 2 && seconds > 0
                    if canWait, canTryAgain || cameTooEarly { continue }
                }
                return .success(try readFeed(data, response: response, requestedURL: url).feed)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw error
            } catch {
                // The system drops the connections of a suspended app. A long crawl is often
                // suspended, and the server itself is fine.
                if canTryAgain, (error as? URLError)?.code == .networkConnectionLost { continue }
                return .failure(error)
            }
        }
    }

    /// How many seconds a server that turned a request away asks to be left alone, up to `maxPause`.
    static func pause(askedForBy response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        guard [429, 503].contains(response.statusCode),
              let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
              !value.isEmpty
        else {
            return nil
        }
        let seconds: TimeInterval
        if value.allSatisfy(("0"..."9").contains) {
            seconds = Int(value).map(TimeInterval.init) ?? maxPause
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            guard let date = formatter.date(from: value) else { return nil }
            seconds = date.timeIntervalSince(now)
        }
        return min(max(0, seconds), maxPause)
    }

    /// Reads the pages after the first one of a feed, and returns what all of its pages link to.
    private func crawlNextPages(
        after firstPage: OPDSFeed,
        seriesContext: SeriesContext?,
        authHeader: SourceAuthorization?,
        state: inout CrawlState
    ) async throws -> (navigation: [OPDSLink], groups: [OPDSGroup]) {
        var navigation = firstPage.navigation
        var groups = firstPage.groups
        var nextURL = firstPage.nextURL
        var pagesFetched = 1

        // A page that was read before closes a circle.
        while let pageURL = nextURL, !state.visitedURLs.contains(Self.canonicalURLKey(pageURL)) {
            guard pagesFetched < maxPagesPerFeed, state.fetchedFeedCount < maxFeeds else {
                state.beyondLimit.insert(Self.canonicalURLKey(pageURL))
                break
            }
            state.visitedURLs.insert(Self.canonicalURLKey(pageURL))
            if state.hasGivenUp(on: pageURL) {
                state.gaps.failedFeeds += 1
                break
            }
            if state.isAtLimit(pageURL) { break }
            state.fetchedFeedCount += 1
            pagesFetched += 1

            let result = try await fetchFeed(
                url: pageURL,
                isOnOwnServer: state.isOnOwnServer(pageURL),
                authHeader: authHeader,
                traffic: state.traffic
            )
            state.noteAnswer(result, from: pageURL)
            guard let page = state.unlessFailed(result, from: pageURL) else { break }
            state.record(page, seriesContext: seriesContext)
            navigation.append(contentsOf: page.navigation)
            groups.append(contentsOf: page.groups)
            nextURL = page.nextURL
        }
        return (navigation, groups)
    }

    private func crawl(
        _ children: [NavigationTarget],
        depth: Int,
        parentSeriesContext: SeriesContext?,
        authHeader: SourceAuthorization?,
        state: inout CrawlState
    ) async throws {
        guard !children.isEmpty else {
            return
        }
        guard depth < maxDepth else {
            state.beyondLimit.formUnion(children.map { Self.canonicalURLKey($0.url) })
            return
        }

        var fetchedByIndex: [Int: Result<OPDSFeed, any Error>] = [:]
        var nextChildIndex = 0
        let traffic = state.traffic

        try await withThrowingTaskGroup(of: (index: Int, result: Result<OPDSFeed, any Error>).self) { group in
            func fetchNextChild() throws {
                try Task.checkCancellation()
                guard let next = reserveNextChild(
                    children: children,
                    nextIndex: &nextChildIndex,
                    state: &state
                ) else {
                    return
                }
                let url = next.target.url
                let isOnOwnServer = state.isOnOwnServer(url)
                group.addTask {
                    (
                        next.index,
                        try await self.fetchFeed(
                            url: url, isOnOwnServer: isOnOwnServer, authHeader: authHeader, traffic: traffic
                        )
                    )
                }
            }

            for _ in 0..<Self.maxChildCrawlConcurrency {
                try fetchNextChild()
            }
            while let child = try await group.next() {
                state.noteAnswer(child.result, from: children[child.index].url)
                fetchedByIndex[child.index] = child.result
                try fetchNextChild()
            }
        }
        state.beyondLimit.formUnion(children[nextChildIndex...].map { Self.canonicalURLKey($0.url) })

        for index in children.indices {
            try Task.checkCancellation()
            guard let result = fetchedByIndex.removeValue(forKey: index),
                  let firstPage = state.unlessFailed(result, from: children[index].url)
            else {
                continue
            }
            let target = children[index]
            let childSeriesContext = target.namesSeries ? target.seriesContext ?? parentSeriesContext : nil

            state.record(firstPage, seriesContext: childSeriesContext)
            let links = try await crawlNextPages(
                after: firstPage,
                seriesContext: childSeriesContext,
                authHeader: authHeader,
                state: &state
            )
            let grandchildren = selectNavigationTargets(
                navigation: links.navigation,
                groups: links.groups,
                depth: depth + 1,
                namesSeries: target.namesSeries,
                holdsSeries: target.holdsSeries || CatalogList.holdsSeries(at: target.url),
                state: &state
            )
            try await crawl(
                grandchildren,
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
            guard state.visitedURLs.insert(Self.canonicalURLKey(target.url)).inserted else { continue }
            if state.hasGivenUp(on: target.url) {
                state.gaps.failedFeeds += 1
                continue
            }
            if state.isAtLimit(target.url) { continue }
            state.fetchedFeedCount += 1
            return (index, target)
        }
        return nil
    }

    private struct NavigationTarget {
        let url: URL
        let seriesContext: SeriesContext?
        /// Whether what is found below takes the name of its list as that of its series. Below a list by
        /// author or genre those names are no series.
        let namesSeries: Bool
        /// Whether this is known to be a list of series, whatever its address.
        var holdsSeries = false
    }

    /// Chooses what to read next of what a feed links to, and notes in `state` what is left out.
    ///
    /// Where the feed `holdsSeries`, each list in it is a series or work, which can be called "Series", "Books"
    /// or "Hot" too.
    private func selectNavigationTargets(
        navigation: [OPDSLink],
        groups: [OPDSGroup],
        depth: Int,
        namesSeries: Bool,
        holdsSeries: Bool,
        state: inout CrawlState
    ) -> [NavigationTarget] {
        let crawlableNav = navigation.filter { link in
            isCrawlableNavigationLink(link) && !state.visitedURLs.contains(Self.canonicalURLKey(link.href))
        }

        // At catalog hub levels, prefer canonical "All Series" / "Series" links to avoid
        // redundantly crawling shelves ("Keep Reading", "Latest", "On Deck") and duplicates.
        let seriesHubs = holdsSeries ? [] : crawlableNav.filter(Self.isSeriesHubLink)
        if !seriesHubs.isEmpty {
            setAsideOtherLists(
                navigation: navigation, groups: groups, depth: depth, namesSeries: namesSeries, state: &state
            )
            return seriesHubs.map {
                NavigationTarget(url: $0.href, seriesContext: nil, namesSeries: true, holdsSeries: true)
            }
        }

        let links = navigation + groups.flatMap(\.navigation)
        func isSelection(_ link: OPDSLink) -> Bool {
            !holdsSeries && Self.isSelection(link)
        }
        // Beside lists by author or tag, one of all books is no directory of series that is called "Books".
        let hasSelections = links.contains(where: isSelection)
            || groups.contains { Self.contents(of: $0) == .selection }
        func canNameSeries(_ link: OPDSLink) -> Bool {
            namesSeries && !isSelection(link) && !(hasSelections && Self.contents(of: link) == .allBooks)
        }

        let catalogHubs = holdsSeries ? [] : crawlableNav.filter(Self.isCatalogSectionHubLink)
        if depth == 0 && !catalogHubs.isEmpty {
            let preferred = catalogHubs.filter { link in
                let title = (link.title ?? "").lowercased()
                let path = link.href.path.lowercased()
                return title == "libraries" || title == "works" || title == "books"
                    || path.hasSuffix("/libraries") || path.hasSuffix("/works") || path.hasSuffix("/books")
            }
            if !preferred.isEmpty {
                setAsideOtherLists(
                    navigation: navigation, groups: groups, depth: depth, namesSeries: namesSeries, state: &state
                )
                return preferred.map { link in
                    NavigationTarget(url: link.href, seriesContext: nil, namesSeries: canNameSeries(link))
                }
            }
        }

        var targets: [NavigationTarget] = []
        var queuedKeys = state.visitedURLs

        // Navigation links inside a series list (e.g. /opds/v1.2/series or /opds/v2/series) or a group
        // (e.g. Komga OPDS 2.0 "Series") represent individual series entries and carry title + cover context.
        let booksHosts = hostsWithAllBooks(links: links, groups: groups)
        func queue(_ links: [OPDSLink], areSelections: Bool) {
            for link in links {
                if areSelections || isSelection(link), booksHosts.contains(Self.host(of: link.href)) { continue }
                let key = Self.canonicalURLKey(link.href)
                guard isCrawlableNavigationLink(link) else {
                    state.passedOver.insert(key)
                    continue
                }
                guard queuedKeys.insert(key).inserted else { continue }
                let context = holdsSeries ? Self.seriesContext(from: link) : Self.seriesContextIfApplicable(from: link)
                let canNameSeries = !areSelections && canNameSeries(link)
                targets.append(NavigationTarget(url: link.href, seriesContext: context, namesSeries: canNameSeries))
            }
        }
        queue(navigation, areSelections: false)
        for group in groups {
            queue(group.navigation, areSelections: Self.contents(of: group) == .selection)
        }

        // A feed of groups alone has no other list that a "Series" group could repeat.
        for group in groups where navigation.isEmpty || Self.contents(of: group) != .shelf {
            let contents = Self.contents(of: group)
            let isSelection = contents == .selection
            if isSelection, let address = Self.address(of: group), booksHosts.contains(Self.host(of: address)) {
                continue
            }
            guard let list = wholeList(of: group, state: &state),
                  queuedKeys.insert(Self.canonicalURLKey(list)).inserted
            else {
                continue
            }
            let canNameSeries = namesSeries && !isSelection && !(hasSelections && contents == .allBooks)
            targets.append(NavigationTarget(url: list, seriesContext: nil, namesSeries: canNameSeries))
        }

        return targets
    }

    /// Leaves the lists beside the preferred ones for later, except those known to show the same works.
    private func setAsideOtherLists(
        navigation: [OPDSLink],
        groups: [OPDSGroup],
        depth: Int,
        namesSeries: Bool,
        state: inout CrawlState
    ) {
        let booksHosts = hostsWithAllBooks(links: navigation + groups.flatMap(\.navigation), groups: groups)
        let hasAllSeries = navigation.contains(where: Self.isSeriesHubLink)
        func isRepeated(_ contents: CatalogList?, at address: URL?) -> Bool {
            // Stump has no book without a series, and translates the title of this list.
            if hasAllSeries, let address, CatalogList.holdsBooksOfALibrary(at: address) { return true }
            guard contents == .selection, let address else { return contents == .shelf }
            return booksHosts.contains(Self.host(of: address))
        }
        // A library can be called "Series" too, and its list is one of works like the others.
        let hasListOfAllSeries = navigation.contains { Self.isSeriesHubLink($0) && CatalogList(at: $0.href) != .allBooks }
        func setAside(_ link: OPDSLink, holding contents: CatalogList?, seriesContext: SeriesContext?) {
            // A Taiyaku server has one for each library, under any name. Beside a list of all series it repeats that.
            let isListOfWorks = !hasListOfAllSeries && CatalogList.holdsSeries(at: link.href)
            guard isListOfWorks || !isRepeated(contents, at: link.href) else { return }
            guard isCrawlableNavigationLink(link) else {
                state.passedOver.insert(Self.canonicalURLKey(link.href))
                return
            }
            let canNameSeries = namesSeries && (contents == nil || isListOfWorks)
            state.setAside(
                NavigationTarget(url: link.href, seriesContext: seriesContext, namesSeries: canNameSeries), depth: depth
            )
        }

        // A list beside the one of all series is not a series itself, but the lists in it can be.
        for link in navigation {
            setAside(link, holding: Self.contents(of: link), seriesContext: nil)
        }
        for group in groups {
            let contents = Self.contents(of: group)
            guard !isRepeated(contents, at: Self.address(of: group)) else { continue }
            for link in group.navigation {
                let context = Self.seriesContextIfApplicable(from: link)
                setAside(link, holding: Self.contents(of: link) ?? contents, seriesContext: context)
            }
            if let list = wholeList(of: group, state: &state) {
                let canNameSeries = namesSeries && contents == nil
                state.setAside(NavigationTarget(url: list, seriesContext: nil, namesSeries: canNameSeries), depth: depth)
            }
        }
    }

    /// The servers on which one of these lists has every book, so that those by author or tag add nothing.
    private func hostsWithAllBooks(links: [OPDSLink], groups: [OPDSGroup]) -> Set<String> {
        let lists = links.filter { isCrawlableNavigationLink($0) && Self.contents(of: $0) == .allBooks }.map(\.href)
            + groups.filter { Self.contents(of: $0) == .allBooks }.compactMap(Self.address)
        return Set(lists.map(Self.host))
    }

    /// The list that a group shows only the first entries of, or may, when it does not say how many there are.
    private func wholeList(of group: OPDSGroup, state: inout CrawlState) -> URL? {
        if let total = group.numberOfItems, total <= group.navigation.count + group.publications.count {
            return nil
        }
        if let list = Self.address(of: group) {
            return list
        }
        if group.numberOfItems != nil {
            state.hasCutOffGroup = true
        }
        return nil
    }

    private static func address(of group: OPDSGroup) -> URL? {
        group.links.first(where: { $0.isFeedLink && !$0.templated })?.href
    }

    private func isCrawlableNavigationLink(_ link: OPDSLink) -> Bool {
        guard !link.templated else { return false }
        guard link.isFeedLink else { return false }

        let ignoredRels: Set<String> = [
            "self", "start", "previous", "prev", "first", "last",
            "search", "alternate", "authenticate", "logout",
            "http://opds-spec.org/facet", "http://opds-spec.org/shelf",
        ]
        return ignoredRels.isDisjoint(with: link.relations)
    }

    private static func isSeriesHubLink(_ link: OPDSLink) -> Bool {
        let title = (link.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let path = link.href.path.lowercased()
        if title == "all series" || title == "series" {
            return true
        }
        return path.hasSuffix("/series") || CatalogList(at: link.href) == .allSeries
    }

    private static func isCatalogSectionHubLink(_ link: OPDSLink) -> Bool {
        let title = (link.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sectionHubTitles.contains(title)
    }

    private static let sectionHubTitles: Set<String> = [
        "libraries", "all libraries", "works", "all works", "books", "all books",
        "keep reading", "on deck", "latest", "latest series", "latest books",
        "new series", "updated series", "recently added", "read lists", "collections",
        "publishers", "browse", "catalog",
    ]

    /// Other names that Komga, Stump, Kavita and taiyaku give to lists of works they also list elsewhere.
    private static let shelfNames = sectionHubTitles.union([
        "series", "continue reading", "recently updated", "recently added series", "recently updated series",
        "want to read", "reading list", "reading lists", "readlists", "smart filters", "recommended",
        "library books all", "library books latest", "library series",
    ])

    private static let allBooksTitles: Set<String> = ["books", "all books", "works", "all works"]

    /// What the list behind a link holds, or `nil` when nothing tells.
    private static func contents(of link: OPDSLink) -> CatalogList? {
        // Stump gives its list of all books this ID, and has no book without a series.
        if isSeriesHubLink(link) || link.identifier == "allBooks" { return .shelf }
        return contents(ofListTitled: link.title ?? "", at: link.href)
    }

    private static func contents(of group: OPDSGroup) -> CatalogList? {
        contents(ofListTitled: group.title, at: address(of: group))
    }

    private static func contents(ofListTitled title: String, at address: URL?) -> CatalogList? {
        let name = address?.lastPathComponent ?? ""
        // A directory has the name its owner chose, which does not tell what is in it.
        if title == name { return nil }
        if allBooksTitles.contains(words(of: title)) { return .allBooks }
        let contents = address.flatMap(CatalogList.init(at:))
        if contents == .selection, !isShelfName(name) { return .selection }
        if isShelfName(title) { return .shelf }
        if contents == .allBooks { return .allBooks }
        // Kavita shows a smart filter under the name the person gave it, at smart-filters/{id}.
        let isSmartFilter = address?.pathComponents.suffix(2).first == "smart-filters"
        return isShelfName(name) || isSmartFilter ? .shelf : contents
    }

    /// Whether the address of a list is one by author, tag and so on, also where `contents` counts it as a
    /// shelf, like Komga's of the publishers.
    private static func isSelection(_ link: OPDSLink) -> Bool {
        link.title != link.href.lastPathComponent && CatalogList(at: link.href) == .selection
    }

    /// Whether a title, or the last part of an address, names a shelf: "All Collections", "on-deck",
    /// "Library Books - All" or "Libraries (by work)".
    private static func isShelfName(_ name: String) -> Bool {
        let words = words(of: name)
        return shelfNames.contains(words) || words.hasPrefix("all ") && shelfNames.contains(String(words.dropFirst(4)))
    }

    private static func words(of name: String) -> String {
        let name = name.lowercased().prefix { $0 != "(" }
        return name.split { $0 == "-" || $0.isWhitespace }.joined(separator: " ")
    }

    /// Whether a server that fails this way can be expected to fail the next request too.
    private static func isServerUnavailable(_ error: any Error) -> Bool {
        switch error {
        case is URLError, is ForeignServerRefusal, OPDSError.unauthorized:
            return true
        case OPDSError.httpStatus(let code, _):
            return [429, 502, 503, 504].contains(code)
        default:
            return false
        }
    }

    private static func seriesContextIfApplicable(from link: OPDSLink) -> SeriesContext? {
        isCatalogSectionHubLink(link) || isSeriesHubLink(link) ? nil : seriesContext(from: link)
    }

    private static func seriesContext(from link: OPDSLink) -> SeriesContext? {
        guard let title = link.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return nil
        }
        return SeriesContext(id: link.identifier, title: title, coverURL: link.coverURL)
    }

    private static func host(of url: URL) -> String {
        WebOrigin(url)?.host ?? ""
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
        return OPDSFeedNumber.value(of: title[numRange])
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

    public static let defaultPageTimeout: TimeInterval = 30

    private let mode: Mode
    private let authHeader: SourceAuthorization?
    private let session: URLSession?
    private let pageTimeout: TimeInterval

    /// Initializes a provider backed by an ordered list of OPDS 2.0 page image links.
    public init(
        pageLinks: [OPDSLink],
        authHeader: SourceAuthorization? = nil,
        session: URLSession? = nil,
        pageTimeout: TimeInterval = OPDSRemotePageProvider.defaultPageTimeout
    ) {
        self.mode = .pageLinks(pageLinks)
        self.authHeader = authHeader
        self.session = session
        self.pageTimeout = pageTimeout
    }

    /// Initializes a provider backed by an OPDS-PSE `pse:stream` URI template containing `{pageNumber}`.
    public init(
        pseStreamTemplate: String,
        pageCount: Int,
        zeroBased: Bool = true,
        authHeader: SourceAuthorization? = nil,
        session: URLSession? = nil,
        pageTimeout: TimeInterval = OPDSRemotePageProvider.defaultPageTimeout
    ) {
        self.mode = .pseTemplate(
            template: pseStreamTemplate,
            pageCount: max(0, pageCount),
            zeroBased: zeroBased
        )
        self.authHeader = authHeader
        self.session = session
        self.pageTimeout = pageTimeout
    }

    /// Initializes a provider from an `OPDSPublication`, preferring OPDS 2.0 `readingOrder`,
    /// then OPDS-PSE `pse:stream`. Throws `OPDSError.missingStreamTemplate` when neither is
    /// present so callers fall back to downloading the acquisition archive or fetching `manifestLink`.
    public init(
        publication: OPDSPublication,
        authHeader: SourceAuthorization? = nil,
        session: URLSession? = nil,
        pageTimeout: TimeInterval = OPDSRemotePageProvider.defaultPageTimeout
    ) throws {
        if !publication.readingOrder.isEmpty {
            self.init(
                pageLinks: publication.readingOrder,
                authHeader: authHeader,
                session: session,
                pageTimeout: pageTimeout
            )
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
                session: session,
                pageTimeout: pageTimeout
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
        session: URLSession? = nil,
        pageTimeout: TimeInterval = OPDSRemotePageProvider.defaultPageTimeout
    ) throws {
        if !streamMetadata.readingOrder.isEmpty {
            let links = streamMetadata.readingOrder.map { entry in
                OPDSLink(href: entry.url, width: entry.width, height: entry.height)
            }
            self.init(
                pageLinks: links,
                authHeader: authHeader,
                session: session,
                pageTimeout: pageTimeout
            )
            return
        }
        if let template = streamMetadata.pseStreamTemplate, !template.isEmpty {
            let count = max(streamMetadata.psePageCount ?? 0, fallbackPageCount)
            self.init(
                pseStreamTemplate: template,
                pageCount: count,
                zeroBased: streamMetadata.pseZeroBased,
                authHeader: authHeader,
                session: session,
                pageTimeout: pageTimeout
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
        if let sessionTimeout = session?.configuration.timeoutIntervalForRequest, sessionTimeout > 0 {
            request.timeoutInterval = min(pageTimeout, sessionTimeout)
        } else {
            request.timeoutInterval = pageTimeout
        }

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
