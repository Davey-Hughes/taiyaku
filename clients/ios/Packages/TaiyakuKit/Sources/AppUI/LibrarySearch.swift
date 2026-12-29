import CoreModels
import Foundation
import Observation
import OPDSClient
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

/// Something that the server of an OPDS source found and the device lacks.
struct ServerHit: Identifiable, Sendable, Hashable {
    /// What a refresh would give the series or the volume, so it is the same in every answer.
    let id: String
    let sourceID: String
    let title: String
    let author: String?
    let coverURL: URL?
    let content: OPDSSearchHit

    var itemKind: CatalogItemKind {
        switch content {
        case .series: .series
        case .book: .book
        }
    }

    /// The series that a book is of, for its tile. Nil when nothing names it, and when the book's own title does.
    var seriesName: String? {
        guard case .book(let publication) = content,
              let name = publication.series?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
              title.range(of: name, options: .caseInsensitive) == nil
        else { return nil }
        return name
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

    /// The series that the device has of one OPDS source.
    private struct SavedSeries: Sendable {
        let ids: Set<String>
        /// Without the books that are no part of a series: one can have the title of a series that is not saved.
        let idsByTitle: [String: String]

        init(_ series: [Series]) {
            ids = Set(series.map(\.id))
            idsByTitle = Dictionary(
                series.filter { $0.itemKind == .series }.map { (LibrarySearchLookup.titleKey($0.title), $0.id) },
                uniquingKeysWith: { first, _ in first }
            )
        }
    }

    let targets: [Target]
    /// The IDs of the OPDS sources to search. None for one OPDS library, because a server searches all of its libraries
    /// and does not say which of them a hit is in.
    let opdsTargets: [String]
    private let series: [Series]
    private let metadata: [Metadata]
    private let savedSeries: [String: SavedSeries]
    private let catalog: CatalogStore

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
        opdsTargets = opdsLibraryID == nil
            ? sources.filter { $0.kind == .opds && (sourceID == nil || $0.id == sourceID) }.map(\.id) : []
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
        self.catalog = catalog
        let asked = Set(opdsTargets)
        savedSeries = Dictionary(grouping: series.filter { asked.contains($0.sourceID) }, by: \.sourceID)
            .mapValues(SavedSeries.init)
    }

    private static func titleKey(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The same answer with the series that the device has its books in by now. Over OPDS 1.2 nothing else connects a
    /// book to a series that is saved after the answer came.
    func updated(_ answer: OPDSSearchAnswer, sourceID: String) async throws -> OPDSSearchAnswer {
        try await OPDSSearchAnswer(hits: answer.hits, sourceID: sourceID, catalog: catalog)
    }

    /// Tells what the device has of an OPDS server's answer from what it lacks, both in the order of the answer.
    func place(_ answer: OPDSSearchAnswer, sourceID: String) -> (savedIDs: [String], unsaved: [ServerHit]) {
        let saved = savedSeries[sourceID] ?? SavedSeries([])
        func series(at link: OPDSLink) -> (id: String, title: String)? {
            // A refresh takes a list without a title for no series, whatever its ID.
            guard let title = link.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
                  let id = OPDSAdapter.seriesID(sourceID: sourceID, contextID: link.identifier, contextTitle: title)
            else { return nil }
            return (id, title)
        }
        func libraryID(ofSeries id: String, titled title: String) -> String? {
            saved.ids.contains(id) ? id : saved.idsByTitle[Self.titleKey(title)]
        }
        // The series that get a hit of their own, whose page has their books. That of a saved series lacks what the device
        // lacks, so a new book of it needs its own hit.
        var unsavedIDs: Set<String> = []
        var unsavedTitles: Set<String> = []
        for case .series(let link) in answer.hits {
            guard let (id, title) = series(at: link), libraryID(ofSeries: id, titled: title) == nil else { continue }
            unsavedIDs.insert(id)
            unsavedTitles.insert(Self.titleKey(title))
        }

        var savedIDs: [String] = []
        var unsaved: [ServerHit] = []
        var seen: Set<String> = []
        func addSaved(_ id: String) {
            if seen.insert(id).inserted { savedIDs.append(id) }
        }
        func addUnsaved(_ hit: ServerHit) {
            if seen.insert(hit.id).inserted { unsaved.append(hit) }
        }
        for hit in answer.hits {
            switch hit {
            case .series(let link):
                guard let (id, title) = series(at: link) else { continue }
                if let savedID = libraryID(ofSeries: id, titled: title) {
                    addSaved(savedID)
                } else {
                    addUnsaved(ServerHit(
                        id: id,
                        sourceID: sourceID,
                        title: title,
                        author: nil,
                        coverURL: link.coverURL,
                        content: hit
                    ))
                }
            case .book(let publication):
                // Over OPDS 1.2 a book does not name its series, but the device knows what it has the book in.
                let savedSeriesID = answer.savedSeriesIDs[publication.id]
                let ids = [
                    savedSeriesID,
                    OPDSAdapter.seriesID(sourceID: sourceID, publication: publication),
                ].compactMap(\.self)
                let title = publication.series.map { Self.titleKey($0.name) }
                if let savedSeriesID, saved.ids.contains(savedSeriesID) {
                    addSaved(savedSeriesID)
                } else if unsavedIDs.isDisjoint(with: ids), !(title.map(unsavedTitles.contains) ?? false),
                          // A tap on a hit reads it, and the results offer no download.
                          OPDSPublicationActions.canOpenForReading(publication)
                {
                    addUnsaved(ServerHit(
                        id: OPDSAdapter.volumeID(of: publication, sourceID: sourceID),
                        sourceID: sourceID,
                        title: publication.title,
                        author: publication.primaryAuthor,
                        coverURL: publication.coverURL,
                        content: hit
                    ))
                }
            }
        }
        return (savedIDs, unsaved)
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
        // Sources go by the first hit that the device found itself, so that what a server adds moves none of those.
        var sourceOrder: [String] = []
        var sourcesWithOwnHits: [String] = []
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
            if localRanks[item.id] != nil, !sourcesWithOwnHits.contains(item.sourceID) {
                sourcesWithOwnHits.append(item.sourceID)
            }
            bySource[item.sourceID, default: []].append((index, item))
        }

        var result: [Series] = []
        for sourceID in sourcesWithOwnHits + sourceOrder.filter({ !sourcesWithOwnHits.contains($0) }) {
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
            continuesTyping(of: other.query)
        }

        func continuesTyping(of otherQuery: String) -> Bool {
            let shared = query.commonPrefix(with: otherQuery).count
            return shared > 0 && shared >= min(query.count, otherQuery.count) - 2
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

    struct SourceRow: Identifiable, Sendable {
        let source: Source
        let items: [Series]
        /// Comes after `items`.
        var serverHits: [ServerHit] = []
        /// The query that found the row.
        var query = ""
        var id: String { source.id }
        var count: Int { items.count + serverHits.count }
    }

    struct Presentation {
        var items: [Series] = []
        /// What OPDS servers found and the device lacks. Comes after `items`.
        var serverHits: [ServerHit] = []
        var isSearching = false
        var isIncomplete = false
        var hasUncachedMatches = false
        /// The query that found the results, which is the one before while the next still looks.
        var query = ""
        /// For each source whose row stands from an earlier query, the query that found the row.
        var heldQueries: [String: String] = [:]
        /// Whether this is the whole outcome of the query before, and stands while the next still looks.
        var isHeldOutcome = false

        var hasResults: Bool {
            !items.isEmpty || !serverHits.isEmpty
        }

        /// Whether nothing is found yet and nothing stands from before.
        var isBlank: Bool {
            !hasResults && isSearching && !isHeldOutcome
        }

        var showsInlineRefresh: Bool {
            hasUncachedMatches && hasResults
        }

        func sourceRows(scope: LibraryScope, sources: [Source]) -> [SourceRow]? {
            guard scope == .all, sources.count > 1 else { return nil }
            let groups = Dictionary(grouping: items, by: \.sourceID)
            let serverGroups = Dictionary(grouping: serverHits, by: \.sourceID)
            return sources.compactMap { source in
                let (matches, serverMatches) = (groups[source.id] ?? [], serverGroups[source.id] ?? [])
                guard !matches.isEmpty || !serverMatches.isEmpty else { return nil }
                return SourceRow(
                    source: source, items: matches, serverHits: serverMatches, query: heldQueries[source.id] ?? query
                )
            }
        }

        func emptyState() -> LibraryEmptyState? {
            guard !hasResults, !isBlank else { return nil }
            if hasUncachedMatches { return .searchNeedsRefresh }
            return isIncomplete ? .searchUnavailable(query: query) : .searchNoMatches(query: query)
        }
    }

    private enum RemoteOutcome: Sendable {
        case matches(LibrarySearchLookup.RemoteMatches)
        case answer(OPDSSearchAnswer)
        case noSearch
        case denied
        case unavailable
    }

    /// The whole answer is kept, and not only the hits made from it, because a newer lookup can have series that were
    /// not saved when it came.
    private struct ServerAnswer {
        let query: String
        var content: OPDSSearchAnswer
        /// The data that `content` names the saved series of.
        var dataVersion: Int
        /// That of the request which this answers. A later request that fails leaves it, so that the next one asks again.
        let membershipVersion: Int

        /// Whether a search with other data need not ask the server again. Its answer does not depend on what the device
        /// has, and a first read raises `dataVersion` alone with each batch that it saves from the same server.
        func settles(_ request: Request) -> Bool {
            query == request.query && membershipVersion == request.membershipVersion
        }
    }

    private actor CatalogWorker {
        struct Match: Sendable {
            let lookup: LibrarySearchLookup
            let ranks: [String: LibrarySearchLookup.MatchRank]
        }

        private var cached: (scope: LibraryScope, dataVersion: Int, sourceVersion: Int, lookup: LibrarySearchLookup?)?

        func search(
            _ request: Request,
            load: @Sendable () throws -> LibrarySearchLookup?
        ) throws -> Match? {
            try Task.checkCancellation()
            if cached?.scope != request.scope || cached?.dataVersion != request.dataVersion
                || cached?.sourceVersion != request.sourceVersion {
                cached = (request.scope, request.dataVersion, request.sourceVersion, try load())
            }
            try Task.checkCancellation()
            guard let lookup = cached?.lookup else { return nil }
            return Match(lookup: lookup, ranks: lookup.localMatchRanks(query: request.query))
        }

        func items(for match: Match, remoteMatches: [String: LibrarySearchLookup.RemoteMatches]) -> [Series] {
            match.lookup.items(localRanks: match.ranks, remoteMatches: remoteMatches)
        }
    }

    private struct CachedResult {
        let presentation: Presentation
        let remoteMatchesBySource: [String: LibrarySearchLookup.RemoteMatches]
        let answersBySource: [String: ServerAnswer]
    }

    private static let maxCachedResults = 24

    private let debounce: Duration
    private let catalogWorker = CatalogWorker()
    private var currentRequest: Request?
    private var current = Presentation()
    @ObservationIgnored private var remoteMatchesBySource: [String: LibrarySearchLookup.RemoteMatches] = [:]
    /// The answers of OPDS servers that `current` shows. One of an earlier query stands in for the one still to come.
    @ObservationIgnored private var answersBySource: [String: ServerAnswer] = [:]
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
        fetch: @escaping @Sendable (LibrarySearchLookup.Target, String) async throws -> TaiyakuLibraryGridDTO?,
        fetchOPDS: @escaping @Sendable (String, String) async throws -> OPDSSearchAnswer? = { _, _ in nil }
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
            answersBySource.removeAll()
            return
        }
        pruneCache(matching: request)
        if isAnotherSearch, let cached = cachedResults[request] {
            currentRequest = request
            current = cached.presentation
            remoteMatchesBySource = cached.remoteMatchesBySource
            answersBySource = cached.answersBySource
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

        // What is known of the query before stands until there is something of this one to put in its place, unless the
        // two have nothing to do with each other.
        let continuesPage = currentRequest.map {
            request.canHoldResults(of: $0) && request.continuesTyping(of: $0)
        } ?? false
        var remoteMatches = revalidating ? remoteMatchesBySource : [:]
        // Unlike a Taiyaku server's, these stand beside the device's own hits too: what follows those would otherwise go
        // and come back at each letter. Each query can continue the one before while the last has nothing to do with the
        // first, so an answer goes by its own.
        var answers = answersBySource.filter { _, answer in
            continuesPage && request.continuesTyping(of: answer.query) || revalidating && answer.query == request.query
        }
        /// Whether what the server of an OPDS source found stands from an earlier query.
        func isHeld(_ sourceID: String) -> Bool {
            answers[sourceID].map { $0.query != request.query } ?? false
        }
        func show(_ presentation: Presentation) {
            currentRequest = request
            current = presentation
            remoteMatchesBySource = remoteMatches
            answersBySource = answers
        }
        func storeCurrent() {
            storeCache(
                CachedResult(
                    presentation: current, remoteMatchesBySource: remoteMatchesBySource, answersBySource: answersBySource
                ),
                for: request
            )
        }

        let local: CatalogWorker.Match?
        do {
            local = try await catalogWorker.search(request, load: load)
        } catch {
            if isCurrent() {
                remoteMatches.removeAll()
                answers.removeAll()
                show(Presentation(isIncomplete: true, query: request.query))
                removeCache(for: request)
            }
            return
        }
        guard isCurrent() else { return }
        guard let local else {
            remoteMatches.removeAll()
            answers.removeAll()
            show(Presentation(query: request.query))
            removeCache(for: request)
            return
        }

        let lookup = local.lookup
        // The same search runs again when someone comes back to the page, and the server can have more by then.
        let opdsAsked = lookup.opdsTargets.filter { !isAnotherSearch || answers[$0]?.settles(request) != true }
        let asked = lookup.targets.map(\.sourceID) + opdsAsked
        var unsavedHits: [String: [ServerHit]] = [:]
        func place(_ answer: ServerAnswer, of sourceID: String) async {
            var answer = answer
            // After a failure the answer keeps its version, so that the next run looks again.
            if answer.dataVersion != request.dataVersion,
               let content = try? await lookup.updated(answer.content, sourceID: sourceID)
            {
                answer.content = content
                answer.dataVersion = request.dataVersion
            }
            let placed = lookup.place(answer.content, sourceID: sourceID)
            answers[sourceID] = answer
            unsavedHits[sourceID] = placed.unsaved
            // The first page of a server's answer is not all that matches, so it only adds to what the device finds.
            remoteMatches[sourceID] = LibrarySearchLookup.RemoteMatches(
                orderedIDs: placed.savedIDs, isComplete: false, hasServerOrder: false
            )
        }
        func dropMatches(of sourceID: String) {
            answers[sourceID] = nil
            unsavedHits[sourceID] = nil
            remoteMatches[sourceID] = nil
        }
        for sourceID in lookup.opdsTargets {
            if let answer = answers[sourceID] {
                await place(answer, of: sourceID)
            } else {
                dropMatches(of: sourceID)
            }
        }

        var next = Presentation(isSearching: !asked.isEmpty, query: request.query)
        func collect() async {
            next.items = await catalogWorker.items(for: local, remoteMatches: remoteMatches)
            next.serverHits = lookup.opdsTargets.flatMap { unsavedHits[$0] ?? [] }
        }
        await collect()
        guard isCurrent() else { return }
        guard !asked.isEmpty else {
            show(next)
            storeCurrent()
            return
        }

        if continuesPage {
            // What stands over the results goes only when this search has ended without it.
            next.isIncomplete = current.isIncomplete
            next.hasUncachedMatches = current.hasUncachedMatches
        }
        /// Whether this query found it, and not only an earlier one whose answer still stands.
        func isFound(_ item: Series) -> Bool {
            local.ranks[item.id] != nil || !isHeld(item.sourceID)
        }
        func hasFoundAny() -> Bool {
            next.items.contains(where: isFound) || next.serverHits.contains { !isHeld($0.sourceID) }
        }
        // A source that only its server can search for this query keeps its row until that server has answered, or the
        // row would go and come back at each letter.
        var awaited = Set(asked).subtracting(next.items.filter(isFound).map(\.sourceID))
        let before = continuesPage ? current : Presentation()
        func page() -> Presentation {
            var page = next
            let standing = before.items.filter { awaited.contains($0.sourceID) }
            let standingIDs = Set(standing.map(\.id))
            // A series that stood as a hit of the server can be saved since, and belongs to the row that stands.
            let savedSince = next.items.filter { awaited.contains($0.sourceID) && !standingIDs.contains($0.id) }
            page.items = next.items.filter { !awaited.contains($0.sourceID) } + standing + savedSince
            let standingHits = next.serverHits.filter { awaited.contains($0.sourceID) && isHeld($0.sourceID) }
            for sourceID in Set((standing + savedSince).map(\.sourceID) + standingHits.map(\.sourceID)) {
                page.heldQueries[sourceID] = before.heldQueries[sourceID] ?? before.query
            }
            return page
        }
        let showsDroppedHits = current.serverHits.contains { answers[$0.sourceID] == nil }
        // The device's own hits do not wait for the servers: each letter begins a new search, so the page would stay
        // behind for as long as someone types.
        if hasFoundAny() || !continuesPage || showsDroppedHits || current.isBlank {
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
            for sourceID in opdsAsked {
                group.addTask {
                    do {
                        guard let answer = try await fetchOPDS(sourceID, request.query) else {
                            return (sourceID, .noSearch)
                        }
                        return (sourceID, .answer(answer))
                    } catch OPDSError.unauthorized, OPDSError.httpStatus(403, _) {
                        return (sourceID, .denied)
                    } catch {
                        return (sourceID, .unavailable)
                    }
                }
            }
            var unanswered = asked.count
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
                case .answer(let answer):
                    // A new answer names the series that are saved by now.
                    await place(
                        ServerAnswer(
                            query: request.query, content: answer, dataVersion: request.dataVersion,
                            membershipVersion: request.membershipVersion
                        ),
                        of: sourceID
                    )
                case .noSearch, .denied:
                    dropMatches(of: sourceID)
                case .unavailable:
                    if isHeld(sourceID) { dropMatches(of: sourceID) }
                    remoteMatches[sourceID]?.isComplete = false
                }
                await collect()
                guard isCurrent() else {
                    group.cancelAll()
                    return
                }
                switch outcome {
                case .matches(let matches):
                    // Refresh can add a missing card before the next server reply.
                    // Keep its ID; the scoped catalog still decides which cards can be shown.
                    if !matches.ids.isSubset(of: next.items.lazy.map(\.id)) {
                        hasUncachedMatches = true
                    }
                case .answer, .noSearch:
                    break
                case .denied, .unavailable:
                    isIncomplete = true
                }
                // Another server can still have hits, so nothing found so far does not empty the page.
                let shown = page()
                if unanswered > 0, shown.hasResults || current.isBlank {
                    show(shown)
                }
            }
            guard isCurrent() else { return }
            next.isSearching = false
            next.isIncomplete = isIncomplete
            next.hasUncachedMatches = hasUncachedMatches
            show(next)
            if !current.isIncomplete {
                storeCurrent()
            } else {
                removeCache(for: request)
            }
        }
    }
}
