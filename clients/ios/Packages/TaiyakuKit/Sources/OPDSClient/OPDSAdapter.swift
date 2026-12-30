import Foundation
import ImageIO
import os
import ArchiveReader
import CoreModels

/// Unified OPDS 2.0 and OPDS 1.2/PSE client supporting Komga, Stump, and arbitrary OPDS feeds.
public struct OPDSAdapter: Sendable {
    /// Request timeout for OPDS catalog feeds and publication manifests.
    public static let defaultMetadataTimeout: TimeInterval = 12

    static let acceptHeader =
        "application/opds+json, application/atom+xml;q=0.9, application/xml;q=0.8, */*;q=0.5"
    private static let maxCrawlConcurrency = 6
    /// Two rounds of requests at once before giving up on an unresponsive server.
    private static let maxUnansweredInARow = 12
    /// A linked catalog can be a public one, whose server is not the person's to read from end to end.
    private static let maxRequestsToALinkedServer = 200
    private static let maxPause: TimeInterval = 60
    /// Dates to the second can be the same in two answers right after each other, also when they are those of the request.
    private static let leastWaitForASecondLook: Duration = .seconds(2)
    private static let maxPagesOfNewestBooks = 10
    /// A server that was too slow once may need longer than `defaultMetadataTimeout`.
    private static let laterTryTimeout: TimeInterval = 30
    private static let crawlLog = Logger(subsystem: "dev.taiyaku", category: "OPDSCrawl")
    /// What OPDS Authentication 1.0 and its drafts call a sign-in document.
    static let signInTypes: Set<String> = [
        "application/opds-authentication+json", "application/vnd.opds.authentication.v1.0+json",
    ]

    let session: URLSession?
    let sessions: AuthenticatedSessionPool
    private let maxDepth: Int
    private let maxFeeds: Int
    private let maxPagesPerFeed: Int
    /// How long a crawl waits in all for servers that ask it to slow down.
    let maxPauseInAll: TimeInterval
    private let metadataTimeout: TimeInterval
    let patience: OPDSCrawlPatience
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
        metadataTimeout: TimeInterval = OPDSAdapter.defaultMetadataTimeout,
        patience: OPDSCrawlPatience = .standard
    ) {
        self.session = session
        self.sessions = sessions
        self.maxDepth = maxDepth
        self.maxFeeds = maxFeeds
        self.maxPagesPerFeed = maxPagesPerFeed
        self.maxPauseInAll = maxPauseInAll
        self.metadataTimeout = metadataTimeout
        self.patience = patience
    }

    func effectiveMetadataTimeout(_ timeout: TimeInterval? = nil) -> TimeInterval {
        let timeout = timeout ?? metadataTimeout
        guard let sessionTimeout = session?.configuration.timeoutIntervalForRequest,
              sessionTimeout > 0
        else {
            return timeout
        }
        return min(timeout, sessionTimeout)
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

    static func mediaType(of contentType: String) -> String {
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

    func requestFeed(
        url: URL,
        authHeader: SourceAuthorization?,
        allowCookies: Bool,
        timeout: TimeInterval? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url, authorization: authHeader)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = effectiveMetadataTimeout(timeout)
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
    ///
    /// After all lists it looks again at one list of series, to see whether its dates are those of the request, and reads
    /// the first pages of the newest books. These fail without a gap, because the index has nothing of them.
    ///
    /// - Parameter reading: With `.changes`, a series is left out if each list of series that names it has a known entry
    ///   for it. The lists beside those of single series are read as always. The newest books are read right after the
    ///   root then, or not at all, and there is no second look at a list of series.
    /// - Parameter awaitForeground: Returns once the app may work, with how often it has had to stop. The crawl calls
    ///   it before each request, and a try without an answer during which that number changed does not count.
    /// - Parameter reportProgress: Called with each change, in order and from any thread. The requests wait for it, so
    ///   it has to return at once.
    /// - Parameter listsRead: Called with the number of lists read so far, the root included, each time that it grows, as
    ///   `reportProgress` is.
    /// - Parameter seriesFinished: Called with each series once its own list is read, in order and from any thread.
    ///   The crawl waits for it. A series that is not certain to be whole comes with the index alone. The index has all
    ///   of the books handed over, but a book can be in another series there, if only a list read later names its
    ///   series. The index can then lack a series, and its ID, that was handed over. It can also have more books or
    ///   libraries for one.
    /// - Parameter libraryToReadFirst: Called before each library, with requests for others under way. Returns the ID of
    ///   the one to read next, or `nil` for the next one in catalog order. The index is the same for any order, unless a
    ///   limit ends the crawl early or a list fails. Only `feedCount` and `seriesCount` can be higher, if two libraries
    ///   link to one list in different ways. A series of two libraries is handed over as the one read first names it, and
    ///   the index can have it under another name and ID.
    public func buildLibraryIndex(
        rootURL: URL,
        sourceID: String,
        authHeader: SourceAuthorization?,
        reading: OPDSReadingPlan = .everything,
        awaitForeground: @escaping @Sendable () async throws -> Int = { 0 },
        reportProgress: @escaping @Sendable (OPDSCrawlProgress) -> Void = { _ in },
        listsRead: @escaping @Sendable (Int) -> Void = { _ in },
        seriesFinished: (@Sendable (OPDSFinishedSeries) -> Void)? = nil,
        libraryToReadFirst: @escaping @Sendable () async -> String? = { nil }
    ) async throws -> OPDSLibraryIndex {
        let known: OPDSKnownCatalog? = if case .changes(let catalog) = reading { catalog } else { nil }
        var state = CrawlState(
            traffic: CrawlTraffic(
                maxRequestsToALinkedServer: Self.maxRequestsToALinkedServer,
                maxPauseInAll: maxPauseInAll,
                awaitForeground: awaitForeground,
                reportProgress: reportProgress,
                listsRead: listsRead
            ),
            handover: SeriesHandover(sourceID: sourceID, seriesFinished: seriesFinished),
            known: known
        )
        state.addOwnServer(of: rootURL)
        let times = state.traffic.times
        let progress = state.traffic.progress
        var isFinished = false
        defer {
            times.logSummary(
                outcome: isFinished ? "finished" : Task.isCancelled ? "cancelled" : "failed",
                missing: isFinished ? state.gaps.failedFeeds : nil
            )
        }
        let rootKey = Self.canonicalURLKey(rootURL)
        state.noteVisited(rootKey)
        state.noteRequest(for: rootURL)
        let root = try await fetchFeed(
            url: rootURL,
            isOnOwnServer: true,
            pauses: pauses(for: rootURL, isNeeded: true, state: state),
            authHeader: authHeader,
            traffic: state.traffic
        ).get()
        state.addOwnServer(of: root.baseURL)
        let rootBaseKey = Self.canonicalURLKey(root.baseURL)
        state.rootURLKeys = [rootKey, rootBaseKey]
        progress.noteRead(state.rootURLKeys)
        state.record(root, of: rootKey, seriesContext: nil)
        let links = try await crawlNextPagesAlone(
            after: root,
            at: rootURL,
            holdsSeries: CatalogList.holdsSeries(at: rootURL),
            authHeader: authHeader,
            state: &state
        )
        let linksOfRoot = root.links + links.navigation + links.groups.flatMap(\.navigation)
        var newBooks: [String: String] = [:]
        if let known, known.newestBooks != .ignore {
            let new = try await newBooksWithSeries(
                since: known,
                linkedFrom: linksOfRoot,
                groups: links.groups,
                sourceID: sourceID,
                authHeader: authHeader,
                state: &state
            )
            guard case .eachWithSeries(let found) = new else {
                isFinished = true
                return OPDSLibraryIndex(
                    series: [], volumes: [], editions: [], feedCount: state.requestedFeedCount, gaps: state.gaps,
                    outcome: .needsFullRead, listsNewBooks: new == .someWithoutSeries
                )
            }
            state.readAlso(Set(found.values))
            newBooks = found
        }
        let discovered = try await discoverRootLibraries(
            rootURL: rootURL,
            links: links,
            sourceID: sourceID,
            authHeader: authHeader,
            state: &state
        )
        progress.noteLibraries(discovered.libraries)
        state.handover.libraries = discovered.libraries
        var deferredSeriesHubs: [NavigationTarget] = []
        if !discovered.libraries.isEmpty {
            deferredSeriesHubs = setAsideRootListsAfterLibraryDiscovery(
                navigation: links.navigation,
                groups: links.groups,
                librariesGroupIndices: discovered.librariesGroupIndices,
                hubURLKeys: discovered.hubURLKeys,
                state: &state
            )
            let earlyRead = try await crawl(
                discovered.targets,
                depth: discovered.depth,
                parentSeriesContext: nil,
                parentFeedURLKeys: [],
                authHeader: authHeader,
                libraryToReadFirst: libraryToReadFirst,
                state: &state
            )
            if let earlyRead {
                try await crawlInCatalogOrder(
                    from: earlyRead, depth: discovered.depth, authHeader: authHeader, state: &state
                )
            }
            // A list that is still to be read can have the series that the next check looks for.
            try await readUnansweredAgain(authHeader: authHeader, state: &state)
            // When libraries only expose flat books (e.g. BookLore), crawl deferred root series hubs
            // to attach series grouping without dropping library membership.
            if state.hasFlatLibraryBooksWithoutSeries {
                try await crawl(
                    deferredSeriesHubs,
                    depth: 0,
                    parentSeriesContext: nil,
                    parentFeedURLKeys: [],
                    authHeader: authHeader,
                    state: &state
                )
                deferredSeriesHubs = []
            }
        } else if !discovered.fallbackHubFeeds.isEmpty,
                  !links.navigation.contains(where: {
                      isCrawlableNavigationLink($0) && Self.isSeriesHubLink($0) && !state.visitedURLs.contains(Self.canonicalURLKey($0.href))
                  })
        {
            setAsideOtherLists(
                navigation: links.navigation,
                groups: links.groups,
                depth: 0,
                namesSeries: true,
                state: &state
            )
            for hubFeed in discovered.fallbackHubFeeds {
                let hubTargets = selectNavigationTargets(
                    navigation: hubFeed.navigation,
                    groups: hubFeed.groups,
                    depth: 1,
                    namesSeries: true,
                    holdsSeries: CatalogList.holdsSeries(at: hubFeed.url),
                    state: &state
                )
                try await crawl(
                    hubTargets,
                    depth: 1,
                    parentSeriesContext: nil,
                    parentFeedURLKeys: [],
                    authHeader: authHeader,
                    state: &state
                )
            }
        } else {
            let targets = selectNavigationTargets(
                navigation: links.navigation,
                groups: links.groups,
                depth: 0,
                namesSeries: true,
                holdsSeries: CatalogList.holdsSeries(at: rootURL),
                state: &state
            )
            try await crawl(
                targets,
                depth: 0,
                parentSeriesContext: nil,
                parentFeedURLKeys: [],
                authHeader: authHeader,
                state: &state
            )
        }

        // Before the lists set aside, for the same reason that those come last.
        try await readUnansweredAgain(authHeader: authHeader, state: &state)
        repeat {
            // Last, because a series that such a list leads to is then already read under its own name.
            while let (depth, lists) = state.nextListsSetAside() {
                progress.noteLastLists()
                // Such a list can hold a part of a series, and nothing in it tells which.
                state.handover.seriesFinished = nil
                try await crawl(
                    lists,
                    depth: depth,
                    parentSeriesContext: nil,
                    parentFeedURLKeys: [],
                    authHeader: authHeader,
                    state: &state
                )
            }
            try await readUnansweredAgain(authHeader: authHeader, state: &state)
            // The first library with flat books can be one that was read only now.
            if state.gaps.readOutOfTurn, state.hasFlatLibraryBooksWithoutSeries {
                deferredSeriesHubs.forEach { state.setAside($0, depth: 0) }
                deferredSeriesHubs = []
            }
            // What was read again can have set more lists aside.
        } while state.hasListsSetAside
        state.countUnansweredAsFailed()

        // Another way may have led to a feed that was left out at first.
        state.gaps.reachedLimit = !state.beyondLimit.isSubset(of: state.visitedURLs)
        state.gaps.passedOverLists = state.hasCutOffGroup || !state.passedOver.isSubset(of: state.visitedURLs)
        state.gaps.limitedServers = state.serversAtLimit.union(state.serversKeptForLists).sorted()
        let hasReachedLimit = state.gaps.reachedLimit || !state.gaps.limitedServers.isEmpty
        let catalog = normalize(collected: state.collected, sourceID: sourceID)
        let lists = state.visitedURLs.union(state.beyondLimit).subtracting([rootKey, rootBaseKey])
        let addresses = lists.compactMap(URL.init(string:)).map { authHeader?.address(for: $0) ?? $0 }
        var datesAreOfTheRequest: Bool?
        var newestBooks: OPDSNewestBooks?
        // A crawl that a limit ended has asked for all that it may.
        if known == nil, !hasReachedLimit {
            datesAreOfTheRequest = try await lookAgainAtDates(authHeader: authHeader, state: &state)
            // A server that gave no answer to that look has stopped answering, and the crawl is to be saved.
            if state.datedList.map({ state.unansweredInARow(on: $0.address) == 0 }) ?? true {
                newestBooks = try await readNewestBooks(
                    linkedFrom: linksOfRoot,
                    groups: links.groups,
                    sourceID: sourceID,
                    authHeader: authHeader,
                    state: &state
                )
            }
        }
        isFinished = true
        return OPDSLibraryIndex(
            series: catalog.series,
            volumes: catalog.volumes,
            editions: catalog.editions,
            feedCount: state.requestedFeedCount,
            gaps: state.gaps,
            servers: Set(addresses.compactMap(WebOrigin.init)),
            libraries: discovered.libraries,
            seriesLibraryIDs: catalog.seriesLibraryIDs,
            // Of those that were read alone, it would read as if the source had no others.
            seriesCount: known == nil ? progress.seriesCount : nil,
            readings: state.readings(sourceID: sourceID),
            otherListCount: state.otherLists.count,
            hasReadAllLists: known == nil && !hasReachedLimit && !state.hasMissedOtherList,
            newestBooks: newestBooks,
            datesAreOfTheRequest: datesAreOfTheRequest,
            search: OPDSSearchSupport(rootFeed: root),
            outcome: known == nil ? .full : .changes,
            unchanged: state.unchangedEntries,
            namesAllSeries: !hasReachedLimit && !state.hasMissedOtherList && !state.gaps.passedOverLists,
            newBooks: newBooks,
            listsNewBooks: !newBooks.isEmpty,
            version: root.version,
            linksToNewestBooks: known == nil
                ? addressOfNewestBooks(linkedFrom: linksOfRoot, groups: links.groups) != nil : nil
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
        var libraryIDs: Set<String>
    }

    private struct DiscoveredLibraries {
        var libraries: [OPDSLibrary] = []
        var targets: [NavigationTarget] = []
        var librariesGroupIndices: Set<Int> = []
        var hubURLKeys: Set<String> = []
        var depth: Int = 0
        var fallbackHubFeeds: [(navigation: [OPDSLink], groups: [OPDSGroup], url: URL)] = []
    }

    /// How long the lists of one crawl took. No name, address or host goes into the log in the clear.
    private final class CrawlTimes: Sendable {
        private let started = ContinuousClock.now
        private let reads = OSAllocatedUnfairLock<(answered: [TimeInterval], unanswered: Int)>(initialState: ([], 0))
        /// The first and the last number of departures that the crawl has been told.
        private let departures = OSAllocatedUnfairLock<ClosedRange<Int>?>(initialState: nil)

        func noteDepartures(_ count: Int) {
            departures.withLock {
                $0 = min($0?.lowerBound ?? count, count)...max($0?.upperBound ?? count, count)
            }
        }

        func noteTry(_ url: URL, took: Duration, bytes: Int, number: Int) {
            OPDSAdapter.crawlLog.debug("""
                List \(url.path, privacy: .private(mask: .hash)), try \(number): \
                \(took / .seconds(1), format: .fixed(precision: 2)) s, \(bytes) bytes
                """)
        }

        func noteTryThatDoesNotCount(_ url: URL, number: Int) {
            OPDSAdapter.crawlLog.debug("""
                List \(url.path, privacy: .private(mask: .hash)), try \(number) does not count: the app left during it
                """)
        }

        /// Called once for each time that a list is read. `took` is the time of the last try, or `nil` when that
        /// got no answer.
        func noteRead(took: Duration?) {
            reads.withLock {
                if let took {
                    $0.answered.append(took / .seconds(1))
                } else {
                    $0.unanswered += 1
                }
            }
        }

        /// - Parameter missing: How many lists could not be read, each counted once. `nil` for a crawl that did not
        ///   get to its end, where nobody knows.
        func logSummary(outcome: String, missing: Int?) {
            let (answered, unanswered) = reads.withLock { $0 }
            let sorted = answered.sorted()
            let whole = started.duration(to: .now) / .seconds(1)
            // The time of the whole crawl includes waiting for the app, so say how often it left to explain a long one.
            let left = departures.withLock { $0.map { $0.upperBound - $0.lowerBound } ?? 0 }
            let end = missing.map { ", \($0) lists missing in the end" } ?? ""
            OPDSAdapter.crawlLog.notice("""
                Crawl \(outcome, privacy: .public): \(sorted.count + unanswered) reads took \(whole, format: .fixed(precision: 1)) s, \
                median \(sorted.isEmpty ? 0 : sorted[sorted.count / 2], format: .fixed(precision: 2)) s, \
                slowest \(sorted.last ?? 0, format: .fixed(precision: 2)) s, \(unanswered) reads without an answer, \
                the app left \(left) times\(end, privacy: .public)
                """)
        }
    }

    /// The requests of one crawl, server by server.
    private actor CrawlTraffic {
        nonisolated let times = CrawlTimes()
        nonisolated let progress: CrawlProgressCounter
        private nonisolated let foreground: @Sendable () async throws -> Int
        private let maxRequestsToALinkedServer: Int
        private var requestCounts: [String: Int] = [:]
        private var pauses: CrawlPauses

        init(
            maxRequestsToALinkedServer: Int,
            maxPauseInAll: TimeInterval,
            awaitForeground: @escaping @Sendable () async throws -> Int,
            reportProgress: @escaping @Sendable (OPDSCrawlProgress) -> Void,
            listsRead: @escaping @Sendable (Int) -> Void
        ) {
            foreground = awaitForeground
            progress = CrawlProgressCounter(report: reportProgress, listsRead: listsRead)
            self.maxRequestsToALinkedServer = maxRequestsToALinkedServer
            pauses = CrawlPauses(maxInAll: maxPauseInAll)
        }

        /// Returns once the app may work, with how often it has had to stop.
        nonisolated func awaitForeground() async throws -> Int {
            let departures = try await foreground()
            times.noteDepartures(departures)
            return departures
        }

        /// Waits while the app may not work or the server has asked for a pause, and returns how often the app has
        /// had to stop. Throws `ServerLimitReached` when the server has had all the requests it may get.
        func admitRequest(to url: URL, isOnOwnServer: Bool) async throws -> Int {
            var departures = try await awaitForeground()
            // The app can leave during a pause, and a server can ask for one while the app is away.
            while let end = pauses.end(for: WebOrigin(url)), end > .now {
                try await Task.sleep(until: end, clock: .continuous)
                departures = try await awaitForeground()
            }
            let host = OPDSAdapter.host(of: url)
            guard isOnOwnServer || requestCounts[host, default: 0] < maxRequestsToALinkedServer else {
                throw ServerLimitReached()
            }
            requestCounts[host, default: 0] += 1
            return departures
        }

        /// For a request that is sent again because the app left.
        func takeBackRequest(to url: URL) {
            requestCounts[OPDSAdapter.host(of: url), default: 0] -= 1
        }

        /// Returns whether the crawl can wait that long.
        func pause(_ url: URL, for seconds: TimeInterval) -> Bool {
            pauses.add(seconds, for: WebOrigin(url), at: .now)
        }
    }

    private struct ServerLimitReached: Error {}

    /// A list was not asked for, because the crawl had given up on its server.
    private struct ServerGivenUp: Error {}

    /// A list that got no answer, with its place in the catalog.
    private struct UnansweredList {
        /// Its series context is the one it had there, also when that came from the list above it.
        let target: NavigationTarget
        let level: Level

        /// What `crawl` needs to know of a list besides its target. Those that share it can be read together.
        struct Level: Hashable {
            let depth: Int
            let parentFeedURLKeys: [String]
        }
    }

    /// One time that the lists without an answer are read again, and whether another is worth its requests.
    ///
    /// Only the lists that it began with count. One that it finds is asked for in its place, and tells nothing yet of
    /// whether reading it again helps. The first list that a server given up on is asked for counts like any other. If
    /// the server is given up on again, the lists that it is not asked for cost nothing and do not count.
    private struct Round {
        private let lists: Set<String>
        private var asked = 0
        private(set) var read = 0

        init(lists: Set<String> = []) {
            self.lists = lists
        }

        mutating func noteAnswer(from list: String, isRead: Bool) {
            guard lists.contains(list) else { return }
            asked += 1
            if isRead { read += 1 }
        }

        /// A server that gives fewer than half of the lists would get many requests for each one that it gives.
        var isWorthAnother: Bool {
            read > 0 && 2 * read >= asked
        }
    }

    /// How many lists the levels under way are still to ask for. The limits have to leave room for them, because a page
    /// or a list below that took their place would leave out a whole list of the level.
    private struct Claims {
        private(set) var count = 0
        private var countByHost: [String: Int] = [:]

        func count(onServerOf url: URL) -> Int {
            countByHost[OPDSAdapter.host(of: url), default: 0]
        }

        mutating func add(_ url: URL) {
            count += 1
            countByHost[OPDSAdapter.host(of: url), default: 0] += 1
        }

        mutating func remove(_ url: URL) {
            count -= 1
            countByHost[OPDSAdapter.host(of: url), default: 0] -= 1
        }
    }

    /// The first page of a list of series, as it was when the crawl read it.
    private struct DatedList {
        let address: URL
        /// By the address of the series.
        let dates: [String: String]
        let read: ContinuousClock.Instant
    }

    private struct CrawlState {
        let traffic: CrawlTraffic
        /// `nil` for a crawl that reads everything.
        private let known: OPDSKnownCatalog?
        /// The addresses of the series to be read whether they changed or not.
        private var seriesToRead: Set<String>
        /// By address, whether any library so far has an entry for the series that is not known, or the series is to be read
        /// in any case. Empty for a crawl that reads everything.
        private var hasChangedEntry: [String: Bool] = [:]
        /// The series whose lists are not read because no entry of them changed, by address, each as the first list that
        /// names it leads to it. They count as visited, so that no other link reads them under another name.
        private var leftOut: [String: NavigationTarget] = [:]
        /// Behind a proxy, a server can write its own links with another scheme or port than the person
        /// typed, so only the host tells whose server it is.
        private var ownHosts: Set<String> = []
        var visitedURLs: Set<String> = []
        /// How many of the visited addresses have each path, so that one taken back leaves the path to the others.
        private var visitedBasePaths: [String: Int] = [:]
        /// Those that count as visited only because a level is still to ask for them.
        private var reservedURLs: Set<String> = []
        private(set) var claims = Claims()
        var rootURLKeys: Set<String> = []
        /// How often the crawl has asked for a feed, for `maxFeeds`. A feed that is read again counts again, because
        /// the limit is there to end any crawl.
        private(set) var fetchedFeedCount = 0
        /// The feeds asked for, each once, for `OPDSLibraryIndex.feedCount`. The wait until the next crawl follows from
        /// that, and a server that was slow this time does not make the catalog larger.
        private var requestedURLs: Set<String> = []
        var collected: [CollectedPublication] = []
        var collectedIndexByID: [String: Int] = [:]
        private var publicationIDsByFeedURL: [String: Set<String>] = [:]
        private var childFeedURLsByFeedURL: [String: Set<String>] = [:]
        private var pendingLibraryIDsByFeedURL: [String: Set<String>] = [:]
        private var recordedFeedURLs: Set<String> = []
        var hasLibrarySeriesStructure = false
        var gaps = OPDSCrawlGaps()
        var handover: SeriesHandover
        /// What the lists of series say of each series, once for each library, in the order of reading.
        private var seriesEntries: [OPDSSeriesEntry] = []
        /// The addresses of those, by library.
        private var entryAddresses: [String: Set<String>] = [:]
        /// What the lists of each series had. One of two libraries is read once.
        private var readSeries: [SeriesHandover.OpenSeries] = []
        /// The places of those by the address of the outermost list. Two addresses of one list have the same place, so
        /// that a list set aside and read later counts for both.
        private var placesOfReadSeries: [String: Int] = [:]
        /// The addresses of the lists that hold books and belong to no series.
        private(set) var otherLists: Set<String> = []
        /// Whether a list failed that is not of a single series, so that nobody knows what it leads to.
        private(set) var hasMissedOtherList = false
        /// The first list of series that has dates, to look at once more after the crawl.
        private(set) var datedList: DatedList?
        /// The addresses a limit kept the crawl from, and those it cannot follow.
        private(set) var beyondLimit: Set<String> = []
        private(set) var passedOver: Set<String> = []
        /// Whether a group showed only some of its entries and no way to the others.
        private(set) var hasCutOffGroup = false
        var serversAtLimit: Set<String> = []
        /// Linked servers that were not asked for a page or a list below, because the lists claimed on them need the
        /// rest of their requests. Those lists are still asked for, so these are not in `serversAtLimit`.
        private(set) var serversKeptForLists: Set<String> = []
        private var requestCountByHost: [String: Int] = [:]
        /// Lists that may only repeat what the crawl reads elsewhere, by depth.
        private var listsSetAside: [Int: [NavigationTarget]] = [:]
        private var unnamedListsSetAside: [Int: [NavigationTarget]] = [:]
        private var unansweredInARow: [WebOrigin?: Int] = [:]
        /// Lists of the source's own server to read again, in the order in which the crawl came to them.
        private(set) var unanswered: [UnansweredList] = []
        /// The addresses of those not yet being read again. They count as visited until then, so that no other
        /// link reads such a list under another name.
        private var unansweredURLs: Set<String> = []
        /// Why each of them got no answer the last time that it was asked for. One that never was has none.
        private var lostErrors: [String: any Error] = [:]
        /// The round of `readUnansweredAgain` that is under way, or else the last one.
        private(set) var round = Round()
        /// How many feeds were asked for when `readUnansweredAgain` last ended.
        private var feedCountAfterReadingAgain: Int?
        private var keepsAnswers = false
        /// What each list and page gave since the first library that was read early, also a failure, for
        /// `crawlInCatalogOrder`. That takes each out as it comes to the list, which costs no request then.
        private var keptAnswers: [String: Result<OPDSFeed, any Error>] = [:]

        init(traffic: CrawlTraffic, handover: SeriesHandover, known: OPDSKnownCatalog?) {
            self.traffic = traffic
            self.handover = handover
            self.known = known
            seriesToRead = known?.alsoRead ?? []
        }

        var requestedFeedCount: Int { requestedURLs.count }

        mutating func noteRequest(for url: URL) {
            fetchedFeedCount += 1
            requestCountByHost[OPDSAdapter.host(of: url), default: 0] += 1
            requestedURLs.insert(OPDSAdapter.canonicalURLKey(url))
        }

        mutating func addOwnServer(of url: URL) {
            ownHosts.insert(OPDSAdapter.host(of: url))
        }

        func isOnOwnServer(_ url: URL) -> Bool {
            ownHosts.contains(OPDSAdapter.host(of: url))
        }

        @discardableResult
        mutating func noteVisited(_ key: String) -> Bool {
            // One that another address led to is read, even if its level never gets to ask for it.
            reservedURLs.remove(key)
            let inserted = visitedURLs.insert(key).inserted
            if inserted, let basePath = OPDSAdapter.basePathKey(of: key) {
                visitedBasePaths[basePath, default: 0] += 1
            }
            return inserted
        }

        /// Marks a list as visited that a level will ask for. Returns `false` if it was visited before.
        mutating func reserve(_ url: URL) -> Bool {
            let key = OPDSAdapter.canonicalURLKey(url)
            // Not left to `noteVisited`, which would take a second link to a reserved list for a sign that it was read.
            guard !visitedURLs.contains(key) else { return false }
            noteVisited(key)
            reservedURLs.insert(key)
            if !hasKeptAnswer(from: url) { claims.add(url) }
            return true
        }

        /// Undoes `reserve` for these lists of the outermost level, which are then the only ones that can have claims.
        mutating func takeBackReservations(of lists: [URL]) {
            for key in lists.map(OPDSAdapter.canonicalURLKey) {
                reservedURLs.remove(key)
                takeBackVisit(of: key)
            }
            claims = Claims()
        }

        mutating func startKeepingAnswers() {
            keepsAnswers = true
        }

        mutating func keep(_ answer: Result<OPDSFeed, any Error>, from url: URL) {
            if keepsAnswers { keptAnswers[OPDSAdapter.canonicalURLKey(url)] = answer }
        }

        func hasKeptAnswer(from url: URL) -> Bool {
            !keptAnswers.isEmpty && keptAnswers[OPDSAdapter.canonicalURLKey(url)] != nil
        }

        mutating func takeKeptAnswer(from url: URL) -> Result<OPDSFeed, any Error>? {
            guard !keptAnswers.isEmpty else { return nil }
            let key = OPDSAdapter.canonicalURLKey(url)
            guard let answer = keptAnswers.removeValue(forKey: key) else { return nil }
            reservedURLs.remove(key)
            return answer
        }

        mutating func dropKeptAnswers() {
            keptAnswers = [:]
        }

        /// Takes back all that was recorded since `start`. What the servers were asked for stays counted, and what is
        /// known of them stays known.
        ///
        /// All that the readings are made of is taken back too: the entries, the books of each series and the lists that it
        /// set aside, the places of the series by address, the lists beside the series, whether one of those was missed,
        /// and the list with dates. The second way through the libraries notes it again, so that none of it depends on the
        /// library that was read first. The places of the books hold only for the `collected` of the same way.
        ///
        /// Which series changed and which were left out is taken back as well. What is known of the catalog is the same for
        /// both ways, so the second leaves out the same series. One that only a later library has a changed entry for then
        /// gets the name that the first library has for it, as in a full read.
        mutating func goBack(to start: CrawlState) {
            var state = start
            state.keptAnswers = keptAnswers
            // The series that were handed over stay so.
            state.handover = handover
            state.handover.takeBackMissingLists(to: start.handover)
            state.fetchedFeedCount = fetchedFeedCount
            state.requestedURLs = requestedURLs
            state.requestCountByHost = requestCountByHost
            state.serversAtLimit = serversAtLimit
            // Nothing else tells that a list was refused whose kept answer is that refusal.
            state.serversKeptForLists = serversKeptForLists
            state.unansweredInARow = unansweredInARow
            self = state
        }

        /// For a reserved list whose turn has come, whether or not its server is asked for it.
        mutating func takeUpReservation(of url: URL) {
            reservedURLs.remove(OPDSAdapter.canonicalURLKey(url))
            claims.remove(url)
        }

        /// For a reserved list that `maxFeeds` keeps the crawl from. If it stayed visited, the limit would go
        /// unreported.
        mutating func cutOffReservation(of url: URL) {
            let key = OPDSAdapter.canonicalURLKey(url)
            claims.remove(url)
            leaveBeyondLimit([key])
            if reservedURLs.remove(key) != nil { takeBackVisit(of: key) }
        }

        mutating func leaveBeyondLimit(_ keys: [String]) {
            beyondLimit.formUnion(keys)
            handover.noteGap()
        }

        /// For a link that the crawl cannot follow. Another way can have led to the list at its address.
        mutating func passOver(_ url: URL) {
            let key = OPDSAdapter.canonicalURLKey(url)
            passedOver.insert(key)
            if visitedURLs.contains(key) { noteGapIfNotRead(url) } else { handover.noteGap() }
        }

        mutating func noteCutOffGroup() {
            hasCutOffGroup = true
            handover.noteGap()
        }

        mutating func takeBackVisit(of key: String) {
            guard visitedURLs.remove(key) != nil else { return }
            if let basePath = OPDSAdapter.basePathKey(of: key), let count = visitedBasePaths[basePath] {
                visitedBasePaths[basePath] = count > 1 ? count - 1 : nil
            }
        }

        func hasVisitedBasePath(of url: URL) -> Bool {
            guard let basePath = OPDSAdapter.basePathKey(of: url.absoluteString) else { return false }
            return visitedBasePaths[basePath] != nil
        }

        mutating func recordChildFeed(childKeys: [String], underParentKeys parentKeys: [String]) {
            for parent in parentKeys where !rootURLKeys.contains(parent) {
                childFeedURLsByFeedURL[parent, default: []].formUnion(childKeys)
            }
        }

        func hasFinishedRecording(_ url: URL) -> Bool {
            recordedFeedURLs.contains(OPDSAdapter.canonicalURLKey(url))
        }

        mutating func recordPendingLibraryMembership(forURL url: URL, libraryID: String) {
            let key = OPDSAdapter.canonicalURLKey(url)
            guard !rootURLKeys.contains(key) else { return }
            pendingLibraryIDsByFeedURL[key, default: []].insert(libraryID)
        }

        mutating func takePendingLibraryIDs(for keys: [String]) -> Set<String> {
            var result: Set<String> = []
            for key in keys {
                if let pending = pendingLibraryIDsByFeedURL.removeValue(forKey: key) {
                    result.formUnion(pending)
                }
            }
            return result
        }

        mutating func markFeedRecorded(_ keys: [String]) {
            recordedFeedURLs.formUnion(keys)
        }

        /// Credits `libraryID` to every publication collected from `url` and its first-visit descendants
        /// without re-fetching an already visited feed.
        mutating func recordLibraryMembership(forURL url: URL, libraryID: String) {
            let startKey = OPDSAdapter.canonicalURLKey(url)
            guard !rootURLKeys.contains(startKey) else { return }
            var stack = [startKey]
            var seen: Set<String> = []
            while let key = stack.popLast() {
                guard !rootURLKeys.contains(key), seen.insert(key).inserted else { continue }
                if let pubIDs = publicationIDsByFeedURL[key] {
                    for pubID in pubIDs {
                        if let index = collectedIndexByID[pubID] {
                            collected[index].libraryIDs.insert(libraryID)
                        }
                    }
                }
                // One that was left out can still be read, if another library has a changed entry for it.
                if unansweredURLs.contains(key) || leftOut[key] != nil {
                    pendingLibraryIDsByFeedURL[key, default: []].insert(libraryID)
                }
                if let children = childFeedURLsByFeedURL[key] {
                    stack.append(contentsOf: children)
                }
            }
        }

        /// For a link to a list that the crawl came to before, which it does not read a second time.
        mutating func noteLinkToVisited(_ url: URL, from libraryID: String?) {
            noteGapIfNotRead(url)
            if let libraryID { recordLibraryMembership(forURL: url, libraryID: libraryID) }
        }

        /// For a list or page that the open series leads to, also by a link that the crawl cannot follow, and that was
        /// visited before. The series lacks its books if it was not read then, because it got no answer, failed or was
        /// refused.
        mutating func noteGapIfNotRead(_ url: URL) {
            let key = OPDSAdapter.canonicalURLKey(url)
            if isUnanswered(key) || handover.isMissing(key) { handover.noteGap() }
        }

        /// Keeps a list of the source's own server that got no answer, or was not asked for because the crawl
        /// had given up on that server. Returns `false` for any other result, which is final.
        mutating func keepIfUnanswered(
            _ list: NavigationTarget,
            depth: Int,
            parentFeedURLKeys: [String],
            result: Result<OPDSFeed, any Error>
        ) -> Bool {
            guard case .failure(let error) = result, isOnOwnServer(list.url) else { return false }
            let isSkipped = error is ServerGivenUp
            guard isSkipped || OPDSCrawlGaps.isLostConnection(error) else { return false }
            let key = OPDSAdapter.canonicalURLKey(list.url)
            if !isSkipped { lostErrors[key] = error }
            var target = list
            // One that no longer has its series around it when it is read again would pass for the whole of it.
            if handover.openSeries != nil { target.isPartOfSeries = true }
            handover.noteGap()
            unanswered.append(UnansweredList(
                target: target,
                level: UnansweredList.Level(depth: depth, parentFeedURLKeys: parentFeedURLKeys)
            ))
            unansweredURLs.insert(key)
            // A library that leads to the list above has to reach this one too.
            recordChildFeed(childKeys: [key], underParentKeys: parentFeedURLKeys)
            return true
        }

        func isUnanswered(_ key: String) -> Bool {
            unansweredURLs.contains(key)
        }

        /// The caller has to hand each of these lists to `crawl`, which keeps or counts it again.
        mutating func beginRound() -> [UnansweredList] {
            defer { unanswered = [] }
            round = Round(lists: Set(unanswered.map { OPDSAdapter.canonicalURLKey($0.target.url) }))
            return unanswered
        }

        /// Lets `crawl` read these lists though it came to them before.
        mutating func reopen(_ lists: [NavigationTarget]) {
            let keys = lists.map { OPDSAdapter.canonicalURLKey($0.url) }
            keys.forEach { takeBackVisit(of: $0) }
            unansweredURLs.subtract(keys)
        }

        mutating func countUnansweredAsFailed() {
            gaps.failedFeeds += unanswered.count
            if unanswered.contains(where: { !$0.target.isOfSeries }) { hasMissedOtherList = true }
            for list in unanswered { handover.noteMissing(OPDSAdapter.canonicalURLKey(list.target.url)) }
            // One that was never asked for can be missing because of what the server answered to others.
            if let error = unanswered.compactMap({ lostErrors[OPDSAdapter.canonicalURLKey($0.target.url)] }).first {
                gaps.failureReason = gaps.failureReason ?? OPDSCrawlGaps.reason(for: error)
            }
            unanswered = []
            unansweredURLs = []
        }

        /// Whether the libraries list books and no series, so that only the lists of all series can tell those.
        ///
        /// Such a book can have a series context all the same, from a list set aside that was read before its library.
        var hasFlatLibraryBooksWithoutSeries: Bool {
            !hasLibrarySeriesStructure && collected.contains { !$0.libraryIDs.isEmpty && $0.publication.series == nil }
        }

        /// Whether a list was asked for since `readUnansweredAgain` last ended.
        var hasAskedSinceReadingAgain: Bool {
            fetchedFeedCount != feedCountAfterReadingAgain
        }

        mutating func noteEndOfReadingAgain() {
            feedCountAfterReadingAgain = fetchedFeedCount
        }

        /// - Parameter list: The address of the list that this is the first or a later page of.
        mutating func record(
            _ feed: OPDSFeed,
            of list: String,
            seriesContext: SeriesContext?,
            libraryIDs: Set<String> = [],
            attributingToFeedKeys feedKeys: [String] = []
        ) {
            let holdsBooks = !feed.publications.isEmpty || feed.groups.contains { !$0.publications.isEmpty }
            if holdsBooks, handover.openSeries == nil { otherLists.insert(list) }
            // After a redirect, a link to the new address leads to what was just read.
            noteVisited(OPDSAdapter.canonicalURLKey(feed.baseURL))
            gaps.unreadableItems += feed.unreadableItemCount
            if feed.unreadableItemCount > 0 { handover.noteGap() }
            for publication in feed.publications {
                record(publication, seriesContext: seriesContext, libraryIDs: libraryIDs, attributingToFeedKeys: feedKeys)
            }
            for group in feed.groups {
                for publication in group.publications {
                    record(publication, seriesContext: seriesContext, libraryIDs: libraryIDs, attributingToFeedKeys: feedKeys)
                }
            }
        }

        mutating func setAside(_ list: NavigationTarget, depth: Int) {
            var list = list
            if let series = handover.openSeries {
                list.seriesThatSetItAside = series.address
                handover.noteSetAside(OPDSAdapter.canonicalURLKey(list.url))
            }
            if list.namesSeries {
                listsSetAside[depth, default: []].append(list)
            } else {
                unnamedListsSetAside[depth, default: []].append(list)
            }
        }

        var hasListsSetAside: Bool {
            !listsSetAside.isEmpty || !unnamedListsSetAside.isEmpty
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

        /// Notes what a list of series says of each. One inside a series is no list of others.
        mutating func noteEntries(_ links: [OPDSLink], in library: String?) {
            guard handover.openSeries == nil else { return }
            let libraryID = library ?? ""
            for link in links {
                let address = OPDSAdapter.canonicalURLKey(link.href)
                guard entryAddresses[libraryID, default: []].insert(address).inserted else { continue }
                let entry = OPDSSeriesEntry(
                    libraryID: libraryID,
                    address: address,
                    title: (link.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                    updated: known?.datesAreOfTheRequest == true ? nil : link.updated,
                    count: link.listedCount
                )
                seriesEntries.append(entry)
                if let known, hasChangedEntry[address] != true {
                    hasChangedEntry[address] = seriesToRead.contains(address) || !known.entries.contains(entry)
                }
            }
        }

        mutating func readAlso(_ series: Set<String>) {
            seriesToRead.formUnion(series)
        }

        /// Whether a list of series named the series at this address, and all that did so far have a known entry for it.
        func isUnchanged(_ address: String) -> Bool {
            hasChangedEntry[address] == false
        }

        /// Notes a series that is not read. It counts as visited, because another link to its list would have it read after
        /// all, and maybe under a name that is not that of the series.
        ///
        /// - Parameter parentKeys: The addresses of the list that names the series, and of the list above that.
        mutating func leaveOut(_ series: NavigationTarget, underParentKeys parentKeys: [String]) {
            let key = OPDSAdapter.canonicalURLKey(series.url)
            leftOut[key] = series
            noteVisited(key)
            // A library that leads to the list has to reach this series too, if another one has it read.
            if series.activeLibraryID != nil { recordChildFeed(childKeys: [key], underParentKeys: parentKeys) }
        }

        /// For a series that a list has a changed entry for. If an earlier list had it left out, it is no longer, and this
        /// returns it as that list leads to it, because the first list names a series. It counts as visited until the caller
        /// takes that back.
        mutating func takeUpLeftOut(at address: String) -> NavigationTarget? {
            isUnchanged(address) ? nil : leftOut.removeValue(forKey: address)
        }

        var unchangedEntries: Set<OPDSSeriesEntry> {
            Set(seriesEntries.filter(isLeftOut))
        }

        private func isLeftOut(_ entry: OPDSSeriesEntry) -> Bool {
            leftOut[entry.address] != nil && known?.entries.contains(entry) == true
        }

        /// - Parameter addresses: The one that was asked for, and the one that it redirected to. A list that was read by
        ///   one of them before is the same one, and its later pages were not read a second time.
        ///
        /// The books of a list that a series set aside count for that series as well.
        mutating func noteReadSeries(_ series: SeriesHandover.OpenSeries, at addresses: [String]) {
            let place = addresses.compactMap { placesOfReadSeries[$0] }.first ?? readSeries.count
            if place == readSeries.count { readSeries.append(series) } else { readSeries[place].formUnion(series) }
            for address in addresses { placesOfReadSeries[address] = place }
            if let outer = placesOfReadSeries[series.address], outer != place { readSeries[outer].formUnion(series) }
        }

        /// Whether all that the lists of a series lead to was read. A list set aside can fail, or a limit can end the
        /// crawl before it, when the series is long closed.
        private func isWhole(_ series: SeriesHandover.OpenSeries) -> Bool {
            !series.hasGap && series.listsSetAside.allSatisfy { visitedURLs.contains($0) && !handover.isMissing($0) }
        }

        func readings(sourceID: String) -> [OPDSSeriesReading] {
            seriesEntries.filter { !isLeftOut($0) }.map { entry in
                let series = placesOfReadSeries[entry.address].map { readSeries[$0] }
                let books = (series?.books ?? []).map { collected[$0].publication }
                return OPDSSeriesReading(
                    entry: entry,
                    volumeIDs: Set(books.map { OPDSAdapter.volumeID(of: $0, sourceID: sourceID) }),
                    isWhole: series.map(isWhole) ?? false
                )
            }
        }

        /// - Parameter series: Those on the first page of the list at this address.
        mutating func noteListOfSeries(_ series: [OPDSLink], at address: URL) {
            guard datedList == nil, handover.openSeries == nil else { return }
            let dates = OPDSAdapter.dates(of: series)
            // The time is that of now, which is after the answer, so that the second look comes late enough.
            if !dates.isEmpty { datedList = DatedList(address: address, dates: dates, read: .now) }
        }

        /// Counts a list or page that could not be read.
        mutating func noteFailedList(isOfSeries: Bool = false) {
            gaps.failedFeeds += 1
            if !isOfSeries, handover.openSeries == nil { hasMissedOtherList = true }
        }

        /// The feed, or `nil` once its failure is noted.
        ///
        /// - Parameter isOfSeries: Whether the list is known to be of a single series, also when none is open.
        mutating func unlessFailed(
            _ result: Result<OPDSFeed, any Error>, from url: URL, isOfSeries: Bool = false
        ) -> OPDSFeed? {
            if case .failure = result { handover.noteMissing(OPDSAdapter.canonicalURLKey(url)) }
            switch result {
            case .success(let feed):
                return feed
            case .failure(is ServerLimitReached):
                return nil
            case .failure(is ServerGivenUp):
                noteFailedList(isOfSeries: isOfSeries)
                return nil
            case .failure(let error):
                noteFailedList(isOfSeries: isOfSeries)
                let linkedServer = isOnOwnServer(url) ? nil : WebOrigin(url)
                gaps.failureReason = gaps.failureReason ?? OPDSCrawlGaps.reason(for: error, linkedServer: linkedServer)
                return nil
            }
        }

        /// Counts by server, so that a linked catalog that is down does not end the crawl of the source.
        mutating func noteAnswer(_ result: Result<OPDSFeed, any Error>, from url: URL) {
            let key = OPDSAdapter.canonicalURLKey(url)
            if case .failure(is ServerLimitReached) = result {
                fetchedFeedCount -= 1
                requestCountByHost[OPDSAdapter.host(of: url), default: 0] -= 1
                requestedURLs.remove(key)
                serversAtLimit.insert(OPDSAdapter.host(of: url))
            } else if case .failure(let error) = result, OPDSAdapter.isServerUnavailable(error) {
                unansweredInARow[WebOrigin(url), default: 0] += 1
            } else {
                unansweredInARow[WebOrigin(url)] = 0
            }
            if case .success(let feed) = result {
                traffic.progress.noteRead([key, OPDSAdapter.canonicalURLKey(feed.baseURL)])
                lostErrors[key] = nil
                round.noteAnswer(from: key, isRead: true)
            } else {
                round.noteAnswer(from: key, isRead: false)
            }
        }

        /// Lets the crawl ask a server that it has given up on for one list, with one try. If that fails in a way
        /// that `isServerUnavailable` counts, such as no answer, 401 or 503, the server is given up on again.
        mutating func allowOneMoreList(on url: URL) {
            unansweredInARow[WebOrigin(url)] = OPDSAdapter.maxUnansweredInARow - 1
        }

        func unansweredInARow(on url: URL) -> Int {
            unansweredInARow[WebOrigin(url), default: 0]
        }

        func hasGivenUp(on url: URL) -> Bool {
            unansweredInARow(on: url) >= OPDSAdapter.maxUnansweredInARow
        }

        func isAtLimit(_ url: URL) -> Bool {
            serversAtLimit.contains(OPDSAdapter.host(of: url))
        }

        /// Whether a server can be asked for this and still for all the lists claimed on it. Where none are claimed,
        /// `admitRequest` alone decides, which knows what the server was really asked for.
        mutating func leavesRoom(for claims: Claims, askingFor url: URL) -> Bool {
            let claimed = claims.count(onServerOf: url)
            guard claimed > 0, !isOnOwnServer(url) else { return true }
            let host = OPDSAdapter.host(of: url)
            guard requestCountByHost[host, default: 0] + claimed < OPDSAdapter.maxRequestsToALinkedServer else {
                serversKeptForLists.insert(host)
                return false
            }
            return true
        }

        mutating func record(
            _ publication: OPDSPublication,
            seriesContext: SeriesContext?,
            libraryIDs: Set<String> = [],
            attributingToFeedKeys feedKeys: [String] = []
        ) {
            let key = publication.id
            handover.noteBook(at: collectedIndexByID[key] ?? collected.count)
            if let existingIndex = collectedIndexByID[key] {
                collected[existingIndex] = merge(
                    existing: collected[existingIndex],
                    incoming: CollectedPublication(
                        publication: publication,
                        seriesContext: seriesContext,
                        libraryIDs: libraryIDs
                    )
                )
            } else {
                collectedIndexByID[key] = collected.count
                collected.append(CollectedPublication(
                    publication: publication,
                    seriesContext: seriesContext,
                    libraryIDs: libraryIDs
                ))
            }
            // Only library-scoped crawls revisit shared series URLs, so skip tracking on flat catalogs.
            if !libraryIDs.isEmpty {
                if publication.series != nil || seriesContext != nil {
                    hasLibrarySeriesStructure = true
                }
                for feedKey in feedKeys where !rootURLKeys.contains(feedKey) {
                    publicationIDsByFeedURL[feedKey, default: []].insert(key)
                }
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
                seriesContext: existing.seriesContext ?? incoming.seriesContext,
                libraryIDs: existing.libraryIDs.union(incoming.libraryIDs)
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

    /// The pauses before each further try for a list, chosen as it is asked for. A linked server gets no
    /// further try, so that it keeps no list of the source's own waiting.
    private func pauses(for url: URL, isNeeded: Bool, state: CrawlState) -> [Duration] {
        guard state.isOnOwnServer(url) else { return [] }
        return patience.pauses(isNeeded: isNeeded, unansweredInARow: state.unansweredInARow(on: url))
    }

    /// Fetches a feed for the crawl, which can go on without it. Throws only when the crawl is cancelled.
    ///
    /// Tries that got no answer and waits that the server asked for are counted apart, so that neither
    /// uses up the other. A try that got no answer because the app left counts as none.
    ///
    /// - Parameter waitsIfAsked: Whether a server that asks for a wait is asked again after it.
    private func fetchFeed(
        url: URL,
        isOnOwnServer: Bool,
        pauses: [Duration],
        waitsIfAsked: Bool = true,
        authHeader: SourceAuthorization?,
        traffic: CrawlTraffic
    ) async throws -> Result<OPDSFeed, any Error> {
        var tries = 0
        var unanswered = 0
        var turnedAway = 0
        while true {
            try Task.checkCancellation()
            tries += 1
            var started = ContinuousClock.now
            var departures = 0
            do {
                departures = try await traffic.admitRequest(to: url, isOnOwnServer: isOnOwnServer)
                started = .now
                let (data, response) = try await requestFeed(
                    url: url,
                    authHeader: authHeader,
                    allowCookies: true,
                    timeout: tries == 1 ? metadataTimeout : max(metadataTimeout, Self.laterTryTimeout)
                )
                if isOnOwnServer { traffic.progress.noteAnswer() }
                let took = started.duration(to: .now)
                traffic.times.noteTry(url, took: took, bytes: data.count, number: tries)
                if isOnOwnServer, waitsIfAsked, let seconds = Self.pause(askedForBy: response) {
                    let canWait = await traffic.pause(url, for: seconds)
                    turnedAway += 1
                    // The try after the first wait can come too early, because the server rounds or wants more than `maxPause`.
                    if canWait, turnedAway == 1 || (turnedAway == 2 && seconds > 0) { continue }
                }
                traffic.times.noteRead(took: took)
                return .success(try readFeed(data, response: response, requestedURL: url).feed)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw error
            } catch {
                // A linked server that is gone would be so the next time too.
                let isLost = OPDSCrawlGaps.isLostConnection(error, isLinkedServer: !isOnOwnServer)
                if isLost || error is URLError {
                    traffic.times.noteTry(url, took: started.duration(to: .now), bytes: 0, number: tries)
                    if isLost {
                        // The system drops the connections of a suspended app, which says nothing about the server.
                        if try await traffic.awaitForeground() != departures {
                            traffic.times.noteTryThatDoesNotCount(url, number: tries)
                            await traffic.takeBackRequest(to: url)
                            tries -= 1
                            continue
                        }
                        if isOnOwnServer { traffic.progress.noteNoAnswer() }
                        // A slow server may answer the next time. A linked one has no pauses.
                        if unanswered < pauses.count {
                            try await patience.pause(pauses[unanswered])
                            unanswered += 1
                            continue
                        }
                    }
                    traffic.times.noteRead(took: nil)
                } else if error is ForeignServerRefusal {
                    // The server answered, only with a refusal.
                    if isOnOwnServer { traffic.progress.noteAnswer() }
                    let took = started.duration(to: .now)
                    traffic.times.noteTry(url, took: took, bytes: 0, number: tries)
                    traffic.times.noteRead(took: took)
                }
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
    ///
    /// - Parameter list: The list that these are pages of, as whose part a page without an answer can be read
    ///   again. `nil` when all else depends on what the pages link to, so that such a page counts as failed.
    /// - Parameter address: Where the first page was asked for.
    /// - Parameter holdsSeries: Whether each list in a feed without a `list` is a series, for the progress.
    /// - Parameter requests: Those of the level that the feed is in, beside which its pages are asked for.
    private func crawlNextPages(
        after firstPage: OPDSFeed,
        at address: URL,
        of list: (target: NavigationTarget, depth: Int)?,
        holdsSeries: Bool = false,
        libraryIDs: Set<String> = [],
        attributingToFeedKeys feedKeys: [String] = [],
        parentFeedURLKeys: [String] = [],
        requests: inout LevelRequests,
        group: inout LevelRequests.Group,
        state: inout CrawlState
    ) async throws -> (navigation: [OPDSLink], groups: [OPDSGroup]) {
        var navigation = firstPage.navigation
        var groups = firstPage.groups
        var nextURL = firstPage.nextURL
        var pagesFetched = 1
        // Pages can repeat each other, so that a sum would be larger than the number of series listed afterwards.
        var seriesFound: Set<String> = []
        @discardableResult
        func noteSeriesFound(on page: OPDSFeed) -> [OPDSLink] {
            guard list?.target.isInSeries != true else { return [] }
            let series = seriesLinks(
                navigation: page.navigation,
                groups: page.groups,
                holdsSeries: list?.target.holdsSeries ?? holdsSeries,
                activeLibraryID: list?.target.activeLibraryID,
                isLibraryRoot: list?.target.isLibraryRoot ?? false,
                ownKeys: feedKeys + parentFeedURLKeys,
                state: state
            )
            seriesFound.formUnion(series.map { Self.canonicalURLKey($0.href) })
            state.traffic.progress.noteFound(seriesFound.count)
            return series
        }
        state.noteListOfSeries(noteSeriesFound(on: firstPage), at: address)
        let listKey = list?.target.listKey ?? Self.canonicalURLKey(address)

        // A page that was read before closes a circle.
        while let pageURL = nextURL, !state.visitedURLs.contains(Self.canonicalURLKey(pageURL)) {
            // First, because with the answers that this waits for the crawl can give up on the server.
            try await requests.makeRoomForAPage(in: &group, state: &state)
            let isWithinLimit = state.hasKeptAnswer(from: pageURL)
                || state.fetchedFeedCount + state.claims.count < maxFeeds
            guard pagesFetched < maxPagesPerFeed, isWithinLimit else {
                state.leaveBeyondLimit([Self.canonicalURLKey(pageURL)])
                break
            }
            let pageKey = Self.canonicalURLKey(pageURL)
            state.noteVisited(pageKey)
            let result: Result<OPDSFeed, any Error>
            if let answer = state.takeKeptAnswer(from: pageURL) {
                // Nothing here waits for a request, which would end with the crawl.
                try Task.checkCancellation()
                pagesFetched += 1
                result = answer
            } else if state.hasGivenUp(on: pageURL) {
                result = .failure(ServerGivenUp())
            } else {
                if state.isAtLimit(pageURL) || !state.leavesRoom(for: state.claims, askingFor: pageURL) {
                    state.handover.noteMissing(pageKey)
                    break
                }
                state.noteRequest(for: pageURL)
                pagesFetched += 1
                result = try await requests.page(at: pageURL, in: &group, state: &state)
                state.noteAnswer(result, from: pageURL)
            }
            state.keep(result, from: pageURL)
            // Read by itself, a page is judged without the others. That makes no difference after pages that link to
            // nothing, nor for the links in a list of series, where each is one. Only a group that is a shelf can then
            // be read, which the links of the other pages would rule out. After a group it does make a difference,
            // because a group can continue on this page.
            if case (var target, let depth)? = list, groups.isEmpty, target.holdsSeries || navigation.isEmpty {
                target.url = pageURL
                target.listOfLaterPage = listKey
                if state.keepIfUnanswered(target, depth: depth, parentFeedURLKeys: feedKeys, result: result) { break }
            }
            guard let page = state.unlessFailed(result, from: pageURL) else { break }
            let pageFeedKeys = feedKeys + [pageKey, Self.canonicalURLKey(page.baseURL)]
            state.record(
                page,
                of: listKey,
                seriesContext: list?.target.seriesContext,
                libraryIDs: libraryIDs,
                attributingToFeedKeys: pageFeedKeys
            )
            navigation.append(contentsOf: page.navigation)
            groups.append(contentsOf: page.groups)
            noteSeriesFound(on: page)
            nextURL = page.nextURL
        }
        // The loop also ends at a page that another list led to before.
        if let nextURL { state.noteGapIfNotRead(nextURL) }
        return (navigation, groups)
    }

    /// For a feed that is read before all levels, so that no list is asked for beside its pages.
    private func crawlNextPagesAlone(
        after firstPage: OPDSFeed,
        at address: URL,
        holdsSeries: Bool = false,
        authHeader: SourceAuthorization?,
        state: inout CrawlState
    ) async throws -> (navigation: [OPDSLink], groups: [OPDSGroup]) {
        try await withThrowingTaskGroup(of: LevelRequests.Answer.self) { group in
            var requests = LevelRequests(lists: [], adapter: self, authHeader: authHeader, state: &state)
            return try await crawlNextPages(
                after: firstPage,
                at: address,
                of: nil,
                holdsSeries: holdsSeries,
                requests: &requests,
                group: &group,
                state: &state
            )
        }
    }

    /// Where a crawl came to read the first library out of catalog order.
    private struct EarlyRead {
        /// As it was before that, with none of these libraries reserved.
        let state: CrawlState
        /// Those that were still to be read, in catalog order.
        let libraries: [NavigationTarget]
    }

    /// Goes through the libraries again from where the first was read early, now in catalog order and with the answers
    /// kept since then. The first list that leads to a book decides on its series, cover and libraries, so only this makes
    /// the index the same for any order of reading.
    private func crawlInCatalogOrder(
        from earlyRead: EarlyRead,
        depth: Int,
        authHeader: SourceAuthorization?,
        state: inout CrawlState
    ) async throws {
        state.goBack(to: earlyRead.state)
        // The handover still has to know which series is open, or a part of one that is read again later would pass for
        // the whole of it.
        let seriesFinished = state.handover.seriesFinished
        if seriesFinished != nil { state.handover.seriesFinished = { _ in } }
        state.traffic.progress.setSilent(true)
        try await crawl(
            earlyRead.libraries,
            depth: depth,
            parentSeriesContext: nil,
            parentFeedURLKeys: [],
            authHeader: authHeader,
            state: &state
        )
        state.traffic.progress.setSilent(false)
        state.handover.seriesFinished = seriesFinished
        state.dropKeptAnswers()
    }

    /// - Parameter libraryToReadFirst: As in `buildLibraryIndex`, for the level of the libraries.
    /// - Returns: Where the first library was read out of catalog order, or `nil` if none was.
    @discardableResult
    private func crawl(
        _ children: [NavigationTarget],
        depth: Int,
        parentSeriesContext: SeriesContext?,
        parentFeedURLKeys: [String],
        authHeader: SourceAuthorization?,
        libraryToReadFirst: (@Sendable () async -> String?)? = nil,
        state: inout CrawlState
    ) async throws -> EarlyRead? {
        state.traffic.progress.noteEndOfFinding()
        guard !children.isEmpty else {
            return nil
        }
        guard depth < maxDepth else {
            state.leaveBeyondLimit(children.map { Self.canonicalURLKey($0.url) })
            return nil
        }

        return try await withThrowingTaskGroup(of: LevelRequests.Answer.self) { group in
            // All of them before the first is asked for, so that no link in one reads a later one under another name.
            var requests = LevelRequests(lists: children, adapter: self, authHeader: authHeader, state: &state)
            var earlyRead: EarlyRead?
            var unread = Array(children.indices)
            while !unread.isEmpty {
                try Task.checkCancellation()
                var place = 0
                if let wanted = await libraryToReadFirst?() {
                    place = unread.firstIndex { children[$0].activeLibraryID == wanted } ?? 0
                }
                if place > 0, earlyRead == nil {
                    earlyRead = requests.makeEarlyRead(unread: unread, state: state)
                    state.startKeepingAnswers()
                }
                let target = children[unread[place]]
                let index = unread.remove(at: place)
                let targetKey = Self.canonicalURLKey(target.url)
                let childSeriesContext = target.namesSeries ? target.seriesContext ?? parentSeriesContext : nil
                var list = target
                list.seriesContext = childSeriesContext
                let result = try await requests.list(at: index, in: &group, state: &state)
                if let result { state.keep(result, from: target.url) }
                if let result,
                   state.keepIfUnanswered(list, depth: depth, parentFeedURLKeys: parentFeedURLKeys, result: result)
                {
                    continue
                }
                guard let result, let firstPage = state.unlessFailed(
                    result, from: target.url, isOfSeries: target.isOfSeries
                ) else {
                    // Another way led to a list that is still to be read, and it keeps its libraries until then.
                    if state.isUnanswered(targetKey) { continue }
                    _ = state.takePendingLibraryIDs(for: [targetKey])
                    state.markFeedRecorded([targetKey])
                    continue
                }
                let baseKey = Self.canonicalURLKey(firstPage.baseURL)
                let childFeedKeys = targetKey == baseKey ? [targetKey] : [targetKey, baseKey]
                let initialPending = state.takePendingLibraryIDs(for: childFeedKeys)
                let effectiveLibraryIDs = (target.activeLibraryID.map { [$0] } ?? Set<String>()).union(initialPending)
                let grandchildLibraryID = target.activeLibraryID ?? initialPending.sorted().first
                let isKnownToHoldSeries = CatalogList.holdsSeries(at: target.url)
                list.holdsSeries = target.holdsSeries || isKnownToHoldSeries
                // Calibre-Web splits its list of series by letter, and a letter is no series though that list names it.
                list.isInSeries = target.isInSeries && !isKnownToHoldSeries
                list.activeLibraryID = grandchildLibraryID
                if !effectiveLibraryIDs.isEmpty, !parentFeedURLKeys.isEmpty {
                    state.recordChildFeed(childKeys: childFeedKeys, underParentKeys: parentFeedURLKeys)
                }

                // One that a series set aside opens also if it is a list of series, because what it leads to belongs to
                // that series.
                let isOutermostSeries = (list.isInSeries || target.isPartOfSeries || target.seriesThatSetItAside != nil)
                    && state.handover.open(at: target.seriesThatSetItAside ?? targetKey, isPart: target.isPartOfSeries)
                state.record(
                    firstPage,
                    of: target.listKey,
                    seriesContext: childSeriesContext,
                    libraryIDs: effectiveLibraryIDs,
                    attributingToFeedKeys: childFeedKeys
                )
                let links = try await crawlNextPages(
                    after: firstPage,
                    at: target.url,
                    of: (list, depth),
                    libraryIDs: effectiveLibraryIDs,
                    attributingToFeedKeys: childFeedKeys,
                    parentFeedURLKeys: parentFeedURLKeys,
                    requests: &requests,
                    group: &group,
                    state: &state
                )
                let grandchildren = selectNavigationTargets(
                    navigation: links.navigation,
                    groups: links.groups,
                    depth: depth + 1,
                    namesSeries: target.namesSeries,
                    holdsSeries: list.holdsSeries,
                    activeLibraryID: grandchildLibraryID,
                    isLibraryRoot: target.isLibraryRoot,
                    isInSeries: list.isInSeries,
                    isInSelection: target.isInSelection,
                    ownKeys: childFeedKeys + parentFeedURLKeys,
                    state: &state
                )
                // The lists below ask for as many at once as a level may, so none of this one can be under way.
                if !grandchildren.isEmpty { try await requests.finish(in: &group, state: &state) }
                try await crawl(
                    grandchildren,
                    depth: depth + 1,
                    parentSeriesContext: childSeriesContext,
                    parentFeedURLKeys: childFeedKeys,
                    authHeader: authHeader,
                    state: &state
                )
                // Credit libraries that hit this URL before its subtree finished recording.
                let pendingToCredit = initialPending.union(state.takePendingLibraryIDs(for: childFeedKeys))
                for libraryID in pendingToCredit {
                    state.recordLibraryMembership(forURL: target.url, libraryID: libraryID)
                    if baseKey != targetKey {
                        state.recordLibraryMembership(forURL: firstPage.baseURL, libraryID: libraryID)
                    }
                }
                state.markFeedRecorded(childFeedKeys)
                if isOutermostSeries {
                    closeOpenSeries(at: childFeedKeys, isInSelection: target.isInSelection, state: &state)
                }
            }
            return earlyRead
        }
    }

    /// Closes the open series and notes its books. Hands it over if somebody asked for that, all of it was read and its
    /// books are of one series.
    private func closeOpenSeries(at addresses: [String], isInSelection: Bool, state: inout CrawlState) {
        guard let openSeries = state.handover.close() else { return }
        state.noteReadSeries(openSeries, at: addresses)
        // One below a selection would count as the first list of its series.
        guard !isInSelection, let seriesFinished = state.handover.seriesFinished else { return }
        let books = openSeries.books.sorted().map { state.collected[$0] }
        let found = normalize(collected: books, sourceID: state.handover.sourceID)
        // Before `handover` is copied, or each series would copy the identifiers of all those before it.
        let isFirstList = state.handover.noteFound(found.series.map(\.id))
        let handover = state.handover
        guard isFirstList, !openSeries.hasGap,
              found.series.count == 1, let series = found.series.first, series.itemKind == .series
        else { return }
        let libraryIDs = found.seriesLibraryIDs[series.id] ?? []
        seriesFinished(OPDSFinishedSeries(
            series: series,
            volumes: found.volumes,
            libraries: handover.libraries.filter { libraryIDs.contains($0.id) },
            sourceLibraries: handover.libraries
        ))
    }

    /// Reads the lists again that got no answer, each in its place, for as long as a round of that is worth another.
    private func readUnansweredAgain(authHeader: SourceAuthorization?, state: inout CrawlState) async throws {
        // With nothing asked since the last round, nothing tells that the server is back.
        guard state.hasAskedSinceReadingAgain else { return }
        var goesOn = true
        while goesOn, !state.unanswered.isEmpty {
            let lists = state.beginRound()
            // With no answer from a server since a failure, nothing tells that the network is there.
            let isNetworkInDoubt = lists.contains { state.unansweredInARow(on: $0.target.url) > 0 }
            // One for each server that was given up on, so that one that is still down holds up no other.
            var firstLists: [UnansweredList] = []
            var otherLists: [UnansweredList] = []
            for list in lists {
                if state.hasGivenUp(on: list.target.url) {
                    state.allowOneMoreList(on: list.target.url)
                    firstLists.append(list)
                } else {
                    otherLists.append(list)
                }
            }
            // One wait is enough for all servers, because what it waits for is the network of this device.
            if isNetworkInDoubt { try await waitForTheNetwork(traffic: state.traffic) }
            // If the server is given up on again, `crawl` asks for none of its other lists, and keeps them all.
            for (level, targets) in Self.groupedByLevel(firstLists) + Self.groupedByLevel(otherLists) {
                state.reopen(targets)
                try await crawl(
                    targets,
                    depth: level.depth,
                    parentSeriesContext: nil,
                    parentFeedURLKeys: level.parentFeedURLKeys,
                    authHeader: authHeader,
                    state: &state
                )
            }
            if state.round.read > 0 { state.gaps.readOutOfTurn = true }
            goesOn = state.round.isWorthAnother
        }
        state.noteEndOfReadingAgain()
    }

    /// Reads a list before or after the crawl, which looks for nothing that is missing in the index. So a failure is no gap,
    /// and gives `nil`.
    ///
    /// - Parameter isAfterTheCrawl: It gets one try then, because what the crawl found is not saved until it ends.
    private func readBesideTheCrawl(
        _ url: URL, isAfterTheCrawl: Bool, authHeader: SourceAuthorization?, state: inout CrawlState
    ) async throws -> OPDSFeed? {
        guard state.fetchedFeedCount < maxFeeds, !state.hasGivenUp(on: url), !state.isAtLimit(url) else { return nil }
        state.noteRequest(for: url)
        let result = try await fetchFeed(
            url: url,
            isOnOwnServer: state.isOnOwnServer(url),
            pauses: isAfterTheCrawl ? [] : pauses(for: url, isNeeded: true, state: state),
            waitsIfAsked: !isAfterTheCrawl,
            authHeader: authHeader,
            traffic: state.traffic
        )
        state.noteAnswer(result, from: url)
        return try? result.get()
    }

    /// Whether the dates in the lists of series are the time of the request, or `nil` if nothing tells.
    private func lookAgainAtDates(authHeader: SourceAuthorization?, state: inout CrawlState) async throws -> Bool? {
        guard let list = state.datedList else { return nil }
        let wait = Self.leastWaitForASecondLook - list.read.duration(to: .now)
        if wait > .zero { try await patience.pause(wait) }
        guard let page = try await readBesideTheCrawl(
            list.address, isAfterTheCrawl: true, authHeader: authHeader, state: &state
        ) else { return nil }
        let datesNow = Self.dates(of: page.navigation + page.groups.flatMap(\.navigation))
        let hasMoved = list.dates.compactMap { address, date in datesNow[address].map { $0 != date } }
        // One alone tells nothing, because a series can get a book between the two looks.
        guard hasMoved.count > 1 else { return nil }
        return 2 * hasMoved.filter { $0 }.count > hasMoved.count
    }

    /// By the address of each list. Those without a date are left out.
    private static func dates(of links: [OPDSLink]) -> [String: String] {
        Dictionary(
            links.compactMap { link in link.updated.map { (canonicalURLKey(link.href), $0) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    /// What the list of the newest books tells a crawl of the changes.
    private enum NewBooks: Equatable {
        /// All of them, each with the address of the series that it names. There can be none.
        case eachWithSeries([String: String])
        /// There are new ones, but the list does not tell all of them or not the series of each.
        case someWithoutSeries
        /// The list is gone, failed, or gave nothing to go by.
        case cannotTell
    }

    /// The new books in the list of newest ones.
    private func newBooksWithSeries(
        since known: OPDSKnownCatalog,
        linkedFrom links: [OPDSLink],
        groups: [OPDSGroup],
        sourceID: String,
        authHeader: SourceAuthorization?,
        state: inout CrawlState
    ) async throws -> NewBooks {
        // One series can stand in several libraries, so its addresses count and not its entries.
        let addresses = known.newestBooks == .readTheirSeries
            ? Dictionary(grouping: known.entries, by: \.title).mapValues { Set($0.map(\.address)) } : [:]
        func series(of book: OPDSNewestBooks.Book) -> String? {
            guard let name = book.seriesName, let found = addresses[name], found.count == 1 else { return nil }
            return found.first
        }
        func newBooks(on page: [OPDSNewestBooks.Book]) -> [OPDSNewestBooks.Book] {
            page.filter { !known.knownVolumeIDs.contains($0.volumeID) }
        }
        let newest = try await readNewestBooks(
            linkedFrom: links,
            groups: groups,
            sourceID: sourceID,
            goesOnAfter: { page in
                let new = newBooks(on: page)
                return !new.isEmpty && new.allSatisfy { series(of: $0) != nil }
            },
            isAfterTheCrawl: false,
            authHeader: authHeader,
            state: &state
        )
        guard let newest else { return .cannotTell }
        let new = newest.pages.flatMap(newBooks)
        let withoutSeries = new.isEmpty ? NewBooks.cannotTell : .someWithoutSeries
        guard !newest.isCutOff else { return withoutSeries }
        // A list that ends without one of the known books can be cut off by the server, and hide older new ones.
        guard known.knownVolumeIDs.isEmpty
            || newest.pages.joined().contains(where: { known.knownVolumeIDs.contains($0.volumeID) })
        else { return withoutSeries }
        var found: [String: String] = [:]
        for book in new {
            guard let address = series(of: book) else { return withoutSeries }
            found[book.volumeID] = address
        }
        return .eachWithSeries(found)
    }

    private func addressOfNewestBooks(linkedFrom links: [OPDSLink], groups: [OPDSGroup]) -> URL? {
        // The own address of a group has the relation "self", which is no way on for the other links.
        let lists = links.filter(isCrawlableNavigationLink)
            + groups.flatMap(\.links).filter { $0.isFeedLink && !$0.templated }
        return lists.first(where: CatalogList.isNewestBooks)?.href
    }

    /// Reads the first pages of the root's list of the books that were added last, or gives `nil` if there is none or one
    /// of them fails.
    ///
    /// - Parameter goesOnAfter: Whether the page after this one is to be read as well.
    private func readNewestBooks(
        linkedFrom links: [OPDSLink],
        groups: [OPDSGroup],
        sourceID: String,
        goesOnAfter: ([OPDSNewestBooks.Book]) -> Bool = { _ in true },
        isAfterTheCrawl: Bool = true,
        authHeader: SourceAuthorization?,
        state: inout CrawlState
    ) async throws -> OPDSNewestBooks? {
        var nextURL = addressOfNewestBooks(linkedFrom: links, groups: groups)
        var pages: [[OPDSNewestBooks.Book]] = []
        var isCutOff = false
        var visited: Set<String> = []
        // A page that was read before closes a circle.
        while let url = nextURL, visited.insert(Self.canonicalURLKey(url)).inserted {
            if pages.count >= min(Self.maxPagesOfNewestBooks, maxPagesPerFeed) || state.fetchedFeedCount >= maxFeeds {
                isCutOff = true
                break
            }
            guard let page = try await readBesideTheCrawl(
                url, isAfterTheCrawl: isAfterTheCrawl, authHeader: authHeader, state: &state
            ) else { return nil }
            let books: [OPDSNewestBooks.Book] = (page.publications + page.groups.flatMap(\.publications)).map { book in
                let name = book.series?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return (Self.volumeID(of: book, sourceID: sourceID), name.isEmpty ? nil : name)
            }
            pages.append(books)
            guard goesOnAfter(books) else { break }
            nextURL = page.nextURL
        }
        return pages.isEmpty ? nil : OPDSNewestBooks(pages: pages, isCutOff: isCutOff)
    }

    /// Ends only after a whole wait in which the app may work, because the device can lose its network in an absence.
    private func waitForTheNetwork(traffic: CrawlTraffic) async throws {
        var departures = try await traffic.awaitForeground()
        while true {
            try await patience.pause(OPDSCrawlPatience.waitForTheNetwork)
            let departuresAfter = try await traffic.awaitForeground()
            if departuresAfter == departures { return }
            departures = departuresAfter
        }
    }

    /// The lists that `crawl` can read together, in the order in which it first came to each level.
    private static func groupedByLevel(
        _ lists: [UnansweredList]
    ) -> [(level: UnansweredList.Level, targets: [NavigationTarget])] {
        var groups: [(level: UnansweredList.Level, targets: [NavigationTarget])] = []
        var indices: [UnansweredList.Level: Int] = [:]
        for list in lists {
            if let index = indices[list.level] {
                groups[index].targets.append(list.target)
            } else {
                indices[list.level] = groups.count
                groups.append((list.level, [list.target]))
            }
        }
        return groups
    }

    /// The requests of one level of the crawl: for its lists, in their order except for one that is wanted first, and
    /// beside those for the next pages of the list that is being recorded. They keep to `maxCrawlConcurrency` together.
    private struct LevelRequests {
        typealias Answer = (index: Int?, result: Result<OPDSFeed, any Error>)
        typealias Group = ThrowingTaskGroup<Answer, any Error>

        private let lists: [NavigationTarget]
        private let adapter: OPDSAdapter
        private let authHeader: SourceAuthorization?
        /// The indices of the lists that this level was the first to come to.
        private let reserved: Set<Int>
        /// What the levels above are still to ask for, which goes before the lists of this one.
        private let claimsAbove: Claims
        /// The indices of the reserved lists that are still to be asked for, in the order of asking.
        private var waiting: ArraySlice<Int>
        private var underWay = 0
        /// By index, until the list is recorded.
        private var results: [Int: Result<OPDSFeed, any Error>] = [:]

        /// Reserves the lists. One that was visited before is left out, and only adds its library to what is there.
        init(
            lists: [NavigationTarget],
            adapter: OPDSAdapter,
            authHeader: SourceAuthorization?,
            state: inout CrawlState
        ) {
            self.lists = lists
            self.adapter = adapter
            self.authHeader = authHeader
            claimsAbove = state.claims
            var reserved: Set<Int> = []
            for (index, list) in lists.enumerated() {
                if state.reserve(list.url) {
                    reserved.insert(index)
                } else if let libraryID = list.activeLibraryID {
                    if state.hasFinishedRecording(list.url) {
                        state.recordLibraryMembership(forURL: list.url, libraryID: libraryID)
                    } else {
                        state.recordPendingLibraryMembership(forURL: list.url, libraryID: libraryID)
                    }
                }
            }
            self.reserved = reserved
            waiting = lists.indices.filter(reserved.contains)[...]
        }

        /// - Parameter unread: The indices of the lists that were not read yet.
        func makeEarlyRead(unread: [Int], state: CrawlState) -> EarlyRead {
            var state = state
            state.takeBackReservations(of: unread.filter(reserved.contains).map { lists[$0].url })
            return EarlyRead(state: state, libraries: unread.map { lists[$0] })
        }

        /// Waits for a list and asks for those after it meanwhile. Returns `nil` for one that was visited before or
        /// that `maxFeeds` cuts off. That limit then cuts off the rest of the level too: with nothing under way, no
        /// answer can give back a place within it.
        mutating func list(
            at index: Int,
            in group: inout Group,
            state: inout CrawlState
        ) async throws -> Result<OPDSFeed, any Error>? {
            guard reserved.contains(index) else { return nil }
            if let answer = state.takeKeptAnswer(from: lists[index].url) {
                // Left there, it would be asked for beside the next list that has no kept answer.
                if waiting.first == index { waiting.removeFirst() }
                return answer
            }
            // In their own order, a list whose turn has come has none before it that waits.
            if let next = waiting.first, next < index, let place = waiting.firstIndex(of: index) {
                waiting.remove(at: place)
                waiting.insert(index, at: waiting.startIndex)
            }
            while true {
                askForLists(in: &group, state: &state)
                if let result = results.removeValue(forKey: index) { return result }
                guard underWay > 0 else {
                    cutOffTheRest(state: &state)
                    return nil
                }
                try await takeAnswer(in: &group, state: &state)
            }
        }

        /// Returns once a page can be asked for. Until then no further list is, so that the page gets the free place.
        mutating func makeRoomForAPage(in group: inout Group, state: inout CrawlState) async throws {
            while underWay >= OPDSAdapter.maxCrawlConcurrency {
                try await takeAnswer(in: &group, state: &state)
            }
        }

        /// Asks for a page, which `makeRoomForAPage` has to come before, and for further lists while it is under way.
        mutating func page(
            at url: URL,
            in group: inout Group,
            state: inout CrawlState
        ) async throws -> Result<OPDSFeed, any Error> {
            send(url, index: nil, isNeeded: true, in: &group, state: state)
            while true {
                askForLists(in: &group, state: &state)
                if let result = try await takeAnswer(in: &group, state: &state) { return result }
            }
        }

        /// Waits for the lists under way, and asks for no other.
        mutating func finish(in group: inout Group, state: inout CrawlState) async throws {
            while underWay > 0 {
                try await takeAnswer(in: &group, state: &state)
            }
        }

        /// One whose server was given up on, or has no request left for it, gets that as its result.
        private mutating func askForLists(in group: inout Group, state: inout CrawlState) {
            while underWay < OPDSAdapter.maxCrawlConcurrency, let index = waiting.first {
                let list = lists[index]
                // `list(at:)` takes the answer when the turn of the list comes, also beyond the limit.
                if state.hasKeptAnswer(from: list.url) {
                    waiting.removeFirst()
                    continue
                }
                guard state.fetchedFeedCount + claimsAbove.count < adapter.maxFeeds else { return }
                waiting.removeFirst()
                state.takeUpReservation(of: list.url)
                if state.hasGivenUp(on: list.url) {
                    results[index] = .failure(ServerGivenUp())
                } else if state.isAtLimit(list.url) || !state.leavesRoom(for: claimsAbove, askingFor: list.url) {
                    results[index] = .failure(ServerLimitReached())
                } else {
                    state.noteRequest(for: list.url)
                    send(list.url, index: index, isNeeded: list.isLaterPage, in: &group, state: state)
                }
            }
        }

        /// - Parameter index: That of the list, or `nil` for a page.
        private mutating func send(_ url: URL, index: Int?, isNeeded: Bool, in group: inout Group, state: CrawlState) {
            let isOnOwnServer = state.isOnOwnServer(url)
            let pauses = adapter.pauses(for: url, isNeeded: isNeeded, state: state)
            let traffic = state.traffic
            underWay += 1
            group.addTask { [adapter, authHeader] in
                (
                    index,
                    try await adapter.fetchFeed(
                        url: url,
                        isOnOwnServer: isOnOwnServer,
                        pauses: pauses,
                        authHeader: authHeader,
                        traffic: traffic
                    )
                )
            }
        }

        /// Waits for the next answer and keeps it if it is that of a list. Returns that of a page.
        @discardableResult
        private mutating func takeAnswer(
            in group: inout Group,
            state: inout CrawlState
        ) async throws -> Result<OPDSFeed, any Error>? {
            guard let answer = try await group.next() else { return nil }
            underWay -= 1
            guard let index = answer.index else { return answer.result }
            state.noteAnswer(answer.result, from: lists[index].url)
            results[index] = answer.result
            return nil
        }

        /// For when nothing is under way any more that could give back its place within `maxFeeds`.
        private mutating func cutOffTheRest(state: inout CrawlState) {
            for index in waiting where !state.hasKeptAnswer(from: lists[index].url) {
                state.cutOffReservation(of: lists[index].url)
            }
            waiting = []
        }
    }

    private struct NavigationTarget {
        var url: URL
        var seriesContext: SeriesContext?
        /// Whether what is found below takes the name of its list as that of its series. Below a list by
        /// author or genre those names are no series.
        let namesSeries: Bool
        /// Whether this is known to be a list of series, whatever its address.
        var holdsSeries = false
        /// The OPDS library ID active while crawling this subtree, if reached through a `Libraries` hub.
        var activeLibraryID: String? = nil
        /// Whether this target is the top-level feed of a discovered OPDS library.
        var isLibraryRoot = false
        /// The address of the whole list, if this is a later page of it that is read by itself. The page behind it can be
        /// read by itself too, and is one of the same list.
        var listOfLaterPage: String? = nil
        /// Whether this is one series, or a list below it, so that nothing in it is a series for the progress. One
        /// that a group names `holdsSeries` all the same, which decides how the lists in it are read. `crawl` drops
        /// this for an address that is known to be a list of series.
        var isInSeries = false
        /// Whether this is a later page of one series, or a list below it, that is read again by itself. Its books are
        /// then not all of that series.
        var isPartOfSeries = false
        /// Whether this is a selection, such as the books by an author or with a rating, or a list below one. What
        /// passes for a series there can have only the books of the selection. `namesSeries` does not tell this,
        /// because a list of series below a selection names them again. Not set for the lists set aside, of which
        /// nothing is handed over.
        var isInSelection = false
        /// The address of the outermost series whose lists led to this one, if it was set aside there. When this is read,
        /// that series is no longer open, and its reading would lack the books.
        var seriesThatSetItAside: String? = nil

        /// Whether this is a single series or belongs to one.
        var isOfSeries: Bool { isInSeries || isPartOfSeries || seriesThatSetItAside != nil }

        /// Whether this is a later page of a list, read by itself. The pages behind it depend on it.
        var isLaterPage: Bool { listOfLaterPage != nil }

        /// The address of the whole list.
        var listKey: String { listOfLaterPage ?? OPDSAdapter.canonicalURLKey(url) }
    }

    private func discoverRootLibraries(
        rootURL: URL,
        links: (navigation: [OPDSLink], groups: [OPDSGroup]),
        sourceID: String,
        authHeader: SourceAuthorization?,
        state: inout CrawlState
    ) async throws -> DiscoveredLibraries {
        var result = DiscoveredLibraries()
        result.hubURLKeys = state.rootURLKeys

        var candidateLinks: [OPDSLink] = []
        var fallbackHubFeeds: [(navigation: [OPDSLink], groups: [OPDSGroup], url: URL)] = []
        let groupItemTotals = Self.groupItemTotalsByTitle(in: links.groups)
        for (groupIndex, group) in links.groups.enumerated() where Self.isLibrariesHubGroup(group) {
            result.librariesGroupIndices.insert(groupIndex)
            candidateLinks.append(contentsOf: group.navigation)
            let titleKey = Self.normalizedTitle(group.title)
            let itemCount = groupItemTotals[titleKey] ?? (group.navigation.count + group.publications.count)
            let needsFetch = group.navigation.isEmpty || (group.numberOfItems ?? 0) > itemCount
            if needsFetch, let hubURL = Self.address(of: group) {
                if let hubLinksResult = try await fetchLibrariesHubFeed(
                    at: hubURL,
                    hubURLKeys: &result.hubURLKeys,
                    authHeader: authHeader,
                    state: &state
                ) {
                    candidateLinks.append(contentsOf: hubLinksResult.navigation + hubLinksResult.groups.flatMap(\.navigation))
                    fallbackHubFeeds.append((hubLinksResult.navigation, hubLinksResult.groups, hubURL))
                }
            }
        }

        if let built = buildDiscoveredLibraries(
            from: candidateLinks,
            rootURL: rootURL,
            sourceID: sourceID,
            hubURLKeys: result.hubURLKeys
        ) {
            state.rootURLKeys.formUnion(result.hubURLKeys)
            result.libraries = built.libraries
            result.targets = built.targets
            result.depth = 0
            return result
        }

        let hubLinks = links.navigation.filter { isCrawlableNavigationLink($0) && Self.isLibrariesHubLink($0) }
        guard !hubLinks.isEmpty else {
            return DiscoveredLibraries(fallbackHubFeeds: fallbackHubFeeds)
        }

        var fetchedCandidates: [OPDSLink] = []
        for link in hubLinks {
            if let hubLinksResult = try await fetchLibrariesHubFeed(
                at: link.href,
                hubURLKeys: &result.hubURLKeys,
                authHeader: authHeader,
                state: &state
            ) {
                fetchedCandidates.append(contentsOf: hubLinksResult.navigation + hubLinksResult.groups.flatMap(\.navigation))
                fallbackHubFeeds.append((hubLinksResult.navigation, hubLinksResult.groups, link.href))
            }
        }

        guard let built = buildDiscoveredLibraries(
            from: fetchedCandidates,
            rootURL: rootURL,
            sourceID: sourceID,
            hubURLKeys: result.hubURLKeys
        ) else {
            return DiscoveredLibraries(fallbackHubFeeds: fallbackHubFeeds)
        }
        state.rootURLKeys.formUnion(result.hubURLKeys)
        result.libraries = built.libraries
        result.targets = built.targets
        result.depth = 1
        return result
    }

    private func fetchLibrariesHubFeed(
        at hubURL: URL,
        hubURLKeys: inout Set<String>,
        authHeader: SourceAuthorization?,
        state: inout CrawlState
    ) async throws -> (navigation: [OPDSLink], groups: [OPDSGroup])? {
        let hubKey = Self.canonicalURLKey(hubURL)
        hubURLKeys.insert(hubKey)
        guard !state.visitedURLs.contains(hubKey), state.fetchedFeedCount < maxFeeds else {
            return nil
        }
        state.noteVisited(hubKey)
        if state.hasGivenUp(on: hubURL) {
            state.noteFailedList()
            return nil
        }
        if state.isAtLimit(hubURL) { return nil }
        state.noteRequest(for: hubURL)

        let fetched = try await fetchFeed(
            url: hubURL,
            isOnOwnServer: state.isOnOwnServer(hubURL),
            pauses: pauses(for: hubURL, isNeeded: true, state: state),
            authHeader: authHeader,
            traffic: state.traffic
        )
        state.noteAnswer(fetched, from: hubURL)
        guard let hubFeed = state.unlessFailed(fetched, from: hubURL) else {
            return nil
        }
        let hubBaseKey = Self.canonicalURLKey(hubFeed.baseURL)
        hubURLKeys.insert(hubBaseKey)
        state.record(hubFeed, of: hubKey, seriesContext: nil)
        return try await crawlNextPagesAlone(after: hubFeed, at: hubURL, authHeader: authHeader, state: &state)
    }

    private func buildDiscoveredLibraries(
        from candidates: [OPDSLink],
        rootURL: URL,
        sourceID: String,
        hubURLKeys: Set<String>
    ) -> (libraries: [OPDSLibrary], targets: [NavigationTarget])? {
        var libraries: [OPDSLibrary] = []
        var targets: [NavigationTarget] = []
        var seenURLs: Set<String> = []
        var seenLibraryIDs: Set<String> = []

        for link in candidates {
            guard isValidLibraryLink(link, hubURLKeys: hubURLKeys) else { continue }
            let urlKey = Self.canonicalURLKey(link.href)
            guard seenURLs.insert(urlKey).inserted else { continue }
            let remoteKey = Self.libraryRemoteKey(for: link.href, rootURL: rootURL)
            let libraryID = OPDSLibrary.makeID(sourceID: sourceID, remoteKey: remoteKey)
            if seenLibraryIDs.insert(libraryID).inserted {
                let trimmedName = (link.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                libraries.append(OPDSLibrary(
                    id: libraryID,
                    sourceID: sourceID,
                    remoteKey: remoteKey,
                    name: trimmedName.isEmpty ? remoteKey : trimmedName,
                    sortOrder: libraries.count
                ))
            }
            targets.append(NavigationTarget(
                url: link.href,
                seriesContext: nil,
                namesSeries: true,
                holdsSeries: false,
                activeLibraryID: libraryID,
                isLibraryRoot: true
            ))
        }
        return libraries.isEmpty ? nil : (libraries, targets)
    }

    private func isValidLibraryLink(_ link: OPDSLink, hubURLKeys: Set<String>) -> Bool {
        guard isCrawlableNavigationLink(link) else { return false }
        guard !hubURLKeys.contains(Self.canonicalURLKey(link.href)) else { return false }
        guard !CatalogList.isFacetQueryURL(link.href) else { return false }
        guard CatalogList(at: link.href) != .selection else { return false }
        guard !CatalogList.holdsBooksOfALibrary(at: link.href) else { return false }
        let parts = link.href.deletingPathExtension().pathComponents
            .filter { $0 != "/" && !$0.isEmpty }
            .map { $0.lowercased() }
        if let idx = parts.lastIndex(where: { $0 == "libraries" }), idx + 1 < parts.count {
            let remaining = parts[(idx + 1)...]
            if let first = remaining.first, Self.nonLibraryPathSegments.contains(first) {
                return false
            }
            if let last = remaining.last, Self.nonLibraryLeafSegments.contains(last) {
                return false
            }
        }
        // Individual series or work feeds (e.g. /series/a) are not libraries.
        if let parent = parts.dropLast().last, parent == "series" || parent == "works" {
            return false
        }
        let queryItems = URLComponents(url: link.href, resolvingAgainstBaseURL: true)?.queryItems ?? []
        let hasLibraryIDQuery = queryItems.contains {
            let key = $0.name.lowercased()
            return key == "libraryid" || key == "library_id"
        }
        let isSmartFilter = parts.dropLast().last == "smart-filters"
        if isSmartFilter || link.identifier == "allBooks" {
            return false
        }
        // BookLore encodes libraries as /catalog?libraryId=<id>, so skip path shelf check for those.
        let name = link.href.deletingPathExtension().lastPathComponent
        if !hasLibraryIDQuery, Self.isShelfName(name) {
            return false
        }
        let titleWords = Self.words(of: link.title ?? "")
        if Self.libraryHubActionTitles.contains(titleWords) {
            return false
        }
        let isLibraryChildPath = parts.lastIndex(where: { $0 == "libraries" }).map { $0 + 1 < parts.count } ?? false
        if !isLibraryChildPath, !hasLibraryIDQuery, Self.contents(of: link) == .shelf {
            return false
        }
        if !isLibraryChildPath, Self.isShelfName(link.title ?? "") {
            return false
        }
        if isLibraryChildPath, Self.isShelfName(link.title ?? ""),
           titleWords != "series", !Self.allBooksTitles.contains(titleWords)
        {
            return false
        }
        return true
    }

    private func setAsideRootListsAfterLibraryDiscovery(
        navigation: [OPDSLink],
        groups: [OPDSGroup],
        librariesGroupIndices: Set<Int>,
        hubURLKeys: Set<String>,
        state: inout CrawlState
    ) -> [NavigationTarget] {
        let groupItemTotals = Self.groupItemTotalsByTitle(in: groups)
        var deferredSeriesHubs: [NavigationTarget] = []
        var seenDeferredHubKeys: Set<String> = []
        func isRedundantRootLink(_ link: OPDSLink) -> Bool {
            let key = Self.canonicalURLKey(link.href)
            if hubURLKeys.contains(key) || state.visitedURLs.contains(key) { return true }
            if Self.isSeriesHubLink(link) || Self.isGlobalLibrariesBrowseLink(link) { return true }
            if CatalogList.isFacetQueryURL(link.href) { return true }
            let contents = Self.contents(of: link)
            return contents == .shelf || contents == .selection
        }

        for link in navigation {
            if Self.isSeriesHubLink(link),
               !Self.isGlobalLibrariesBrowseLink(link),
               !hubURLKeys.contains(Self.canonicalURLKey(link.href)),
               !state.visitedURLs.contains(Self.canonicalURLKey(link.href)),
               isCrawlableNavigationLink(link),
               !CatalogList.isFacetQueryURL(link.href),
               seenDeferredHubKeys.insert(Self.canonicalURLKey(link.href)).inserted
            {
                deferredSeriesHubs.append(NavigationTarget(
                    url: link.href,
                    seriesContext: nil,
                    namesSeries: true,
                    holdsSeries: true
                ))
                continue
            }
            guard !isRedundantRootLink(link) else { continue }
            guard isCrawlableNavigationLink(link) else {
                state.passOver(link.href)
                continue
            }
            state.setAside(NavigationTarget(url: link.href, seriesContext: nil, namesSeries: true), depth: 0)
        }

        for (index, group) in groups.enumerated() where !librariesGroupIndices.contains(index) {
            if Self.isFacetGroup(group) { continue }
            let contents = Self.contents(of: group)
            if contents == .shelf || contents == .selection { continue }
            for link in group.navigation where !isRedundantRootLink(link) {
                guard isCrawlableNavigationLink(link) else {
                    state.passOver(link.href)
                    continue
                }
                let context = Self.seriesContextIfApplicable(from: link)
                state.setAside(NavigationTarget(url: link.href, seriesContext: context, namesSeries: true), depth: 0)
            }
            let titleKey = Self.normalizedTitle(group.title)
            if let list = wholeList(of: group, totalItems: groupItemTotals[titleKey], state: &state) {
                let key = Self.canonicalURLKey(list)
                let listLink = OPDSLink(href: list, title: group.title)
                guard !hubURLKeys.contains(key),
                      !state.visitedURLs.contains(key),
                      !CatalogList.isFacetQueryURL(list),
                      !Self.isGlobalLibrariesBrowseLink(listLink),
                      !Self.isSeriesHubLink(listLink)
                else {
                    if Self.isSeriesHubLink(listLink),
                       !Self.isGlobalLibrariesBrowseLink(listLink),
                       !hubURLKeys.contains(key),
                       !state.visitedURLs.contains(key),
                       !CatalogList.isFacetQueryURL(list),
                       seenDeferredHubKeys.insert(key).inserted
                    {
                        deferredSeriesHubs.append(NavigationTarget(
                            url: list,
                            seriesContext: nil,
                            namesSeries: true,
                            holdsSeries: true
                        ))
                    }
                    continue
                }
                state.setAside(NavigationTarget(url: list, seriesContext: nil, namesSeries: contents == nil), depth: 0)
            }
        }
        return deferredSeriesHubs
    }

    /// Chooses what to read next of what a feed links to, and notes in `state` what is left out.
    ///
    /// Where the feed `holdsSeries`, each list in it is a series or work, which can be called "Series", "Books"
    /// or "Hot" too.
    ///
    /// - Parameter isInSeries: Whether the feed is that of one series, or of a list below it.
    /// - Parameter isInSelection: Whether the feed is a selection, or a list below one.
    /// - Parameter ownKeys: The addresses of the feed and of the one above it. A link back to them is no series.
    private func selectNavigationTargets(
        navigation: [OPDSLink],
        groups: [OPDSGroup],
        depth: Int,
        namesSeries: Bool,
        holdsSeries: Bool,
        activeLibraryID: String? = nil,
        isLibraryRoot: Bool = false,
        isInSeries: Bool = false,
        isInSelection: Bool = false,
        ownKeys: [String] = [],
        state: inout CrawlState
    ) -> [NavigationTarget] {
        func shouldSkipFacetURL(_ url: URL) -> Bool {
            Self.shouldSkipFacetURL(url, activeLibraryID: activeLibraryID, state: state)
        }
        func shouldSkipFacetGroup(_ group: OPDSGroup) -> Bool {
            activeLibraryID != nil && Self.isFacetGroup(group)
        }
        func shouldSkipLibraryAllBooks(_ link: OPDSLink) -> Bool {
            activeLibraryID != nil && CatalogList.holdsBooksOfALibrary(at: link.href)
        }

        let matchingNav = navigation.filter { isCrawlableCandidate($0, activeLibraryID: activeLibraryID, state: state) }

        // At catalog hub levels, prefer canonical "All Series" / "Series" links to avoid
        // redundantly crawling shelves ("Keep Reading", "Latest", "On Deck") and duplicates.
        let seriesHubs = holdsSeries ? [] : matchingNav.filter(Self.isSeriesHubLink)
        if !seriesHubs.isEmpty {
            if activeLibraryID != nil {
                state.hasLibrarySeriesStructure = true
            }
            setAsideOtherLists(
                navigation: navigation,
                groups: groups,
                depth: depth,
                namesSeries: namesSeries,
                activeLibraryID: activeLibraryID,
                isInSeries: isInSeries,
                state: &state
            )
            return unvisitedHubTargets(
                from: seriesHubs,
                holdsSeries: true,
                activeLibraryID: activeLibraryID,
                isInSeries: isInSeries,
                isInSelection: isInSelection,
                state: &state
            )
        }

        // Inside a library feed (Komga OPDS 2.0), "Browse" holds the library's series list.
        if !holdsSeries, isLibraryRoot, let activeLibraryID {
            let browseHubs = matchingNav.filter(Self.isLibraryBrowseLink)
            if !browseHubs.isEmpty {
                state.hasLibrarySeriesStructure = true
                setAsideOtherLists(
                    navigation: navigation,
                    groups: groups,
                    depth: depth,
                    namesSeries: namesSeries,
                    activeLibraryID: activeLibraryID,
                    isInSeries: isInSeries,
                    state: &state
                )
                return unvisitedHubTargets(
                    from: browseHubs,
                    holdsSeries: false,
                    activeLibraryID: activeLibraryID,
                    isInSeries: isInSeries,
                    isInSelection: isInSelection,
                    state: &state
                )
            }
        }

        let crawlableNav = matchingNav.filter { !state.visitedURLs.contains(Self.canonicalURLKey($0.href)) }
        let links = navigation + groups.flatMap(\.navigation)
        let nonSeriesGroupLinks = groups.flatMap { group -> [OPDSLink] in
            if shouldSkipFacetGroup(group) { return [] }
            let isSeriesGroup = Self.isSeriesGroup(group, activeLibraryID: activeLibraryID)
            return isSeriesGroup ? [] : group.navigation
        }
        func isSelection(_ link: OPDSLink, inSeriesList: Bool = holdsSeries) -> Bool {
            !inSeriesList && Self.isSelection(link)
        }
        // Beside lists by author or tag, one of all books is no directory of series that is called "Books".
        let hasSelections = (navigation + nonSeriesGroupLinks).contains(where: { isSelection($0) })
            || groups.contains { Self.contents(of: $0) == .selection }
        func canNameSeries(_ link: OPDSLink, inSeriesList: Bool = holdsSeries) -> Bool {
            namesSeries && !isSelection(link, inSeriesList: inSeriesList)
                && !(hasSelections && !inSeriesList && Self.contents(of: link) == .allBooks)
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
                    navigation: navigation,
                    groups: groups,
                    depth: depth,
                    namesSeries: namesSeries,
                    activeLibraryID: activeLibraryID,
                    state: &state
                )
                return preferred.map { link in
                    NavigationTarget(
                        url: link.href,
                        seriesContext: nil,
                        namesSeries: canNameSeries(link),
                        activeLibraryID: activeLibraryID
                    )
                }
            }
        }

        var targets: [NavigationTarget] = []
        var queuedKeys = state.visitedURLs
        let groupItemTotals = Self.groupItemTotalsByTitle(in: groups)

        // Navigation links inside a series list (e.g. /opds/v1.2/series or /opds/v2/series) or a group
        // (e.g. Komga OPDS 2.0 "Series") represent individual series entries and carry title + cover context.
        let booksHosts = hostsWithAllBooks(links: links, groups: groups)
        var series: Set<String> = []
        if !isInSeries {
            let found = seriesLinks(
                navigation: navigation,
                groups: groups,
                holdsSeries: holdsSeries,
                activeLibraryID: activeLibraryID,
                isLibraryRoot: isLibraryRoot,
                ownKeys: ownKeys,
                state: state
            )
            let keys = found.map { Self.canonicalURLKey($0.href) }
            state.noteEntries(found, in: activeLibraryID)
            // Not taken from `targets`, which lack the series that another list led to first.
            state.traffic.progress.noteSeries(keys.filter { !state.isUnchanged($0) }, in: activeLibraryID)
            series = Set(keys)
        }
        // What counts as visited changes only once all links are gone through, as with those that are read. A path that
        // counts as visited keeps the crawl from each link that has it and a facet.
        var leftOut: [NavigationTarget] = []
        var takenUp: [String] = []
        defer {
            leftOut.forEach { state.leaveOut($0, underParentKeys: ownKeys) }
            takenUp.forEach { state.takeBackVisit(of: $0) }
        }
        func queue(_ links: [OPDSLink], areSelections: Bool, groupHoldsSeries: Bool) {
            let inSeriesList = holdsSeries || groupHoldsSeries
            // Wider than `isSelection`, because a series that waits in vain comes with the index all the same.
            func leadsToSelection(_ link: OPDSLink, key: String) -> Bool {
                if isInSelection || areSelections { return true }
                // A series can be called "Genre" or "Hot".
                if series.contains(key) { return false }
                return CatalogList.isFacetQueryURL(link.href) || CatalogList(at: link.href) == .selection
                    || Self.contents(of: link) == .selection
            }
            for link in links {
                if shouldSkipFacetURL(link.href) || shouldSkipLibraryAllBooks(link) { continue }
                if areSelections || isSelection(link, inSeriesList: inSeriesList), booksHosts.contains(Self.host(of: link.href)) { continue }
                let key = Self.canonicalURLKey(link.href)
                guard isCrawlableNavigationLink(link) else {
                    state.passOver(link.href)
                    continue
                }
                let asFirstNamed = state.takeUpLeftOut(at: key)
                if asFirstNamed != nil {
                    queuedKeys.remove(key)
                    takenUp.append(key)
                }
                guard queuedKeys.insert(key).inserted else {
                    if state.visitedURLs.contains(key) { state.noteLinkToVisited(link.href, from: activeLibraryID) }
                    continue
                }
                let context = inSeriesList
                    ? Self.seriesContext(from: link)
                    : Self.seriesContextIfApplicable(from: link)
                let canNameSeries = !areSelections && canNameSeries(link, inSeriesList: inSeriesList)
                if activeLibraryID != nil, canNameSeries, context != nil {
                    state.hasLibrarySeriesStructure = true
                }
                let target = NavigationTarget(
                    url: link.href,
                    seriesContext: context,
                    namesSeries: canNameSeries,
                    holdsSeries: groupHoldsSeries,
                    activeLibraryID: activeLibraryID,
                    isInSeries: isInSeries || series.contains(key),
                    isInSelection: leadsToSelection(link, key: key)
                )
                if let asFirstNamed {
                    if let activeLibraryID {
                        state.recordPendingLibraryMembership(forURL: link.href, libraryID: activeLibraryID)
                    }
                    targets.append(asFirstNamed)
                } else if state.isUnchanged(key) {
                    leftOut.append(target)
                } else {
                    targets.append(target)
                }
            }
        }
        queue(navigation, areSelections: false, groupHoldsSeries: false)
        for group in groups {
            if shouldSkipFacetGroup(group) { continue }
            let isSeriesGroup = Self.isSeriesGroup(group, activeLibraryID: activeLibraryID)
            queue(group.navigation, areSelections: Self.contents(of: group) == .selection, groupHoldsSeries: isSeriesGroup)
        }

        // A feed of groups alone has no other list that a "Series" group could repeat.
        for group in groups {
            if shouldSkipFacetGroup(group) { continue }
            let isSeriesGroup = Self.isSeriesGroup(group, activeLibraryID: activeLibraryID)
            guard isSeriesGroup || navigation.isEmpty || Self.contents(of: group) != .shelf else { continue }
            let contents = Self.contents(of: group)
            let isSelection = contents == .selection
            if isSelection, let address = Self.address(of: group), booksHosts.contains(Self.host(of: address)) {
                continue
            }
            let titleKey = Self.normalizedTitle(group.title)
            guard let list = wholeList(of: group, totalItems: groupItemTotals[titleKey], state: &state) else {
                continue
            }
            if shouldSkipFacetURL(list) || (activeLibraryID != nil && CatalogList.holdsBooksOfALibrary(at: list)) {
                continue
            }
            let key = Self.canonicalURLKey(list)
            guard queuedKeys.insert(key).inserted else {
                if state.visitedURLs.contains(key) { state.noteLinkToVisited(list, from: activeLibraryID) }
                continue
            }
            let canNameSeries = namesSeries && !isSelection && !(hasSelections && contents == .allBooks)
            targets.append(NavigationTarget(
                url: list,
                seriesContext: nil,
                namesSeries: canNameSeries,
                holdsSeries: isSeriesGroup,
                activeLibraryID: activeLibraryID,
                isInSeries: isInSeries,
                isInSelection: isInSelection || isSelection
            ))
        }

        return targets
    }

    /// Whether the crawl may follow a link of a feed, if it does not prefer others.
    private func isCrawlableCandidate(_ link: OPDSLink, activeLibraryID: String?, state: CrawlState) -> Bool {
        isCrawlableNavigationLink(link)
            && !Self.shouldSkipFacetURL(link.href, activeLibraryID: activeLibraryID, state: state)
            && !(activeLibraryID != nil && CatalogList.holdsBooksOfALibrary(at: link.href))
    }

    /// The links in a feed that each lead to one series, for the progress, the readings and `isInSeries`.
    ///
    /// - Parameter ownKeys: The addresses of the feed and of the one above it. A link back to them is no series.
    private func seriesLinks(
        navigation: [OPDSLink],
        groups: [OPDSGroup],
        holdsSeries: Bool,
        activeLibraryID: String?,
        isLibraryRoot: Bool,
        ownKeys: [String],
        state: CrawlState
    ) -> [OPDSLink] {
        func isCandidate(_ link: OPDSLink) -> Bool {
            isCrawlableCandidate(link, activeLibraryID: activeLibraryID, state: state)
        }
        let candidates = navigation.filter(isCandidate)
        // The crawl prefers these to a group of series beside them, which can be a part of what they list.
        let hasPreferredList = candidates.contains {
            Self.isSeriesHubLink($0) || (isLibraryRoot && Self.isLibraryBrowseLink($0))
        }
        guard holdsSeries || !hasPreferredList else { return [] }
        let seriesGroups = groups.filter { group in
            if Self.isSeriesGroup(group, activeLibraryID: activeLibraryID) { return true }
            return holdsSeries && Self.contents(of: group) != .selection
        }
        // Komga's OPDS 1.2 lists the series of a library in the feed of the library, where other lists can stand too.
        let ownSeries = candidates.filter { holdsSeries || isLibraryRoot && CatalogList.isOneSeries(at: $0.href) }
        let links = ownSeries + seriesGroups.flatMap(\.navigation).filter(isCandidate)
        let otherLists = state.rootURLKeys.union(ownKeys)
        return links.filter {
            !CatalogList.holdsSeries(at: $0.href) && !otherLists.contains(Self.canonicalURLKey($0.href))
        }
    }

    /// Whether each link in this group of a library is a series, as in Komga's OPDS 2.0.
    private static func isSeriesGroup(_ group: OPDSGroup, activeLibraryID: String?) -> Bool {
        activeLibraryID != nil && words(of: group.title) == "series"
    }

    /// Leaves the lists beside the preferred ones for later, except those known to show the same works.
    private func setAsideOtherLists(
        navigation: [OPDSLink],
        groups: [OPDSGroup],
        depth: Int,
        namesSeries: Bool,
        activeLibraryID: String? = nil,
        isInSeries: Bool = false,
        state: inout CrawlState
    ) {
        let booksHosts = hostsWithAllBooks(links: navigation + groups.flatMap(\.navigation), groups: groups)
        let hasAllSeries = navigation.contains(where: Self.isSeriesHubLink)
        let groupItemTotals = Self.groupItemTotalsByTitle(in: groups)
        func isRepeated(_ contents: CatalogList?, at address: URL?) -> Bool {
            // Stump has no book without a series, and translates the title of this list.
            if (hasAllSeries || activeLibraryID != nil), let address, CatalogList.holdsBooksOfALibrary(at: address) {
                return true
            }
            guard contents == .selection, let address else { return contents == .shelf }
            return booksHosts.contains(Self.host(of: address))
        }
        func shouldSkipFacetURL(_ url: URL) -> Bool {
            Self.shouldSkipFacetURL(url, activeLibraryID: activeLibraryID, state: state)
        }
        // A library can be called "Series" too, and its list is one of works like the others.
        let hasListOfAllSeries = navigation.contains { Self.isSeriesHubLink($0) && CatalogList(at: $0.href) != .allBooks }
        func setAside(_ link: OPDSLink, holding contents: CatalogList?, seriesContext: SeriesContext?) {
            if shouldSkipFacetURL(link.href) { return }
            // A Taiyaku server has one for each library, under any name. Beside a list of all series it repeats that.
            let isListOfWorks = !hasListOfAllSeries && CatalogList.holdsSeries(at: link.href)
            guard isListOfWorks || !isRepeated(contents, at: link.href) else { return }
            guard isCrawlableNavigationLink(link) else {
                state.passOver(link.href)
                return
            }
            let canNameSeries = namesSeries && (contents == nil || isListOfWorks)
            state.setAside(
                NavigationTarget(
                    url: link.href,
                    seriesContext: seriesContext,
                    namesSeries: canNameSeries,
                    activeLibraryID: activeLibraryID,
                    isInSeries: isInSeries
                ),
                depth: depth
            )
        }

        // A list beside the one of all series is not a series itself, but the lists in it can be.
        for link in navigation {
            setAside(link, holding: Self.contents(of: link), seriesContext: nil)
        }
        for group in groups {
            if activeLibraryID != nil && Self.isFacetGroup(group) { continue }
            let contents = Self.contents(of: group)
            guard !isRepeated(contents, at: Self.address(of: group)) else { continue }
            for link in group.navigation {
                let context = Self.seriesContextIfApplicable(from: link)
                setAside(link, holding: Self.contents(of: link) ?? contents, seriesContext: context)
            }
            let titleKey = Self.normalizedTitle(group.title)
            if let list = wholeList(of: group, totalItems: groupItemTotals[titleKey], state: &state) {
                if shouldSkipFacetURL(list) { continue }
                let canNameSeries = namesSeries && contents == nil
                state.setAside(
                    NavigationTarget(
                        url: list,
                        seriesContext: nil,
                        namesSeries: canNameSeries,
                        activeLibraryID: activeLibraryID,
                        isInSeries: isInSeries
                    ),
                    depth: depth
                )
            }
        }
    }

    /// The servers on which one of these lists has every book, so that those by author or tag add nothing.
    private func hostsWithAllBooks(links: [OPDSLink], groups: [OPDSGroup]) -> Set<String> {
        let lists = links.filter { isCrawlableNavigationLink($0) && Self.contents(of: $0) == .allBooks }.map(\.href)
            + groups.filter { Self.contents(of: $0) == .allBooks }.compactMap(Self.address)
        return Set(lists.map(Self.host))
    }

    private func unvisitedHubTargets(
        from hubs: [OPDSLink],
        holdsSeries: Bool,
        activeLibraryID: String?,
        isInSeries: Bool,
        isInSelection: Bool,
        state: inout CrawlState
    ) -> [NavigationTarget] {
        var targets: [NavigationTarget] = []
        for link in hubs {
            if state.visitedURLs.contains(Self.canonicalURLKey(link.href)) {
                state.noteLinkToVisited(link.href, from: activeLibraryID)
                continue
            }
            targets.append(NavigationTarget(
                url: link.href,
                seriesContext: nil,
                namesSeries: true,
                holdsSeries: holdsSeries,
                activeLibraryID: activeLibraryID,
                isInSeries: isInSeries,
                isInSelection: isInSelection || CatalogList.isFacetQueryURL(link.href)
            ))
        }
        return targets
    }

    private static func shouldSkipFacetURL(_ url: URL, activeLibraryID: String?, state: CrawlState) -> Bool {
        CatalogList.isFacetQueryURL(url) && (activeLibraryID != nil || state.hasVisitedBasePath(of: url))
    }

    private static func normalizedTitle(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func groupItemTotalsByTitle(in groups: [OPDSGroup]) -> [String: Int] {
        var totals: [String: Int] = [:]
        for group in groups {
            let key = normalizedTitle(group.title)
            guard !key.isEmpty else { continue }
            totals[key, default: 0] += group.navigation.count + group.publications.count
        }
        return totals
    }

    /// The list that a group shows only the first entries of, or may, when it does not say how many there are.
    private func wholeList(of group: OPDSGroup, totalItems: Int? = nil, state: inout CrawlState) -> URL? {
        let itemCount = totalItems ?? (group.navigation.count + group.publications.count)
        if let total = group.numberOfItems, total <= itemCount {
            return nil
        }
        if let list = Self.address(of: group) {
            return list
        }
        if group.numberOfItems != nil {
            state.noteCutOffGroup()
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

    private static let nonLibraryPathSegments: Set<String> = [
        "browse", "collections", "readlists", "keep-reading", "books", "series",
    ]

    private static let nonLibraryLeafSegments: Set<String> = [
        "browse", "collections", "readlists", "keep-reading", "books", "recommended",
    ]

    private static let libraryHubActionTitles: Set<String> = [
        "recommended", "browse", "collections", "read lists", "readlists", "keep reading",
        "latest", "latest books", "latest series", "on deck", "want to read", "continue reading",
        "recently added", "recently updated", "all collections", "all read lists", "all libraries", "libraries",
    ]

    private static func isLibrariesHubGroup(_ group: OPDSGroup) -> Bool {
        let title = normalizedTitle(group.title)
        if title == "libraries" || title == "all libraries" {
            return true
        }
        return address(of: group)?.deletingPathExtension().lastPathComponent.lowercased() == "libraries"
    }

    private static func isLibrariesHubLink(_ link: OPDSLink) -> Bool {
        let title = normalizedTitle(link.title ?? "")
        if title == "libraries" || title == "all libraries" {
            return true
        }
        return link.href.deletingPathExtension().lastPathComponent.lowercased() == "libraries"
    }

    private static func isLibraryBrowseLink(_ link: OPDSLink) -> Bool {
        if words(of: link.title ?? "") == "browse" {
            return true
        }
        let parts = link.href.deletingPathExtension().pathComponents
            .filter { $0 != "/" && !$0.isEmpty }
            .suffix(3)
            .map { $0.lowercased() }
        return parts.count == 3 && parts[0] == "libraries" && parts[2] == "browse"
    }

    private static func isGlobalLibrariesBrowseLink(_ link: OPDSLink) -> Bool {
        if words(of: link.title ?? "") == "browse" {
            return true
        }
        let parts = link.href.deletingPathExtension().pathComponents
            .filter { $0 != "/" && !$0.isEmpty }
            .suffix(2)
            .map { $0.lowercased() }
        return parts.count == 2 && parts[0] == "libraries" && ["browse", "collections", "readlists"].contains(parts[1])
    }

    private static func isFacetGroup(_ group: OPDSGroup) -> Bool {
        CatalogList.facetGroupTitles.contains(words(of: group.title))
    }

    private static func isSeriesHubLink(_ link: OPDSLink) -> Bool {
        let title = normalizedTitle(link.title ?? "")
        let path = link.href.path.lowercased()
        if title == "all series" || title == "series" {
            return true
        }
        return path.hasSuffix("/series") || CatalogList(at: link.href) == .allSeries
    }

    private static func isCatalogSectionHubLink(_ link: OPDSLink) -> Bool {
        let title = normalizedTitle(link.title ?? "")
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
        let titleWords = words(of: title)
        if allBooksTitles.contains(titleWords) { return .allBooks }
        if CatalogList.facetGroupTitles.contains(titleWords) { return .selection }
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
            return OPDSCrawlGaps.isLostConnection(error)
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

    private static func basePathKey(of urlString: String) -> String? {
        guard let url = URL(string: urlString),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        else {
            return nil
        }
        components.query = nil
        components.fragment = nil
        return components.url?.absoluteString
    }

    /// Derives a host-independent key for an OPDS library URL so library IDs and direction overrides
    /// survive server address or port moves.
    public static func libraryRemoteKey(for url: URL, rootURL: URL) -> String {
        let resolved = URL(string: url.relativeString, relativeTo: rootURL)?.absoluteURL ?? url
        let parts = resolved.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if let idx = parts.lastIndex(where: { $0.lowercased() == "libraries" }),
           idx + 1 < parts.count
        {
            let remaining = parts[(idx + 1)...]
            if let first = remaining.first, !nonLibraryPathSegments.contains(first.lowercased()) {
                return remaining.joined(separator: "/")
            }
        }
        let components = URLComponents(url: resolved, resolvingAgainstBaseURL: true)
        var normalizedPath = components?.path ?? resolved.path
        while normalizedPath.count > 1 && normalizedPath.hasSuffix("/") {
            normalizedPath.removeLast()
        }
        if let query = components?.query, !query.isEmpty {
            return "\(normalizedPath)?\(query)"
        }
        return normalizedPath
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
        return seriesID(sourceID: sourceID, contextID: contextID, contextTitle: contextTitle)
            ?? "\(sourceID):standalone:\(publication.id)"
    }

    /// The `Series.id` that a list of books gives to those that name no series: from the ID of the list, or else from
    /// its title. Nil when it has neither.
    public static func seriesID(sourceID: String, contextID: String?, contextTitle: String?) -> String? {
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
        return nil
    }

    /// The number of a book in its series: the position that its feed gives, or else the number in its title.
    public static func volumeNumber(of publication: OPDSPublication) -> Double? {
        publication.series?.position ?? extractVolumeNumber(from: publication.title)
    }

    // MARK: - Library Normalization

    /// The `Volume.id` that a crawl gives a publication. A volume that has moved has another one in the library.
    public static func volumeID(of publication: OPDSPublication, sourceID: String) -> String {
        "\(sourceID):vol:\(publication.id)"
    }

    private func normalize(
        collected: [CollectedPublication],
        sourceID: String
    ) -> (
        series: [Series],
        volumes: [Volume],
        editions: [Edition],
        seriesLibraryIDs: [String: Set<String>]
    ) {
        var seriesList: [Series] = []
        var seriesIndexByKey: [String: Int] = [:]
        var hasExplicitSeriesCover: Set<String> = []
        var bestCoverVolumeNumber: [String: Double] = [:]
        var seriesLibraryIDs: [String: Set<String>] = [:]
        var volumes: [Volume] = []
        var editions: [Edition] = []

        for item in collected {
            let pub = item.publication
            let volumeNumber = Self.volumeNumber(of: pub)
            let volumeID = Self.volumeID(of: pub, sourceID: sourceID)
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

            if !item.libraryIDs.isEmpty {
                seriesLibraryIDs[seriesID, default: []].formUnion(item.libraryIDs)
            }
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

        return (series: seriesList, volumes: volumes, editions: editions, seriesLibraryIDs: seriesLibraryIDs)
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

    static func validateSuccess(_ response: HTTPURLResponse, data: Data) throws {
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
