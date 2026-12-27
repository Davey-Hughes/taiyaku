import ArchiveReader
import Foundation

/// One row comparing aligned block ranges between a primary and companion edition.
public struct AlignedBookRow: Sendable, Equatable {
    public let primary: Range<Int>
    public let companion: Range<Int>

    public init(primary: Range<Int>, companion: Range<Int>) {
        self.primary = primary
        self.companion = companion
    }
}

/// One table-of-contents entry formed from a contiguous run of heading blocks.
public struct TaiyakuBookTOCEntry: Sendable, Equatable, Identifiable {
    public let blockIndex: Int
    public let lines: [String]

    public var title: String {
        lines.joined(separator: " ")
    }

    public var id: Int {
        blockIndex
    }

    public init(blockIndex: Int, lines: [String]) {
        self.blockIndex = blockIndex
        self.lines = lines
    }
}

/// One full-text search hit with UTF-16 offsets into the original block text and excerpt.
public struct TaiyakuBookSearchHit: Sendable, Equatable, Identifiable {
    public let id: String
    public let editionKey: String
    public let blockIndex: Int
    public let utf16Start: Int
    public let utf16End: Int
    public let excerpt: String
    public let matchRangeInExcerpt: Range<Int>

    public init(
        id: String,
        editionKey: String,
        blockIndex: Int,
        utf16Start: Int,
        utf16End: Int,
        excerpt: String,
        matchRangeInExcerpt: Range<Int>
    ) {
        self.id = id
        self.editionKey = editionKey
        self.blockIndex = blockIndex
        self.utf16Start = utf16Start
        self.utf16End = utf16End
        self.excerpt = excerpt
        self.matchRangeInExcerpt = matchRangeInExcerpt
    }
}

/// Pure alignment, TOC, search, progress, and script-classification engine matching Taiyaku Web.
public enum TaiyakuBookEngine {
    private enum Side {
        case a
        case b
    }

    private struct FoldedText {
        let units: [UInt16]
        /// `to[i]` is the original UTF-16 offset of folded unit `i`; `to[units.count]` is the original length.
        let to: [Int]
    }

    private static let searchContextUnits = 30

    /// Edition cycle order: hub first when present in `editions`, then all remaining keys sorted lexicographically.
    public static func editionOrder(in book: TaiyakuBookDocument) -> [String] {
        guard let hub = book.hub, book.editions[hub] != nil else {
            return book.editions.keys.sorted()
        }
        let others = book.editions.keys.filter { $0 != hub }.sorted()
        return [hub] + others
    }

    /// The edition following `current` in `editionOrder(in:)`, wrapping to the first edition.
    public static func nextEdition(in book: TaiyakuBookDocument, after current: String) -> String? {
        let order = editionOrder(in: book)
        guard !order.isEmpty else { return nil }
        let index = order.firstIndex(of: current) ?? -1
        return order[(index + 1) % order.count]
    }

    /// Range of blocks in `to` corresponding to `blockIndex` in `from`, or `0..<0` when unmapped.
    public static func blockSpan(
        in book: TaiyakuBookDocument,
        from: String,
        to: String,
        blockIndex: Int
    ) -> Range<Int> {
        if from == to {
            return blockIndex..<(blockIndex + 1)
        }
        guard let hub = book.hub else { return 0..<0 }
        let inHub = from == hub
            ? blockIndex..<(blockIndex + 1)
            : over(linksTo(in: book, edition: from), range: blockIndex..<(blockIndex + 1), side: .b)
        return to == hub
            ? inHub
            : over(linksTo(in: book, edition: to), range: inHub, side: .a)
    }

    /// First block in `to` showing `blockIndex` of `from`; gaps land on the next block or the last block.
    public static func counterpart(
        in book: TaiyakuBookDocument,
        from: String,
        to: String,
        blockIndex: Int
    ) -> Int {
        if from == to {
            return blockIndex
        }
        guard let hub = book.hub else { return 0 }
        let inHub = from == hub
            ? blockIndex
            : across(linksTo(in: book, edition: from), block: blockIndex, side: .b)
        return to == hub
            ? inHub
            : across(linksTo(in: book, edition: to), block: inHub, side: .a)
    }

    /// The start of the sentence in `to` matching the one at `utf16Offset` of a block in `from`.
    ///
    /// Without a sentence to match, or at offset 0, it is the start of the `counterpart` block:
    /// a place at the head of a block stays at the head of one.
    public static func counterpartPlace(
        in book: TaiyakuBookDocument,
        from: String,
        to: String,
        blockIndex: Int,
        utf16Offset: Int
    ) -> (blockIndex: Int, utf16Offset: Int) {
        if from == to {
            return (blockIndex, utf16Offset)
        }
        if utf16Offset > 0,
           let source = book.editions[from]?.blocks,
           source.indices.contains(blockIndex),
           let inBlock = source[blockIndex].sentences.lastIndex(where: { $0.first.map { $0 <= utf16Offset } ?? false }),
           let target = book.editions[to]?.blocks {
            let span = sentenceSpan(
                in: book,
                from: from,
                to: to,
                sentenceIndex: sentenceStarts(in: source)[blockIndex] + inBlock
            )
            let starts = sentenceStarts(in: target)
            // The last block starting at or before the sentence is the one holding it, as a block
            // without sentences starts where the next one does.
            if !span.isEmpty,
               span.lowerBound < starts[target.count],
               let block = starts.lastIndex(where: { $0 <= span.lowerBound }) {
                return (block, target[block].sentences[span.lowerBound - starts[block]].first ?? 0)
            }
        }
        return (counterpart(in: book, from: from, to: to, blockIndex: blockIndex), 0)
    }

    /// Minimal synchronized comparison rows between `primary` and `companion`, closing where both reach the same hub block.
    public static func alignedRows(
        in book: TaiyakuBookDocument,
        primary: String,
        companion: String
    ) -> [AlignedBookRow] {
        guard book.hub != nil else {
            guard primary == companion, let blocks = book.editions[primary]?.blocks else {
                return []
            }
            return (0..<blocks.count).map { AlignedBookRow(primary: $0..<($0 + 1), companion: $0..<($0 + 1)) }
        }
        let links = [hubLinks(in: book, edition: primary), hubLinks(in: book, edition: companion)]
        var next = [0, 0]
        var hub = [0, 0]
        var start = [0, 0]
        var end = [0, 0]
        var out: [AlignedBookRow] = []

        while true {
            var chosen = -1
            for editionIndex in 0..<2 {
                guard next[editionIndex] < links[editionIndex].count else { continue }
                // Strict `<` breaks hub-end ties in favor of the earlier edition (primary before companion).
                if chosen < 0 || links[editionIndex][next[editionIndex]][1] < links[chosen][next[chosen]][1] {
                    chosen = editionIndex
                }
            }
            guard chosen >= 0 else { return out }
            let link = links[chosen][next[chosen]]
            next[chosen] += 1
            hub[chosen] = link[1]
            end[chosen] = link[3]
            if hub[0] == hub[1] && (end[0] > start[0] || end[1] > start[1]) {
                out.append(AlignedBookRow(primary: start[0]..<end[0], companion: start[1]..<end[1]))
                start[0] = end[0]
                start[1] = end[1]
            }
        }
    }

    /// Prefix sum of sentence counts per block so block `i` covers `starts[i]..<starts[i + 1]`.
    public static func sentenceStarts(in blocks: [TaiyakuBookBlock]) -> [Int] {
        var at: [Int] = [0]
        at.reserveCapacity(blocks.count + 1)
        var total = 0
        for block in blocks {
            total += block.sentences.count
            at.append(total)
        }
        return at
    }

    /// Maps every sentence in `from` to its corresponding sentence range in `to` in a single pass over alignment links.
    public static func sentenceMap(
        in book: TaiyakuBookDocument,
        from: String,
        to: String
    ) -> [Range<Int>] {
        guard let fromEdition = book.editions[from] else { return [] }
        let fromCount = sentenceCount(in: fromEdition)
        if from == to {
            return (0..<fromCount).map { $0..<($0 + 1) }
        }
        guard let hub = book.hub, let hubEdition = book.editions[hub] else {
            return Array(repeating: 0..<0, count: fromCount)
        }
        let toHub = from == hub
            ? (0..<fromCount).map { $0..<($0 + 1) }
            : mapSentencesAcross(links: sentencesTo(in: book, edition: from), count: fromCount, side: .b)
        if to == hub {
            return toHub
        }
        let hubCount = sentenceCount(in: hubEdition)
        let fromHub = mapSentencesAcross(links: sentencesTo(in: book, edition: to), count: hubCount, side: .a)
        return toHub.map { hubRange in
            let lo = max(0, min(hubRange.lowerBound, fromHub.count))
            let hi = max(lo, min(hubRange.upperBound, fromHub.count))
            var minStart: Int?
            var maxEnd = 0
            for index in lo..<hi {
                let target = fromHub[index]
                guard !target.isEmpty else { continue }
                if let currentMin = minStart {
                    minStart = min(currentMin, target.lowerBound)
                } else {
                    minStart = target.lowerBound
                }
                maxEnd = max(maxEnd, target.upperBound)
            }
            guard let minStart else { return 0..<0 }
            return minStart..<maxEnd
        }
    }

    /// Range of sentences in `to` corresponding to `sentenceIndex` in `from`, or `0..<0` when unmapped.
    public static func sentenceSpan(
        in book: TaiyakuBookDocument,
        from: String,
        to: String,
        sentenceIndex: Int
    ) -> Range<Int> {
        if from == to {
            return sentenceIndex..<(sentenceIndex + 1)
        }
        guard let hub = book.hub else { return 0..<0 }
        let one = sentenceIndex..<(sentenceIndex + 1)
        let inHub = from == hub
            ? one
            : over(sentencesTo(in: book, edition: from), range: one, side: .b)
        return to == hub
            ? inHub
            : over(sentencesTo(in: book, edition: to), range: inHub, side: .a)
    }

    /// Translation range to display under `sentenceIndex`, returning `nil` for empty links or when the next sentence shares the exact same range.
    public static func interlinearTranslationRange(map: [Range<Int>], sentenceIndex: Int) -> Range<Int>? {
        guard sentenceIndex >= 0, sentenceIndex < map.count else { return nil }
        let current = map[sentenceIndex]
        guard !current.isEmpty else { return nil }
        if sentenceIndex + 1 < map.count, map[sentenceIndex + 1] == current {
            return nil
        }
        return current
    }

    /// Groups contiguous heading blocks into single TOC entries anchored at each run's first block.
    public static func contents(of blocks: [TaiyakuBookBlock]) -> [TaiyakuBookTOCEntry] {
        var grouped: [(blockIndex: Int, lines: [String])] = []
        for (index, block) in blocks.enumerated() where block.heading {
            if let lastIndex = grouped.indices.last,
               grouped[lastIndex].blockIndex + grouped[lastIndex].lines.count == index
            {
                grouped[lastIndex].lines.append(block.text)
            } else {
                grouped.append((blockIndex: index, lines: [block.text]))
            }
        }
        return grouped.map { TaiyakuBookTOCEntry(blockIndex: $0.blockIndex, lines: $0.lines) }
    }

    /// Index of the last TOC entry starting at or before `blockIndex`, or `nil` before the first heading.
    public static func entryIndex(in entries: [TaiyakuBookTOCEntry], at blockIndex: Int) -> Int? {
        entries.lastIndex(where: { $0.blockIndex <= blockIndex })
    }

    /// Returns whether `query` meets the minimum non-whitespace scalar count (1 for CJK letters, 2 otherwise).
    public static func isSearchQueryReady(_ query: String) -> Bool {
        let typedCount = query.unicodeScalars.reduce(0) { count, scalar in
            scalar.properties.isWhitespace ? count : count + 1
        }
        let foldedScalars = String(decoding: fold(query).units, as: UTF16.self).unicodeScalars
        var foldedCount = 0
        var hasCJKLetter = false
        for scalar in foldedScalars where !scalar.properties.isWhitespace {
            foldedCount += 1
            if isCJKLetter(scalar) {
                hasCJKLetter = true
            }
        }
        return min(typedCount, foldedCount) >= (hasCJKLetter ? 1 : 2)
    }

    /// Case- and NFKC-folded substring search over `blocks`, returning original UTF-16 offsets and clipped excerpts.
    public static func search(
        editionKey: String,
        blocks: [TaiyakuBookBlock],
        query: String,
        maxHits: Int = 500
    ) -> [TaiyakuBookSearchHit] {
        guard maxHits > 0 else { return [] }
        let needle = fold(query).units
        guard !needle.isEmpty else { return [] }

        var hits: [TaiyakuBookSearchHit] = []
        for (blockIndex, block) in blocks.enumerated() {
            let folded = fold(block.text)
            let originalUnits = Array(block.text.utf16)
            var priorRange: (start: Int, end: Int)?
            var searchFrom = 0

            while let at = findUTF16(needle, in: folded.units, from: searchFrom) {
                searchFrom = at + 1
                // Expand hits that end inside one original character (e.g. half-matched compatibility ligatures).
                var last = at + needle.count
                while last < folded.units.count && folded.to[last] == folded.to[last - 1] {
                    last += 1
                }
                let start = folded.to[at]
                let end = folded.to[last]
                if let priorRange, priorRange.start == start && priorRange.end == end {
                    continue
                }
                priorRange = (start: start, end: end)

                let rawFrom = characterCutAfter(originalUnits, at: max(0, start - searchContextUnits))
                let rawTo = characterCut(originalUnits, at: min(originalUnits.count, end + searchContextUnits))
                let excerptStart = min(rawFrom, start)
                let excerptEnd = max(rawTo, end)
                let excerpt = String(decoding: originalUnits[excerptStart..<excerptEnd], as: UTF16.self)
                hits.append(
                    TaiyakuBookSearchHit(
                        id: "\(editionKey):\(blockIndex):\(start):\(end)",
                        editionKey: editionKey,
                        blockIndex: blockIndex,
                        utf16Start: start,
                        utf16End: end,
                        excerpt: excerpt,
                        matchRangeInExcerpt: (start - excerptStart)..<(end - excerptStart)
                    )
                )
                if hits.count >= maxHits {
                    return hits
                }
            }
        }
        return hits
    }

    /// Prefix sum of UTF-16 block lengths with total length as the final element.
    public static func characterStarts(of blocks: [TaiyakuBookBlock]) -> [Int] {
        var at: [Int] = [0]
        at.reserveCapacity(blocks.count + 1)
        var total = 0
        for block in blocks {
            total += block.text.utf16.count
            at.append(total)
        }
        return at
    }

    /// Normalized start position of `blockIndex` in `[0, 1]` using UTF-16 prefix sums from `characterStarts(of:)`.
    public static func bookProgress(starts: [Int], blockIndex: Int) -> Double {
        guard starts.count > 1 else { return 0 }
        let total = starts[starts.count - 1] - starts[0]
        guard total > 0 else { return 0 }
        let clamped = max(0, min(blockIndex, starts.count - 1))
        return Double(starts[clamped] - starts[0]) / Double(total)
    }

    /// Block index containing the UTF-16 offset at `progress` through `starts`.
    public static func blockIndex(starts: [Int], progress: Double) -> Int {
        let blocks = starts.count - 1
        guard blocks > 0, !progress.isNaN else { return 0 }
        let clamped = max(0, min(1, progress))
        let target = clamped * Double(starts[blocks])
        var lo = 0
        var hi = blocks - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if Double(starts[mid]) <= target {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    /// Classifies an edition by `dc:language` first, falling back to kana+kanji ratio across the first 50 blocks.
    public static func isJapanese(edition: TaiyakuBookEdition) -> Bool {
        if let hint = EPUBJapaneseDetector.metadataHint(forLanguage: edition.language) {
            return hint
        }
        let sample = edition.blocks.prefix(50).map(\.text).joined()
        return EPUBJapaneseDetector.isJapaneseText(sample)
    }

    private static func linksTo(in book: TaiyakuBookDocument, edition: String) -> [[Int]] {
        book.alignments.first(where: { $0.to == edition })?.links.filter { $0.count >= 4 } ?? []
    }

    private static func sentencesTo(in book: TaiyakuBookDocument, edition: String) -> [[Int]] {
        book.alignments.first(where: { $0.to == edition })?.sentences.filter { $0.count >= 4 } ?? []
    }

    private static func hubLinks(in book: TaiyakuBookDocument, edition: String) -> [[Int]] {
        if edition != book.hub {
            return linksTo(in: book, edition: edition)
        }
        guard let blocks = book.editions[edition]?.blocks else { return [] }
        return (0..<blocks.count).map { [$0, $0 + 1, $0, $0 + 1] }
    }

    private static func sentenceCount(in edition: TaiyakuBookEdition) -> Int {
        edition.blocks.reduce(0) { $0 + $1.sentences.count }
    }

    private static func over(_ links: [[Int]], range: Range<Int>, side: Side) -> Range<Int> {
        let (from, to, otherFrom, otherTo) = side == .a ? (0, 1, 2, 3) : (2, 3, 0, 1)
        var minStart: Int?
        var maxEnd = 0
        for link in links where link[from] < range.upperBound && range.lowerBound < link[to] && link[otherFrom] < link[otherTo] {
            if let currentMin = minStart {
                minStart = min(currentMin, link[otherFrom])
            } else {
                minStart = link[otherFrom]
            }
            maxEnd = max(maxEnd, link[otherTo])
        }
        guard let minStart else { return 0..<0 }
        return minStart..<maxEnd
    }

    private static func across(_ links: [[Int]], block: Int, side: Side) -> Int {
        let (start, end, otherStart, otherEnd) = side == .a ? (0, 1, 2, 3) : (2, 3, 0, 1)
        let last = links.reduce(0) { max($0, $1[otherEnd]) } - 1
        guard let link = links.first(where: { block >= $0[start] && block < $0[end] }) else {
            return 0
        }
        return max(0, min(link[otherStart], last))
    }

    private static func mapSentencesAcross(links: [[Int]], count: Int, side: Side) -> [Range<Int>] {
        var out = Array(repeating: 0..<0, count: count)
        let (start, end, otherStart, otherEnd) = side == .a ? (0, 1, 2, 3) : (2, 3, 0, 1)
        for link in links {
            guard link[otherStart] < link[otherEnd] else { continue }
            let lo = max(0, link[start])
            let hi = min(link[end], count)
            guard lo < hi else { continue }
            for sentence in lo..<hi {
                out[sentence] = link[otherStart]..<link[otherEnd]
            }
        }
        return out
    }

    private static func fold(_ original: String) -> FoldedText {
        // Normalize spacing voicing marks to combining marks (both 1 UTF-16 unit) so NFKC keeps them attached.
        var units = Array(original.utf16)
        for index in units.indices {
            if units[index] == 0x309B {
                units[index] = 0x3099
            } else if units[index] == 0x309C {
                units[index] = 0x309A
            }
        }

        var out: [UInt16] = []
        out.reserveCapacity(units.count)
        var to: [Int] = []
        to.reserveCapacity(units.count + 1)

        var index = 0
        while index < units.count {
            let start = index
            let code = units[index]
            // No joining mark lies below U+0300, so plain ASCII before one needs no NFKC pass.
            if code < 0x80 && (index + 1 >= units.count || units[index + 1] < 0x300) {
                let lowered = (code >= 65 && code <= 90) ? code + 32 : code
                out.append(lowered)
                to.append(start)
                index += 1
                continue
            }

            index += scalarUTF16Length(in: units, at: index)
            while index < units.count {
                let nextScalar = decodeScalar(in: units, at: index)
                guard joinsBase(nextScalar.scalar) else { break }
                index += nextScalar.length
            }

            let run = String(decoding: units[start..<index], as: UTF16.self)
            // Apple's precomposedStringWithCompatibilityMapping leaves ｶﾞ decomposed as カ+U+3099;
            // NFKD followed by NFC finishes canonical composition to match JS String.normalize('NFKC').
            let normalized = run
                .decomposedStringWithCompatibilityMapping
                .precomposedStringWithCanonicalMapping
                .lowercased()
            let foldedUnits = applyCaseAndSelectorFolding(normalized)
            for unit in foldedUnits {
                out.append(unit)
                to.append(start)
            }
        }
        to.append(units.count)
        return FoldedText(units: out, to: to)
    }

    private static func applyCaseAndSelectorFolding(_ text: String) -> [UInt16] {
        var needsFold = false
        for unit in text.utf16 {
            if unit == 0x00DF || unit == 0x0131 || unit == 0x03C2 || unit == 0x0307
                || (unit >= 0xFE00 && unit <= 0xFE0F) || unit == 0xDB40
            {
                needsFold = true
                break
            }
        }
        guard needsFold else { return Array(text.utf16) }

        var out: [UInt16] = []
        out.reserveCapacity(text.utf16.count)
        var previousWasASCIIi = false
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if previousWasASCIIi && value == 0x0307 {
                previousWasASCIIi = false
                continue
            }
            if value == 0x00DF {
                out.append(0x0073)
                out.append(0x0073)
                previousWasASCIIi = false
            } else if value == 0x03C2 {
                out.append(0x03C3)
                previousWasASCIIi = false
            } else if value == 0x0131 {
                out.append(0x0069)
                // Do not arm i+dot-above stripping for a replacement produced from dotless ı.
                previousWasASCIIi = false
            } else if (0xFE00...0xFE0F).contains(value) || (0xE0100...0xE01EF).contains(value) {
                // Variation selectors pick a glyph rather than a letter, so preserve previousWasASCIIi.
                continue
            } else {
                for unit in scalar.utf16 {
                    out.append(unit)
                }
                previousWasASCIIi = (value == 0x0069)
            }
        }
        return out
    }

    private static func findUTF16(_ needle: [UInt16], in haystack: [UInt16], from start: Int) -> Int? {
        guard !needle.isEmpty, start >= 0, haystack.count >= needle.count else { return nil }
        let limit = haystack.count - needle.count
        guard start <= limit else { return nil }
        let first = needle[0]
        for index in start...limit where haystack[index] == first {
            var matched = true
            for offset in 1..<needle.count where haystack[index + offset] != needle[offset] {
                matched = false
                break
            }
            if matched {
                return index
            }
        }
        return nil
    }

    private static func isCombiningMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return false
        }
    }

    private static func joinsBase(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if isCombiningMark(scalar) { return true }
        if value == 0xFF9E || value == 0xFF9F { return true }
        return (0x1160...0x11FF).contains(value) || (0xD7B0...0xD7FF).contains(value)
    }

    private static func joinsInClip(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if isCombiningMark(scalar) { return true }
        if value == 0x309B || value == 0x309C || value == 0xFF9E || value == 0xFF9F { return true }
        return (0x1160...0x11FF).contains(value) || (0xD7B0...0xD7FF).contains(value)
    }

    private static func isCJKLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .letterNumber:
            break
        default:
            return false
        }
        let value = scalar.value
        switch value {
        case 0x3005...0x3007, // 々 〆 〇
             0x3031...0x3035,
             0x303B...0x303C,
             0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana (includes ー U+30FC)
             0x3100...0x312F, // Bopomofo
             0x3130...0x318F, // Hangul Compatibility Jamo
             0x31A0...0x31BF, // Bopomofo Extended
             0x31F0...0x31FF, // Katakana Phonetic Extensions
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0x1100...0x11FF, // Hangul Jamo
             0xA960...0xA97F, // Hangul Jamo Extended-A
             0xAC00...0xD7AF, // Hangul Syllables
             0xD7B0...0xD7FF, // Hangul Jamo Extended-B
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFF66...0xFF9F, // Halfwidth Katakana
             0xFFA0...0xFFDC, // Halfwidth Hangul
             0x20000...0x323AF: // CJK Unified Ideographs Extensions B-I
            return true
        default:
            return false
        }
    }

    private static func scalarUTF16Length(in units: [UInt16], at index: Int) -> Int {
        guard index + 1 < units.count else { return 1 }
        let high = units[index]
        let low = units[index + 1]
        return (0xD800...0xDBFF).contains(high) && (0xDC00...0xDFFF).contains(low) ? 2 : 1
    }

    private static func decodeScalar(in units: [UInt16], at index: Int) -> (scalar: Unicode.Scalar, length: Int) {
        let high = units[index]
        if index + 1 < units.count,
           (0xD800...0xDBFF).contains(high),
           (0xDC00...0xDFFF).contains(units[index + 1])
        {
            let low = units[index + 1]
            let codePoint = 0x10000 + ((UInt32(high) - 0xD800) << 10) + (UInt32(low) - 0xDC00)
            if let scalar = Unicode.Scalar(codePoint) {
                return (scalar, 2)
            }
        }
        return (Unicode.Scalar(high) ?? Unicode.Scalar(0xFFFD)!, 1)
    }

    private static func characterStart(_ units: [UInt16], at offset: Int) -> Int {
        var from = offset
        while from > 0 {
            let low = units[from - 1]
            let step: Int
            if from >= 2, (0xDC00...0xDFFF).contains(low), (0xD800...0xDBFF).contains(units[from - 2]) {
                step = 2
            } else {
                step = 1
            }
            from -= step
            if !joinsInClip(decodeScalar(in: units, at: from).scalar) {
                break
            }
        }
        return from
    }

    private static func characterEnd(_ units: [UInt16], at offset: Int) -> Int {
        guard offset < units.count else { return offset }
        var to = offset + scalarUTF16Length(in: units, at: offset)
        while to < units.count {
            let next = decodeScalar(in: units, at: to)
            guard joinsInClip(next.scalar) else { break }
            to += next.length
        }
        return to
    }

    private static func characterCut(_ units: [UInt16], at offset: Int) -> Int {
        let last = characterStart(units, at: offset)
        return characterEnd(units, at: last) > offset ? last : offset
    }

    private static func characterCutAfter(_ units: [UInt16], at offset: Int) -> Int {
        let near = characterCut(units, at: offset)
        return near < offset ? characterEnd(units, at: near) : offset
    }
}
