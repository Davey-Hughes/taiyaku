import CoreModels
import Foundation
import Observation
import Storage
import TaiyakuAPI

private struct LibrarySearchText: Sendable {
    private static let separators = Set("-_‐‑‒–—―·・.,:;!?\"'‘’“”()[]{}【】「」『』、。…".unicodeScalars)
    private static let latinAccents = try! NSRegularExpression(pattern: #"(\p{Script=Latin})\p{M}+"#)

    let literal: String
    let tokens: [String]
    let canonical: String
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
        var splitTokens: [String] = []
        var run: [Unicode.Scalar] = []
        for scalar in folded.unicodeScalars {
            if scalar.properties.isWhitespace || Self.separators.contains(scalar) {
                if !run.isEmpty {
                    splitTokens.append(String(String.UnicodeScalarView(run)))
                    run.removeAll(keepingCapacity: true)
                }
            } else {
                run.append(scalar)
            }
        }
        if !run.isEmpty {
            splitTokens.append(String(String.UnicodeScalarView(run)))
        }
        literal = folded
        tokens = splitTokens
        canonical = splitTokens.joined(separator: " ")
        compact = splitTokens.joined()
    }
}

private struct PreparedQuery: Sendable {
    let literal: [UInt8]
    let canonical: [UInt8]
    let spaceCanonical: [UInt8]
    let compact: [UInt8]
    let ignoresSeparators: Bool

    init?(_ raw: String) {
        let normalized = LibrarySearchText(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        let ignores = normalized.literal.unicodeScalars.contains {
            $0.properties.isAlphabetic || $0.properties.numericType != nil
        }
        if !ignores {
            let lit = Array(normalized.literal.utf8)
            guard !lit.isEmpty else { return nil }
            literal = lit
            canonical = []
            spaceCanonical = []
            compact = []
            ignoresSeparators = false
            return
        }
        let canon = Array(normalized.canonical.utf8)
        let comp = Array(normalized.compact.utf8)
        guard !comp.isEmpty else { return nil }
        literal = Array(normalized.literal.utf8)
        canonical = canon
        spaceCanonical = [0x20] + canon
        compact = comp
        ignoresSeparators = true
    }
}

private func utf8StartsWith(_ haystack: [UInt8], _ needle: [UInt8], from offset: Int = 0) -> Bool {
    guard haystack.count - offset >= needle.count else { return false }
    for i in needle.indices {
        if haystack[offset + i] != needle[i] { return false }
    }
    return true
}

private func utf8Index(of needle: [UInt8], in haystack: [UInt8], from offset: Int = 0) -> Int? {
    guard !needle.isEmpty, haystack.count - offset >= needle.count else { return nil }
    let lastStart = haystack.count - needle.count
    var i = offset
    while i <= lastStart {
        if utf8StartsWith(haystack, needle, from: i) { return i }
        i += 1
    }
    return nil
}

/// Assigns the lowest matching tier from `docs/contracts/library-search-ranking.json`,
/// operating on UTF-8 bytes to match Rust's `score_text` without grapheme-cluster drift.
private func score(query: PreparedQuery, against text: LibrarySearchText) -> Int? {
    if !query.ignoresSeparators {
        let tLit = Array(text.literal.utf8)
        if tLit == query.literal { return 0 }
        if utf8StartsWith(tLit, query.literal) { return 2 }
        if utf8Index(of: query.literal, in: tLit) != nil { return 5 }
        return nil
    }

    guard !text.tokens.isEmpty else { return nil }
    let tCompact = Array(text.compact.utf8)
    guard utf8Index(of: query.compact, in: tCompact) != nil else { return nil }

    let tCanon = Array(text.canonical.utf8)
    if tCanon == query.canonical { return 0 }
    if utf8StartsWith(tCanon, query.canonical) {
        if tCanon.count > query.canonical.count, tCanon[query.canonical.count] == 0x20 {
            return 1
        }
        return 2
    }
    // Check every occurrence so an earlier word-start hit does not hide a later whole-word hit.
    var sawWordStart = false
    var searchFrom = 0
    while let start = utf8Index(of: query.spaceCanonical, in: tCanon, from: searchFrom) {
        let end = start + query.spaceCanonical.count
        if end == tCanon.count || tCanon[end] == 0x20 {
            return 3
        }
        sawWordStart = true
        searchFrom = start + 1
    }
    if sawWordStart { return 4 }
    if utf8Index(of: query.canonical, in: tCanon) != nil { return 5 }
    if tCompact == query.compact { return 6 }
    if utf8StartsWith(tCompact, query.compact) { return 7 }
    var offset = 0
    for token in text.tokens.dropLast() {
        offset += token.utf8.count
        if utf8StartsWith(tCompact, query.compact, from: offset) {
            return 8
        }
    }
    return 9
}

/// Encodes `title` into bytes whose lexicographic order matches `taiyaku_read::digit_run_cmp`.
/// Unlike `ArchivePageRules.sortKey`, decimal points do not join digits so `Vol 1.5` precedes `Vol 1.10`.
private func digitRunSortKey(_ title: String) -> [UInt8] {
    let bytes = Array(title.utf8)
    func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
    var key: [UInt8] = []
    var i = 0
    while i < bytes.count {
        let start = i
        if isDigit(bytes[i]) {
            while i < bytes.count, isDigit(bytes[i]) { i += 1 }
            let number = nearestIntegerDouble(to: bytes[start..<i])
            // Reserve byte 0 for numbers so digit runs precede text and delimit adjacent text runs.
            key.append(0)
            withUnsafeBytes(of: number.bitPattern.bigEndian) { key.append(contentsOf: $0) }
        } else {
            while i < bytes.count, !isDigit(bytes[i]) { i += 1 }
            // UTF-8 stops at 0xF4, so adding 1 leaves 0 reserved for numbers without overflowing.
            key.append(contentsOf: lowercasedLikeRust(bytes[start..<i]).lazy.map { $0 + 1 })
        }
    }
    return key
}

/// Matches Rust's `str::parse::<f64>` for ASCII integer digit runs without passing more than
/// 19 digits to the system parser.
private func nearestIntegerDouble(to run: ArraySlice<UInt8>) -> Double {
    let digits = run.drop { $0 == 0x30 }
    if digits.isEmpty { return 0 }
    if digits.count <= 19 { return Double(String(decoding: digits, as: UTF8.self)) ?? .infinity }
    if digits.count > 309 { return .infinity }

    let values = digits.map { UInt64($0 - 0x30) }
    let head = values.prefix(18).reduce(0) { $0 * 10 + $1 }
    let exponent = values.count - 18
    let low = strtod("\(head)e\(exponent)", nil)
    let high = strtod("\(head + 1)e\(exponent)", nil)
    if low == high { return low }

    var number: [UInt64] = []
    for digit in values { multiply(&number, by: 10, adding: digit) }
    let significand = low.significandBitPattern | (low.isNormal ? 1 << 52 : 0)
    let twos = Int(max(low.exponentBitPattern, 1)) - 1076
    var boundary = [2 * significand + 1]
    multiply(&boundary, by: 2, times: twos)
    multiply(&number, by: 2, times: -twos)

    if number == boundary { return significand % 2 == 0 ? low : high }
    let isBelow = number.count == boundary.count
        ? number.reversed().lexicographicallyPrecedes(boundary.reversed())
        : number.count < boundary.count
    return isBelow ? low : high
}

private func multiply(_ words: inout [UInt64], by factor: UInt64, adding addend: UInt64 = 0) {
    var carry = addend
    for i in words.indices {
        let product = words[i].multipliedFullWidth(by: factor)
        let (low, overflow) = product.low.addingReportingOverflow(carry)
        words[i] = low
        carry = product.high + (overflow ? 1 : 0)
    }
    if carry > 0 { words.append(carry) }
}

private func multiply(_ words: inout [UInt64], by base: UInt64, times: Int) {
    var left = times
    while left > 0 {
        var factor = base
        left -= 1
        while left > 0, factor <= UInt64.max / base {
            factor *= base
            left -= 1
        }
        multiply(&words, by: factor)
    }
}

/// Lowercases as Rust's `str::to_lowercase`, including final Greek sigma.
private func lowercasedLikeRust(_ text: ArraySlice<UInt8>) -> [UInt8] {
    if text.allSatisfy({ $0 < 0x80 }) {
        return text.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }
    }
    let run = Array(String(decoding: text, as: UTF8.self).unicodeScalars)
    func meetsCased(_ scalars: some Sequence<Unicode.Scalar>) -> Bool {
        scalars.first { !$0.properties.isCaseIgnorable }?.properties.isCased ?? false
    }
    return run.indices.flatMap { i in
        if run[i] == "\u{3A3}", meetsCased(run[..<i].reversed()), !meetsCased(run[(i + 1)...]) {
            return "\u{3C2}".utf8
        }
        return run[i].properties.lowercaseMapping.utf8
    }
}

struct LibrarySearchLookup: Sendable {
    struct MatchRank: Comparable, Sendable {
        let tier: Int
        let field: Int

        static let bestPossible = MatchRank(tier: 0, field: 0)

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.tier, lhs.field) < (rhs.tier, rhs.field)
        }
    }

    /// A server to search, narrowed to one of its libraries or groups if either is set.
    struct Target: Sendable {
        let sourceID: String
        let libraryID: Int?
        var groupID: Int?

        func matches(in grid: TaiyakuLibraryGridDTO) -> [String] {
            let fallback = grid.series.map { TaiyakuClient.seriesID(sourceID: sourceID, remoteID: $0.id) }
                + grid.unfiled.map { TaiyakuClient.unfiledSeriesID(sourceID: sourceID, slug: $0.slug) }
            guard let order = grid.order else { return fallback }
            let known = Set(fallback)
            var seen = Set<String>()
            var ordered: [String] = []
            ordered.reserveCapacity(fallback.count)
            for ref in order {
                let id: String
                switch ref {
                case .series(let remoteID):
                    id = TaiyakuClient.seriesID(sourceID: sourceID, remoteID: remoteID)
                case .unfiled(let slug):
                    id = TaiyakuClient.unfiledSeriesID(sourceID: sourceID, slug: slug)
                }
                if known.contains(id), seen.insert(id).inserted {
                    ordered.append(id)
                }
            }
            for id in fallback where seen.insert(id).inserted {
                ordered.append(id)
            }
            return ordered
        }
    }

    struct RemoteMatches: Sendable {
        var orderedIDs: [String]
        var ids: Set<String>
        var rankIndex: [String: Int]
        var isComplete: Bool
        var hasServerOrder: Bool

        init(orderedIDs: [String], isComplete: Bool, hasServerOrder: Bool) {
            self.orderedIDs = orderedIDs
            self.ids = Set(orderedIDs)
            var index: [String: Int] = [:]
            index.reserveCapacity(orderedIDs.count)
            for (offset, id) in orderedIDs.enumerated() where index[id] == nil {
                index[id] = offset
            }
            self.rankIndex = index
            self.isComplete = isComplete
            self.hasServerOrder = hasServerOrder
        }
    }

    private struct Metadata: Sendable {
        let seriesID: String
        let title: LibrarySearchText
        let titleField: Int
        let author: LibrarySearchText?

        init(seriesID: String, title: String, titleField: Int, author: String?) {
            self.seriesID = seriesID
            self.title = LibrarySearchText(title)
            self.titleField = titleField
            self.author = author.map(LibrarySearchText.init)
        }
    }

    let targets: [Target]
    private let series: [Series]
    private let metadata: [Metadata]

    init?(
        scope: LibraryScope,
        sources: [Source],
        libraries: [TaiyakuLibrary],
        groups: [TaiyakuLibraryGroup] = [],
        opdsLibraries: [OPDSLibrary] = [],
        catalog: CatalogStore
    ) throws {
        let sourceID: String?
        var library: TaiyakuLibrary?
        var group: TaiyakuLibraryGroup?
        var opdsLibraryID: String?
        switch scope {
        case .all:
            sourceID = nil
        case .source(let id):
            guard sources.contains(where: { $0.id == id }) else { return nil }
            sourceID = id
        case .taiyakuLibrary(let id, let libraryID):
            guard sources.contains(where: { $0.id == id && $0.kind == .taiyaku }),
                  let resolved = libraries.first(where: { $0.id == libraryID && $0.sourceID == id })
            else { return nil }
            sourceID = id
            library = resolved
        case .taiyakuGroup(let id, let groupID):
            guard sources.contains(where: { $0.id == id && $0.kind == .taiyaku }),
                  let resolved = groups.first(where: { $0.id == groupID && $0.sourceID == id })
            else { return nil }
            sourceID = id
            group = resolved
        case .opdsLibrary(let id, let libraryID):
            guard sources.contains(where: { $0.id == id && $0.kind == .opds }),
                  opdsLibraries.contains(where: { $0.id == libraryID && $0.sourceID == id })
            else { return nil }
            sourceID = id
            opdsLibraryID = libraryID
        }

        targets = sources.filter { $0.kind == .taiyaku && (sourceID == nil || $0.id == sourceID) }
            .map { Target(sourceID: $0.id, libraryID: library?.remoteID, groupID: group?.remoteID) }
        // A missing scoped author must not match a credit from another library's cover.
        series = try catalog.fetchSeries(
            sourceID: sourceID,
            taiyakuLibraryID: library?.id,
            taiyakuGroupID: group?.id,
            opdsLibraryID: opdsLibraryID,
            includeEPUBOnly: true,
            fallbackToGlobalAuthor: false
        )
        let volumes = try catalog.fetchVolumeSearchMetadata(
            sourceID: sourceID,
            taiyakuLibraryID: library?.id,
            taiyakuGroupID: group?.id,
            opdsLibraryID: opdsLibraryID
        )
        metadata = series.map { Metadata(seriesID: $0.id, title: $0.title, titleField: 0, author: $0.author) }
            + volumes.map { Metadata(seriesID: $0.seriesID, title: $0.title, titleField: 2, author: $0.author) }
    }

    func localMatchRanks(query: String) -> [String: MatchRank] {
        guard let prepared = PreparedQuery(query) else { return [:] }
        var ranks: [String: MatchRank] = [:]
        for entry in metadata {
            if ranks[entry.seriesID] == .bestPossible { continue }
            if let tier = score(query: prepared, against: entry.title) {
                let candidate = MatchRank(tier: tier, field: entry.titleField)
                if let current = ranks[entry.seriesID] {
                    if candidate < current { ranks[entry.seriesID] = candidate }
                } else {
                    ranks[entry.seriesID] = candidate
                }
            }
            if let author = entry.author, ranks[entry.seriesID] != .bestPossible,
               let tier = score(query: prepared, against: author) {
                let candidate = MatchRank(tier: tier, field: 3)
                if let current = ranks[entry.seriesID] {
                    if candidate < current { ranks[entry.seriesID] = candidate }
                } else {
                    ranks[entry.seriesID] = candidate
                }
            }
        }
        return ranks
    }

    func localMatches(query: String) -> Set<String> {
        Set(localMatchRanks(query: query).keys)
    }

    func items(localRanks: [String: MatchRank], remoteMatches: [String: RemoteMatches]) -> [Series] {
        // Keep the current scope's cards and counts; rank within each source so sourceRows preserves order.
        var sourceOrder: [String] = []
        var bySource: [String: [(index: Int, item: Series)]] = [:]
        for (index, item) in series.enumerated() {
            let remote = remoteMatches[item.sourceID]
            let keep: Bool
            if remote?.isComplete == true {
                keep = remote?.ids.contains(item.id) == true
            } else {
                keep = remote?.ids.contains(item.id) == true || localRanks[item.id] != nil
            }
            guard keep else { continue }
            if bySource[item.sourceID] == nil { sourceOrder.append(item.sourceID) }
            bySource[item.sourceID, default: []].append((index, item))
        }

        var result: [Series] = []
        for sourceID in sourceOrder {
            guard let entries = bySource[sourceID] else { continue }
            let remote = remoteMatches[sourceID]
            if remote?.isComplete == true, remote?.hasServerOrder == true, let rankIndex = remote?.rankIndex {
                result.append(contentsOf: entries.sorted { lhs, rhs in
                    (rankIndex[lhs.item.id] ?? .max, lhs.index) < (rankIndex[rhs.item.id] ?? .max, rhs.index)
                }.map(\.item))
            } else {
                let rankIndex = remote?.rankIndex ?? [:]
                let decorated = entries.map { entry in
                    (
                        index: entry.index,
                        item: entry.item,
                        localRank: localRanks[entry.item.id],
                        titleKey: digitRunSortKey(entry.item.title),
                        isBook: entry.item.itemKind == .book ? 1 : 0,
                        remoteIndex: rankIndex[entry.item.id] ?? .max
                    )
                }
                result.append(contentsOf: decorated.sorted { lhs, rhs in
                    switch (lhs.localRank, rhs.localRank) {
                    case let (lRank?, rRank?):
                        if lRank != rRank { return lRank < rRank }
                        if lhs.titleKey != rhs.titleKey {
                            return lhs.titleKey.lexicographicallyPrecedes(rhs.titleKey)
                        }
                        if lhs.isBook != rhs.isBook { return lhs.isBook < rhs.isBook }
                        return lhs.index < rhs.index
                    case (_?, nil):
                        return true
                    case (nil, _?):
                        return false
                    case (nil, nil):
                        return (lhs.remoteIndex, lhs.index) < (rhs.remoteIndex, rhs.index)
                    }
                }.map(\.item))
            }
        }
        return result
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

        /// Whether typing, deleting or correcting letters at the end leads from one query to the other. An input method
        /// can replace the last two letters at once.
        func continuesTyping(of other: Self) -> Bool {
            let shared = query.commonPrefix(with: other.query).count
            return shared > 0 && shared >= min(query.count, other.query.count) - 2
        }

        /// Whether every series that `other` found can still be shown for this one.
        func canHoldResults(of other: Self) -> Bool {
            scope == other.scope && membershipVersion == other.membershipVersion && sourceVersion == other.sourceVersion
        }
    }

    /// Stands over the results. `group` is the one searched, where nothing else says so.
    nonisolated static func resultsHeading(inGroup group: String?) -> String {
        group.map { "Search Results in \($0)" } ?? "Search Results"
    }

    struct SourceRow: Identifiable {
        let source: Source
        let items: [Series]
        /// The query that found `items`.
        var query = ""
        var id: String { source.id }
    }

    struct Presentation {
        var items: [Series] = []
        var isSearching = false
        var isIncomplete = false
        var hasUncachedMatches = false
        /// The query that found `items`, which is the one before while the next still looks.
        var query = ""
        /// For each source whose row stands from an earlier query, the query that found the row.
        var heldQueries: [String: String] = [:]
        /// Whether this is the whole outcome of the query before, and stands while the next still looks.
        var isHeldOutcome = false

        /// Whether nothing is found yet and nothing stands from before.
        var isBlank: Bool {
            items.isEmpty && isSearching && !isHeldOutcome
        }

        var showsInlineRefresh: Bool {
            hasUncachedMatches && !items.isEmpty
        }

        func sourceRows(scope: LibraryScope, sources: [Source]) -> [SourceRow]? {
            guard scope == .all, sources.count > 1 else { return nil }
            let groups = Dictionary(grouping: items, by: \.sourceID)
            return sources.compactMap { source in
                guard let matches = groups[source.id] else { return nil }
                return SourceRow(source: source, items: matches, query: heldQueries[source.id] ?? query)
            }
        }

        func emptyState() -> LibraryEmptyState? {
            guard items.isEmpty, !isBlank else { return nil }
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
            let ranks: [String: LibrarySearchLookup.MatchRank]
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
            let ranks = lookup.localMatchRanks(query: request.query)
            return Match(lookup: lookup, ranks: ranks, items: lookup.items(localRanks: ranks, remoteMatches: remoteMatches))
        }

        func items(for match: Match, remoteMatches: [String: LibrarySearchLookup.RemoteMatches]) -> [Series] {
            match.lookup.items(localRanks: match.ranks, remoteMatches: remoteMatches)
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
    /// The last search begun, whether or not it got as far as showing anything.
    @ObservationIgnored private var lastRequest: Request?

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
        if request == currentRequest { return current }
        if let cached = cachedResults[request] {
            return cached.presentation
        }
        // The old hits stand until the new ones are in, so that the list does not empty at each letter.
        // Detail hydration can change metadata but cannot remove a series card.
        // Other reloads must confirm membership before showing the old hits.
        guard let currentRequest, request.canHoldResults(of: currentRequest) else {
            return Presentation(isSearching: true)
        }
        var held = current
        held.isHeldOutcome = current.isHeldOutcome || !current.isSearching
        held.isSearching = true
        return held
    }

    func run(
        _ request: Request,
        load: @Sendable () throws -> LibrarySearchLookup?,
        fetch: @escaping @Sendable (LibrarySearchLookup.Target, String) async throws -> TaiyakuLibraryGridDTO?
    ) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        let expected = generation
        let isAnotherSearch = lastRequest != request
        lastRequest = request
        if request.query.isEmpty {
            clearCache()
            currentRequest = nil
            current = Presentation()
            remoteMatchesBySource.removeAll()
            return
        }
        pruneCache(matching: request)
        if isAnotherSearch, let cached = cachedResults[request] {
            currentRequest = request
            current = cached.presentation
            remoteMatchesBySource = cached.remoteMatchesBySource
            return
        }
        let revalidating = currentRequest.map { request.sharesSearch(with: $0) } ?? false

        func isCurrent() -> Bool { generation == expected && !Task.isCancelled }

        if !revalidating {
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }
        }
        guard isCurrent() else { return }

        var remoteMatches = revalidating ? remoteMatchesBySource : [:]
        func show(_ presentation: Presentation) {
            currentRequest = request
            current = presentation
            remoteMatchesBySource = remoteMatches
        }

        let local: CatalogWorker.Match?
        do {
            local = try await catalogWorker.search(request, retaining: remoteMatches, load: load)
        } catch {
            if isCurrent() {
                remoteMatches.removeAll()
                show(Presentation(isIncomplete: true, query: request.query))
                removeCache(for: request)
            }
            return
        }
        guard isCurrent() else { return }
        guard let local else {
            remoteMatches.removeAll()
            show(Presentation(query: request.query))
            removeCache(for: request)
            return
        }

        let lookup = local.lookup
        var next = Presentation(items: local.items, isSearching: !lookup.targets.isEmpty, query: request.query)
        guard !lookup.targets.isEmpty else {
            show(next)
            storeCache(CachedResult(presentation: current, remoteMatchesBySource: remoteMatchesBySource), for: request)
            return
        }

        // What is known of the query before stands until there is something of this one to put in its place, unless the
        // two have nothing to do with each other.
        let continuesPage = currentRequest.map {
            request.canHoldResults(of: $0) && request.continuesTyping(of: $0)
        } ?? false
        if continuesPage {
            // What stands over the results goes only when this search has ended without it.
            next.isIncomplete = current.isIncomplete
            next.hasUncachedMatches = current.hasUncachedMatches
        }
        // A source that only its server can search for this query keeps its row until that server has answered, or the
        // row would go and come back at each letter.
        var awaited = Set(lookup.targets.map(\.sourceID)).subtracting(local.items.map(\.sourceID))
        let before = continuesPage ? current : Presentation()
        func page() -> Presentation {
            var page = next
            for item in before.items where awaited.contains(item.sourceID) {
                page.items.append(item)
                page.heldQueries[item.sourceID] = before.heldQueries[item.sourceID] ?? before.query
            }
            return page
        }
        // The device's own hits do not wait for the servers: each letter begins a new search, so the page would stay
        // behind for as long as someone types.
        if !next.items.isEmpty || !continuesPage || current.isBlank {
            show(page())
        } else if currentRequest == request {
            current.isHeldOutcome = current.isHeldOutcome || !current.isSearching
            current.isSearching = true
        }

        await withTaskGroup(of: (String, RemoteOutcome).self) { group in
            for target in lookup.targets {
                group.addTask {
                    do {
                        guard let grid = try await fetch(target, request.query) else {
                            return (target.sourceID, .unavailable)
                        }
                        let matches = LibrarySearchLookup.RemoteMatches(
                            orderedIDs: target.matches(in: grid),
                            // Keep strict equality with 2 so unknown future versions stay non-authoritative.
                            isComplete: grid.searchVersion == 2,
                            hasServerOrder: !(grid.order ?? []).isEmpty
                        )
                        return (target.sourceID, .matches(matches))
                    } catch TaiyakuAPIError.unauthorized, TaiyakuAPIError.httpStatus(403, _) {
                        return (target.sourceID, .denied)
                    } catch {
                        return (target.sourceID, .unavailable)
                    }
                }
            }
            var unanswered = lookup.targets.count
            var isIncomplete = false
            var hasUncachedMatches = false
            for await (sourceID, outcome) in group {
                guard isCurrent() else {
                    group.cancelAll()
                    return
                }
                unanswered -= 1
                awaited.remove(sourceID)
                switch outcome {
                case .matches(let matches):
                    remoteMatches[sourceID] = matches
                case .denied:
                    remoteMatches.removeValue(forKey: sourceID)
                case .unavailable:
                    remoteMatches[sourceID]?.isComplete = false
                }
                next.items = await catalogWorker.items(for: local, remoteMatches: remoteMatches)
                guard isCurrent() else {
                    group.cancelAll()
                    return
                }
                if case .matches(let matches) = outcome {
                    // Refresh can add a missing card before the next server reply.
                    // Keep its ID; the scoped catalog still decides which cards can be shown.
                    if !matches.ids.isSubset(of: next.items.lazy.map(\.id)) {
                        hasUncachedMatches = true
                    }
                } else {
                    isIncomplete = true
                }
                // Another server can still have hits, so nothing found so far does not empty the page.
                if unanswered > 0, !next.items.isEmpty || current.isBlank {
                    show(page())
                }
            }
            guard isCurrent() else { return }
            next.isSearching = false
            next.isIncomplete = isIncomplete
            next.hasUncachedMatches = hasUncachedMatches
            show(next)
            if !current.isIncomplete {
                storeCache(CachedResult(presentation: current, remoteMatchesBySource: remoteMatchesBySource), for: request)
            } else {
                removeCache(for: request)
            }
        }
    }
}
