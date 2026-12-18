import Foundation

/// Lightweight full-book search hit target used for reading-order stepping across up to 10,000 matches.
public struct EPUBSearchLocator: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let spineIndex: Int
    public let occurrenceInChapter: Int
    public let chapterTitle: String
    public let utf16Start: Int
    public let utf16Length: Int
    public let chapterUTF16Length: Int

    public init(
        spineIndex: Int,
        occurrenceInChapter: Int,
        chapterTitle: String,
        utf16Start: Int,
        utf16Length: Int,
        chapterUTF16Length: Int
    ) {
        self.id = "\(spineIndex):\(occurrenceInChapter)"
        self.spineIndex = spineIndex
        self.occurrenceInChapter = occurrenceInChapter
        self.chapterTitle = chapterTitle
        self.utf16Start = utf16Start
        self.utf16Length = utf16Length
        self.chapterUTF16Length = chapterUTF16Length
    }

    fileprivate var chapterProgress: Double {
        Double(utf16Start) / Double(max(1, chapterUTF16Length))
    }
}

/// Displayable search result row pairing a locator with original-text context snippets.
public struct EPUBSearchMatch: Identifiable, Sendable, Equatable {
    public let locator: EPUBSearchLocator

    public var id: String { locator.id }
    public var spineIndex: Int { locator.spineIndex }
    public var occurrenceInChapter: Int { locator.occurrenceInChapter }
    public var chapterTitle: String { locator.chapterTitle }
    public var utf16Start: Int { locator.utf16Start }
    public var utf16Length: Int { locator.utf16Length }

    public let snippetPrefix: String
    public let snippetMatch: String
    public let snippetSuffix: String
    public let hasLeadingEllipsis: Bool
    public let hasTrailingEllipsis: Bool

    public init(
        locator: EPUBSearchLocator,
        snippetPrefix: String,
        snippetMatch: String,
        snippetSuffix: String,
        hasLeadingEllipsis: Bool,
        hasTrailingEllipsis: Bool
    ) {
        self.locator = locator
        self.snippetPrefix = snippetPrefix
        self.snippetMatch = snippetMatch
        self.snippetSuffix = snippetSuffix
        self.hasLeadingEllipsis = hasLeadingEllipsis
        self.hasTrailingEllipsis = hasTrailingEllipsis
    }
}

/// Chapter-grouped search results built from the displayed match subset.
public struct EPUBSearchChapterGroup: Identifiable, Sendable, Equatable {
    public var id: Int { spineIndex }
    public let spineIndex: Int
    public let chapterTitle: String
    public let matches: [EPUBSearchMatch]

    public init(
        spineIndex: Int,
        chapterTitle: String,
        matches: [EPUBSearchMatch]
    ) {
        self.spineIndex = spineIndex
        self.chapterTitle = chapterTitle
        self.matches = matches
    }
}

/// Full-book search output containing capped display rows, full-book stepping locators, and navigation helpers.
public struct EPUBSearchResults: Sendable, Equatable {
    public static let defaultDisplayLimit = 500
    public static let defaultMaxTotalMatches = 10_000
    private static let initialMatchTolerance = 0.02

    public let query: String
    public let groups: [EPUBSearchChapterGroup]
    public let displayedMatches: [EPUBSearchMatch]
    public let allLocators: [EPUBSearchLocator]
    public let totalMatchCount: Int
    public let isTruncated: Bool
    public let hitMaxTotalCap: Bool

    public init(
        query: String,
        groups: [EPUBSearchChapterGroup],
        displayedMatches: [EPUBSearchMatch],
        allLocators: [EPUBSearchLocator],
        totalMatchCount: Int,
        hitMaxTotalCap: Bool
    ) {
        self.query = query
        self.groups = groups
        self.displayedMatches = displayedMatches
        self.allLocators = allLocators
        self.totalMatchCount = totalMatchCount
        self.isTruncated = totalMatchCount > displayedMatches.count
        self.hitMaxTotalCap = hitMaxTotalCap
    }

    public static func empty(query: String = "") -> EPUBSearchResults {
        EPUBSearchResults(
            query: query,
            groups: [],
            displayedMatches: [],
            allLocators: [],
            totalMatchCount: 0,
            hitMaxTotalCap: false
        )
    }

    /// Selects the first match at/after `(chapterIndex, chapterProgress - 0.02)` (or last at/before
    /// `chapterProgress + 0.02` when `backwards` is `true`), wrapping across book ends.
    public func initialMatchIndex(
        nearChapter chapterIndex: Int,
        chapterProgress: Double,
        backwards: Bool
    ) -> Int? {
        guard !allLocators.isEmpty else {
            return nil
        }

        let clampedProgress = chapterProgress.isFinite
            ? min(max(chapterProgress, 0.0), 1.0)
            : 0.0

        if backwards {
            let threshold = clampedProgress + Self.initialMatchTolerance
            for index in allLocators.indices.reversed() {
                let locator = allLocators[index]
                if locator.spineIndex < chapterIndex
                    || (locator.spineIndex == chapterIndex && locator.chapterProgress <= threshold)
                {
                    return index
                }
            }
            return allLocators.count - 1
        }

        let threshold = clampedProgress - Self.initialMatchTolerance
        for index in allLocators.indices {
            let locator = allLocators[index]
            if locator.spineIndex > chapterIndex
                || (locator.spineIndex == chapterIndex && locator.chapterProgress >= threshold)
            {
                return index
            }
        }
        return 0
    }

    /// Steps from `currentIndex` by `delta` with wrap-around, or falls back to `initialMatchIndex` when unset.
    public func steppedIndex(
        from currentIndex: Int?,
        delta: Int,
        fallbackChapter: Int,
        fallbackProgress: Double
    ) -> Int? {
        guard !allLocators.isEmpty else {
            return nil
        }
        guard let currentIndex, allLocators.indices.contains(currentIndex) else {
            return initialMatchIndex(
                nearChapter: fallbackChapter,
                chapterProgress: fallbackProgress,
                backwards: delta < 0
            )
        }
        let count = allLocators.count
        return ((currentIndex + (delta % count)) % count + count) % count
    }
}

/// Session-scoped full-book EPUB search engine that lazily extracts and caches chapter text.
public actor EPUBSearchSession {
    private static let snippetRadius = 30

    private struct CachedChapter: Sendable {
        let chapterUTF16Length: Int
        let folded: EPUBFoldedText
    }

    private let archive: EPUBArchive
    private var chapterCache: [Int: CachedChapter] = [:]

    public init(archive: EPUBArchive) {
        self.archive = archive
    }

    /// Number of searchable spine chapters currently cached in memory.
    public var cachedChapterCount: Int {
        chapterCache.count
    }

    /// Searches all readable spine chapters in reading order, honoring cooperative Task cancellation.
    public func search(
        query: String,
        displayLimit: Int = EPUBSearchResults.defaultDisplayLimit,
        maxTotalMatches: Int = EPUBSearchResults.defaultMaxTotalMatches
    ) async throws -> EPUBSearchResults {
        let normalizedQuery = EPUBSearchQueryRules.normalizeQueryWhitespace(query)
        guard EPUBSearchQueryRules.isSearchable(normalizedQuery) else {
            return .empty(query: normalizedQuery)
        }

        let foldedQuery = EPUBSearchQueryRules.fold(normalizedQuery).folded
        guard !foldedQuery.isEmpty else {
            return .empty(query: normalizedQuery)
        }

        let effectiveDisplayLimit = max(0, displayLimit)
        let effectiveMaxTotalMatches = max(0, maxTotalMatches)

        var groups: [EPUBSearchChapterGroup] = []
        var displayedMatches: [EPUBSearchMatch] = []
        var allLocators: [EPUBSearchLocator] = []
        var hitMaxTotalCap = false

        for spineItem in archive.spine {
            try Task.checkCancellation()

            guard EPUBTextExtractor.isSearchableMediaType(spineItem.mediaType) else {
                continue
            }

            let chapter: CachedChapter
            do {
                chapter = try await loadChapter(for: spineItem)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                continue
            }
            let foldedText = chapter.folded.folded
            guard !foldedText.isEmpty else {
                continue
            }

            let chapterUTF16Length = chapter.chapterUTF16Length
            let chapterTitle = resolvedChapterTitle(forSpineIndex: spineItem.index)
            var occurrenceInChapter = 0
            var chapterMatches: [EPUBSearchMatch] = []

            let foldedUTF16 = foldedText.utf16
            var foldedCursorIndex = foldedText.startIndex
            var foldedCursorUTF16 = 0
            var visibleCursorIndex = chapter.folded.original.startIndex
            var visibleCursorUTF16 = 0

            var searchStart = foldedText.startIndex
            while searchStart < foldedText.endIndex,
                  let foldedRange = foldedText.range(
                      of: foldedQuery,
                      options: [.literal],
                      range: searchStart..<foldedText.endIndex
                  )
            {
                if allLocators.count >= effectiveMaxTotalMatches {
                    hitMaxTotalCap = true
                    break
                }

                let foldedUTF16Start = foldedCursorUTF16 + foldedUTF16.distance(
                    from: foldedCursorIndex,
                    to: foldedRange.lowerBound
                )
                let foldedUTF16End = foldedUTF16Start + foldedUTF16.distance(
                    from: foldedRange.lowerBound,
                    to: foldedRange.upperBound
                )
                foldedCursorIndex = foldedRange.upperBound
                foldedCursorUTF16 = foldedUTF16End

                let originalRange = chapter.folded.originalUTF16Range(
                    forFoldedUTF16Range: foldedUTF16Start..<foldedUTF16End
                )

                let locator = EPUBSearchLocator(
                    spineIndex: spineItem.index,
                    occurrenceInChapter: occurrenceInChapter,
                    chapterTitle: chapterTitle,
                    utf16Start: originalRange.lowerBound,
                    utf16Length: max(0, originalRange.upperBound - originalRange.lowerBound),
                    chapterUTF16Length: chapterUTF16Length
                )
                allLocators.append(locator)
                occurrenceInChapter += 1

                if displayedMatches.count < effectiveDisplayLimit {
                    let match = Self.makeMatch(
                        locator: locator,
                        visibleText: chapter.folded.original,
                        chapterUTF16Length: chapterUTF16Length,
                        originalUTF16Range: originalRange,
                        visibleCursorIndex: &visibleCursorIndex,
                        visibleCursorUTF16: &visibleCursorUTF16
                    )
                    displayedMatches.append(match)
                    chapterMatches.append(match)
                }

                guard foldedRange.upperBound > searchStart else {
                    break
                }
                searchStart = foldedRange.upperBound
            }

            if !chapterMatches.isEmpty {
                groups.append(
                    EPUBSearchChapterGroup(
                        spineIndex: spineItem.index,
                        chapterTitle: chapterTitle,
                        matches: chapterMatches
                    )
                )
            }

            if hitMaxTotalCap {
                break
            }
        }

        return EPUBSearchResults(
            query: normalizedQuery,
            groups: groups,
            displayedMatches: displayedMatches,
            allLocators: allLocators,
            totalMatchCount: allLocators.count,
            hitMaxTotalCap: hitMaxTotalCap
        )
    }

    private func loadChapter(for spineItem: EPUBSpineItem) async throws -> CachedChapter {
        if let cached = chapterCache[spineItem.index] {
            return cached
        }
        let data = try await archive.resourceData(forPath: spineItem.path)
        try Task.checkCancellation()
        let visibleText = EPUBTextExtractor.extractVisibleText(from: data, mediaType: spineItem.mediaType) ?? ""
        let folded = EPUBSearchQueryRules.fold(visibleText)
        let chapter = CachedChapter(
            chapterUTF16Length: visibleText.utf16.count,
            folded: folded
        )
        chapterCache[spineItem.index] = chapter
        return chapter
    }

    private func resolvedChapterTitle(forSpineIndex index: Int) -> String {
        if let title = archive.chapterTitle(forSpineIndex: index)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty
        {
            return title
        }
        return "Chapter \(index + 1)"
    }

    private static func makeMatch(
        locator: EPUBSearchLocator,
        visibleText: String,
        chapterUTF16Length: Int,
        originalUTF16Range: Range<Int>,
        visibleCursorIndex: inout String.Index,
        visibleCursorUTF16: inout Int
    ) -> EPUBSearchMatch {
        let utf16View = visibleText.utf16
        let safeLower = max(0, min(originalUTF16Range.lowerBound, chapterUTF16Length))
        let safeUpper = max(safeLower, min(originalUTF16Range.upperBound, chapterUTF16Length))

        let matchStart: String.Index
        if safeLower >= visibleCursorUTF16 {
            matchStart = utf16View.index(visibleCursorIndex, offsetBy: safeLower - visibleCursorUTF16)
        } else {
            matchStart = utf16View.index(utf16View.startIndex, offsetBy: safeLower)
        }
        visibleCursorIndex = matchStart
        visibleCursorUTF16 = safeLower

        let matchEnd = utf16View.index(matchStart, offsetBy: safeUpper - safeLower)

        let prefixStart = visibleText.index(
            matchStart,
            offsetBy: -snippetRadius,
            limitedBy: visibleText.startIndex
        ) ?? visibleText.startIndex
        let suffixEnd = visibleText.index(
            matchEnd,
            offsetBy: snippetRadius,
            limitedBy: visibleText.endIndex
        ) ?? visibleText.endIndex

        return EPUBSearchMatch(
            locator: locator,
            snippetPrefix: String(visibleText[prefixStart..<matchStart]),
            snippetMatch: String(visibleText[matchStart..<matchEnd]),
            snippetSuffix: String(visibleText[matchEnd..<suffixEnd]),
            hasLeadingEllipsis: prefixStart > visibleText.startIndex,
            hasTrailingEllipsis: suffixEnd < visibleText.endIndex
        )
    }
}
