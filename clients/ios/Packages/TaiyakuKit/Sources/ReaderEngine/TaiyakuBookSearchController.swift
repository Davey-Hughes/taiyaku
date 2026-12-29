import Foundation
import Observation
import TaiyakuAPI

/// Cross-platform observable controller managing debounced `/book` full-text search,
/// minimum-length validation, hit stepping, and active-edition updates.
@MainActor
@Observable
public final class TaiyakuBookSearchController: Sendable {
    nonisolated public static let defaultDebounceNanoseconds: UInt64 = 150_000_000
    nonisolated public static let defaultMaxHits: Int = 500

    public private(set) var editionKey: String
    public private(set) var query: String = ""
    public private(set) var hits: [TaiyakuBookSearchHit] = []
    public private(set) var activeHitIndex: Int?
    public private(set) var isSearching: Bool = false
    public private(set) var isQueryTooShort: Bool = false
    public private(set) var hasRecordedBackStackForSession: Bool = false

    private var blocks: [TaiyakuBookBlock]
    /// The trimmed query that `hits` answers for `editionKey` and `blocks`, or `nil` when `hits` answers none.
    private var hitsQuery: String?
    private var searchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0

    public init(editionKey: String = "", blocks: [TaiyakuBookBlock] = []) {
        self.editionKey = editionKey
        self.blocks = blocks
    }

    public var hasActiveHighlight: Bool {
        activeHit != nil
    }

    public var activeHit: TaiyakuBookSearchHit? {
        guard let activeHitIndex, hits.indices.contains(activeHitIndex) else {
            return nil
        }
        return hits[activeHitIndex]
    }

    public var statusText: String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Search this book"
        }
        if isQueryTooShort {
            return "Type at least 2 characters"
        }
        if isSearching {
            return "Searching…"
        }
        if hits.isEmpty {
            return "No matches found"
        }
        if hits.count >= Self.defaultMaxHits {
            return "\(Self.defaultMaxHits)+ matches"
        }
        return hits.count == 1 ? "1 match" : "\(hits.count) matches"
    }

    public var stepperLabel: String? {
        guard let activeHitIndex, hits.indices.contains(activeHitIndex) else {
            return nil
        }
        let suffix = hits.count >= Self.defaultMaxHits ? "+" : ""
        return "\(activeHitIndex + 1) / \(hits.count)\(suffix)"
    }

    /// Switches the searched edition/blocks and immediately recomputes hits for any active query
    /// so stale matches from the prior edition are never shown.
    public func update(editionKey: String, blocks: [TaiyakuBookBlock]) {
        guard editionKey != self.editionKey || blocks != self.blocks else {
            return
        }
        self.editionKey = editionKey
        self.blocks = blocks
        hitsQuery = nil
        activeHitIndex = nil
        hasRecordedBackStackForSession = false
        cancelPendingTask()

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            hits = []
            hitsQuery = nil
            isSearching = false
            isQueryTooShort = false
            return
        }
        searchImmediately()
    }

    /// Updates the query text and schedules a debounced search (or immediately clears/flags short queries).
    public func setQuery(
        _ newQuery: String,
        debounceNanoseconds: UInt64 = TaiyakuBookSearchController.defaultDebounceNanoseconds
    ) {
        let previousTrimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        query = newQuery
        let trimmed = newQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty else {
            cancelPendingTask()
            hits = []
            hitsQuery = nil
            activeHitIndex = nil
            isSearching = false
            isQueryTooShort = false
            hasRecordedBackStackForSession = false
            return
        }

        guard TaiyakuBookEngine.isSearchQueryReady(trimmed) else {
            cancelPendingTask()
            hits = []
            hitsQuery = nil
            activeHitIndex = nil
            isSearching = false
            isQueryTooShort = true
            hasRecordedBackStackForSession = false
            return
        }

        if trimmed == previousTrimmed, !isSearching, !isQueryTooShort, searchTask == nil {
            return
        }

        isQueryTooShort = false
        activeHitIndex = nil
        hasRecordedBackStackForSession = false
        cancelPendingTask()

        if debounceNanoseconds == 0 {
            searchImmediately()
            return
        }

        isSearching = true
        let expectedGeneration = searchGeneration
        let targetEditionKey = editionKey
        let targetBlocks = blocks

        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: debounceNanoseconds)
            guard let self,
                  !Task.isCancelled,
                  self.searchGeneration == expectedGeneration,
                  self.editionKey == targetEditionKey
            else {
                return
            }

            let found = await Task.detached(priority: .userInitiated) {
                TaiyakuBookEngine.search(
                    editionKey: targetEditionKey,
                    blocks: targetBlocks,
                    query: trimmed,
                    maxHits: Self.defaultMaxHits
                )
            }.value

            guard !Task.isCancelled,
                  self.searchGeneration == expectedGeneration,
                  self.editionKey == targetEditionKey
            else {
                return
            }

            self.hits = found
            self.hitsQuery = trimmed
            self.isSearching = false
            self.searchTask = nil
        }
    }

    /// Cancels any pending debounced task and executes the current query synchronously, unless `hits`
    /// answers it already.
    public func searchImmediately() {
        cancelPendingTask()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty else {
            hits = []
            hitsQuery = nil
            activeHitIndex = nil
            isSearching = false
            isQueryTooShort = false
            hasRecordedBackStackForSession = false
            return
        }

        guard TaiyakuBookEngine.isSearchQueryReady(trimmed) else {
            hits = []
            hitsQuery = nil
            activeHitIndex = nil
            isSearching = false
            isQueryTooShort = true
            hasRecordedBackStackForSession = false
            return
        }

        isQueryTooShort = false
        isSearching = false
        activeHitIndex = nil
        hasRecordedBackStackForSession = false
        // Return asks for the query whose hits are already here as often as for a new one, and a scan reads
        // the whole book on the main actor.
        guard hitsQuery != trimmed else { return }
        hits = TaiyakuBookEngine.search(
            editionKey: editionKey,
            blocks: blocks,
            query: trimmed,
            maxHits: Self.defaultMaxHits
        )
        hitsQuery = trimmed
    }

    /// Cancels any in-flight search without erasing completed hits for the current query.
    public func cancelInFlightSearch() {
        cancelPendingTask()
        isSearching = false
    }

    @discardableResult
    public func selectHit(at index: Int) -> TaiyakuBookSearchHit? {
        guard hits.indices.contains(index) else {
            return nil
        }
        activeHitIndex = index
        hasRecordedBackStackForSession = true
        return hits[index]
    }

    /// Moves the active hit by `delta` with wrap-around across `hits`.
    @discardableResult
    public func step(delta: Int) -> TaiyakuBookSearchHit? {
        let count = hits.count
        guard count > 0 else {
            return nil
        }
        let nextIndex: Int
        if let activeHitIndex, hits.indices.contains(activeHitIndex) {
            nextIndex = ((activeHitIndex + delta) % count + count) % count
        } else if delta < 0 {
            nextIndex = count - 1
        } else {
            nextIndex = 0
        }
        activeHitIndex = nextIndex
        hasRecordedBackStackForSession = true
        return hits[nextIndex]
    }

    /// Clears only the active match highlight while keeping the query and results list intact.
    public func clearActiveHit() {
        activeHitIndex = nil
        hasRecordedBackStackForSession = false
    }

    /// Resets the query, results, active selection, and any pending debounced scan.
    public func clear() {
        cancelPendingTask()
        query = ""
        hits = []
        hitsQuery = nil
        activeHitIndex = nil
        isSearching = false
        isQueryTooShort = false
        hasRecordedBackStackForSession = false
    }

    private func cancelPendingTask() {
        searchTask?.cancel()
        searchTask = nil
        // Generation bump invalidates results from any detached scan already executing.
        searchGeneration &+= 1
    }
}
