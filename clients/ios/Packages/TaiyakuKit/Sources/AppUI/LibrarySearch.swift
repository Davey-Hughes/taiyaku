import CoreModels
import Foundation
import Observation
import Storage
import TaiyakuAPI

private struct LibrarySearchText: Sendable {
    private static let separators = Set("-_‐‑‒–—―·・.,:;!?\"'‘’“”()[]{}【】「」『』、。…".unicodeScalars)
    private static let latinAccents = try! NSRegularExpression(pattern: #"(\p{Script=Latin})\p{M}+"#)

    let literal: String
    let compact: String

    init(_ text: String) {
        let folded: String
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            folded = text.lowercased()
        } else {
            let decomposed = text.precomposedStringWithCompatibilityMapping
                .folding(options: .caseInsensitive, locale: nil)
                .decomposedStringWithCanonicalMapping
            // Keep marks on other scripts, including kana voicing.
            folded = Self.latinAccents.stringByReplacingMatches(
                in: decomposed, range: NSRange(decomposed.startIndex..<decomposed.endIndex, in: decomposed),
                withTemplate: "$1"
            ).precomposedStringWithCanonicalMapping
        }
        literal = folded
        compact = String(String.UnicodeScalarView(folded.unicodeScalars.filter {
            !$0.properties.isWhitespace && !Self.separators.contains($0)
        }))
    }
}

struct LibrarySearchLookup: Sendable {
    struct Target: Sendable {
        let sourceID: String
        let libraryID: Int?

        func matches(in grid: TaiyakuLibraryGridDTO) -> [String] {
            grid.series.map { TaiyakuClient.seriesID(sourceID: sourceID, remoteID: $0.id) }
                + grid.unfiled.map { TaiyakuClient.unfiledSeriesID(sourceID: sourceID, slug: $0.slug) }
        }
    }

    struct RemoteMatches: Sendable {
        var ids: Set<String>
        var isComplete: Bool
    }

    private struct Metadata: Sendable {
        let seriesID: String
        let title: LibrarySearchText
        let author: LibrarySearchText?

        init(seriesID: String, title: String, author: String?) {
            self.seriesID = seriesID
            self.title = LibrarySearchText(title)
            self.author = author.map(LibrarySearchText.init)
        }
    }

    let targets: [Target]
    private let series: [Series]
    private let metadata: [Metadata]

    init?(scope: LibraryScope, sources: [Source], libraries: [TaiyakuLibrary], catalog: CatalogStore) throws {
        let sourceID: String?
        let library: TaiyakuLibrary?
        switch scope {
        case .all:
            sourceID = nil
            library = nil
        case .source(let id):
            guard sources.contains(where: { $0.id == id }) else { return nil }
            sourceID = id
            library = nil
        case .taiyakuLibrary(let id, let libraryID):
            guard sources.contains(where: { $0.id == id && $0.kind == .taiyaku }),
                  let resolved = libraries.first(where: { $0.id == libraryID && $0.sourceID == id })
            else { return nil }
            sourceID = id
            library = resolved
        }

        targets = sources.filter { $0.kind == .taiyaku && (sourceID == nil || $0.id == sourceID) }
            .map { Target(sourceID: $0.id, libraryID: library?.remoteID) }
        // A missing scoped author must not match a credit from another library's cover.
        series = try catalog.fetchSeries(
            sourceID: sourceID,
            taiyakuLibraryID: library?.id,
            includeEPUBOnly: true,
            fallbackToGlobalAuthor: false
        )
        let volumes = try catalog.fetchVolumeSearchMetadata(sourceID: sourceID, taiyakuLibraryID: library?.id)
        metadata = series.map { Metadata(seriesID: $0.id, title: $0.title, author: $0.author) }
            + volumes.map { Metadata(seriesID: $0.seriesID, title: $0.title, author: $0.author) }
    }

    func localMatches(query: String) -> Set<String> {
        let normalized = LibrarySearchText(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let ignoresSeparators = normalized.literal.unicodeScalars.contains {
            $0.properties.isAlphabetic || $0.properties.numericType != nil
        }
        let key = ignoresSeparators ? normalized.compact : normalized.literal
        guard !key.isEmpty else { return [] }

        func matches(_ text: LibrarySearchText) -> Bool {
            (ignoresSeparators ? text.compact : text.literal).range(of: key, options: .literal) != nil
        }

        return Set(metadata.lazy.filter { matches($0.title) || $0.author.map(matches) == true }.map(\.seriesID))
    }

    func items(localIDs: Set<String>, remoteMatches: [String: RemoteMatches]) -> [Series] {
        // Keep the current scope's cards, counts, and order. The search payload may
        // list works that have yet to be refreshed.
        series.filter { item in
            let remote = remoteMatches[item.sourceID]
            return remote?.ids.contains(item.id) == true
                || (remote?.isComplete != true && localIDs.contains(item.id))
        }
    }
}

@MainActor
@Observable
final class LibrarySearch {
    struct Request: Hashable, Sendable {
        let query: String
        let scope: LibraryScope
        let dataVersion: Int
        let membershipVersion: Int
        let sourceVersion: Int

        init(query: String, scope: LibraryScope, dataVersion: Int, membershipVersion: Int = 0, sourceVersion: Int = 0) {
            self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
            self.scope = scope
            self.dataVersion = dataVersion
            self.membershipVersion = membershipVersion
            self.sourceVersion = sourceVersion
        }

        func sharesSearch(with other: Self) -> Bool {
            query == other.query && scope == other.scope && sourceVersion == other.sourceVersion
        }
    }

    struct SourceRow: Identifiable {
        let source: Source
        let items: [Series]
        var id: String { source.id }
    }

    struct Presentation {
        var items: [Series] = []
        var isSearching = false
        var isIncomplete = false
        var hasUncachedMatches = false

        var showsInlineRefresh: Bool {
            hasUncachedMatches && !isSearching && !items.isEmpty
        }

        func sourceRows(scope: LibraryScope, sources: [Source]) -> [SourceRow]? {
            guard scope == .all, sources.count > 1 else { return nil }
            let groups = Dictionary(grouping: items, by: \.sourceID)
            return sources.compactMap { source in
                guard let matches = groups[source.id] else { return nil }
                return SourceRow(source: source, items: matches)
            }
        }

        func emptyState(query: String) -> LibraryEmptyState? {
            guard items.isEmpty && !isSearching else { return nil }
            if hasUncachedMatches { return .searchNeedsRefresh }
            return isIncomplete ? .searchUnavailable(query: query) : .searchNoMatches(query: query)
        }
    }

    private enum RemoteOutcome: Sendable {
        case matches(LibrarySearchLookup.RemoteMatches)
        case denied
        case unavailable
    }

    private actor CatalogWorker {
        struct Match: Sendable {
            let lookup: LibrarySearchLookup
            let ids: Set<String>
            let items: [Series]
        }

        private var cached: (scope: LibraryScope, dataVersion: Int, sourceVersion: Int, lookup: LibrarySearchLookup?)?

        func search(
            _ request: Request,
            retaining remoteMatches: [String: LibrarySearchLookup.RemoteMatches],
            load: @Sendable () throws -> LibrarySearchLookup?
        ) throws -> Match? {
            try Task.checkCancellation()
            if cached?.scope != request.scope || cached?.dataVersion != request.dataVersion
                || cached?.sourceVersion != request.sourceVersion {
                cached = (request.scope, request.dataVersion, request.sourceVersion, try load())
            }
            try Task.checkCancellation()
            guard let lookup = cached?.lookup else { return nil }
            let ids = lookup.localMatches(query: request.query)
            return Match(lookup: lookup, ids: ids, items: lookup.items(localIDs: ids, remoteMatches: remoteMatches))
        }

        func items(for match: Match, remoteMatches: [String: LibrarySearchLookup.RemoteMatches]) -> [Series] {
            match.lookup.items(localIDs: match.ids, remoteMatches: remoteMatches)
        }
    }

    private struct CachedResult {
        let presentation: Presentation
        let remoteMatchesBySource: [String: LibrarySearchLookup.RemoteMatches]
    }

    private static let maxCachedResults = 24

    private let debounce: Duration
    private let catalogWorker = CatalogWorker()
    private var currentRequest: Request?
    private var current = Presentation()
    @ObservationIgnored private var remoteMatchesBySource: [String: LibrarySearchLookup.RemoteMatches] = [:]
    private var cachedResults: [Request: CachedResult] = [:]
    @ObservationIgnored private var cacheOrder: [Request] = []
    @ObservationIgnored private var generation: UInt64 = 0

    init(debounce: Duration = .milliseconds(250)) {
        self.debounce = debounce
    }

    private func storeCache(_ result: CachedResult, for request: Request) {
        cachedResults[request] = result
        cacheOrder.removeAll { $0 == request }
        cacheOrder.append(request)
        while cacheOrder.count > Self.maxCachedResults {
            let evicted = cacheOrder.removeFirst()
            cachedResults.removeValue(forKey: evicted)
        }
    }

    private func removeCache(for request: Request) {
        cachedResults.removeValue(forKey: request)
        cacheOrder.removeAll { $0 == request }
    }

    private func clearCache() {
        cachedResults.removeAll()
        cacheOrder.removeAll()
    }

    private func pruneCache(matching request: Request) {
        let stale = cachedResults.keys.filter {
            $0.dataVersion != request.dataVersion
                || $0.membershipVersion != request.membershipVersion
                || $0.sourceVersion != request.sourceVersion
        }
        guard !stale.isEmpty else { return }
        for key in stale {
            cachedResults.removeValue(forKey: key)
        }
        cacheOrder.removeAll { cachedResults[$0] == nil }
    }

    func presentation(for request: Request) -> Presentation {
        guard !request.query.isEmpty else { return Presentation() }
        if let currentRequest, request.sharesSearch(with: currentRequest) {
            if request == currentRequest { return current }
            // Detail hydration can change metadata but cannot remove a series card.
            // Other reloads must confirm membership before showing the old hits.
            guard request.membershipVersion == currentRequest.membershipVersion else {
                return Presentation(isSearching: true)
            }
            return Presentation(items: current.items, isSearching: true)
        }
        if let cached = cachedResults[request] {
            return cached.presentation
        }
        return Presentation(isSearching: true)
    }

    func run(
        _ request: Request,
        load: @Sendable () throws -> LibrarySearchLookup?,
        fetch: @escaping @Sendable (LibrarySearchLookup.Target, String) async throws -> TaiyakuLibraryGridDTO?
    ) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        let expected = generation
        if request.query.isEmpty {
            clearCache()
            currentRequest = nil
            current = Presentation()
            remoteMatchesBySource.removeAll()
            return
        }
        pruneCache(matching: request)
        if currentRequest != request, let cached = cachedResults[request] {
            currentRequest = request
            current = cached.presentation
            remoteMatchesBySource = cached.remoteMatchesBySource
            return
        }
        let revalidating = currentRequest.map { request.sharesSearch(with: $0) } ?? false
        if !revalidating {
            currentRequest = nil
            current = Presentation()
            remoteMatchesBySource.removeAll()
        }

        func isCurrent() -> Bool { generation == expected && !Task.isCancelled }

        if !revalidating {
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }
        }
        guard isCurrent() else { return }

        let local: CatalogWorker.Match?
        do {
            local = try await catalogWorker.search(request, retaining: remoteMatchesBySource, load: load)
        } catch {
            if isCurrent() {
                currentRequest = request
                current = Presentation(isIncomplete: true)
                remoteMatchesBySource.removeAll()
                removeCache(for: request)
            }
            return
        }
        guard isCurrent() else { return }
        currentRequest = request
        guard let local else {
            current = Presentation()
            remoteMatchesBySource.removeAll()
            removeCache(for: request)
            return
        }

        let lookup = local.lookup
        current = Presentation(items: local.items, isSearching: !lookup.targets.isEmpty)
        guard !lookup.targets.isEmpty else {
            storeCache(CachedResult(presentation: current, remoteMatchesBySource: remoteMatchesBySource), for: request)
            return
        }

        await withTaskGroup(of: (String, RemoteOutcome).self) { group in
            for target in lookup.targets {
                group.addTask {
                    do {
                        guard let grid = try await fetch(target, request.query) else {
                            return (target.sourceID, .unavailable)
                        }
                        let matches = LibrarySearchLookup.RemoteMatches(
                            ids: Set(target.matches(in: grid)),
                            isComplete: grid.searchVersion == 2
                        )
                        return (target.sourceID, .matches(matches))
                    } catch TaiyakuAPIError.unauthorized, TaiyakuAPIError.httpStatus(403, _) {
                        return (target.sourceID, .denied)
                    } catch {
                        return (target.sourceID, .unavailable)
                    }
                }
            }
            for await (sourceID, outcome) in group {
                guard isCurrent() else {
                    group.cancelAll()
                    return
                }
                var updated = remoteMatchesBySource
                switch outcome {
                case .matches(let matches):
                    updated[sourceID] = matches
                case .denied:
                    updated.removeValue(forKey: sourceID)
                case .unavailable:
                    updated[sourceID]?.isComplete = false
                }
                let items = await catalogWorker.items(for: local, remoteMatches: updated)
                guard isCurrent() else {
                    group.cancelAll()
                    return
                }
                if case .matches(let matches) = outcome {
                    // Refresh can add a missing card before the next server reply.
                    // Keep its ID; the scoped catalog still decides which cards can be shown.
                    if !matches.ids.isSubset(of: items.lazy.map(\.id)) {
                        current.hasUncachedMatches = true
                    }
                } else {
                    current.isIncomplete = true
                }
                remoteMatchesBySource = updated
                current.items = items
            }
            guard isCurrent() else { return }
            current.isSearching = false
            if !current.isIncomplete {
                storeCache(CachedResult(presentation: current, remoteMatchesBySource: remoteMatchesBySource), for: request)
            } else {
                removeCache(for: request)
            }
        }
    }
}
