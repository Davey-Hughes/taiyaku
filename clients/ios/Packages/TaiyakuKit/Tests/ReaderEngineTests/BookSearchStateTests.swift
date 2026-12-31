import Foundation
import Testing
@testable import ArchiveReader
@testable import ReaderEngine

@MainActor
struct BookSearchStateTests {
    @Test func testStatusTextForEmptyShortNoMatchesExactAndTruncatedCounts() async {
        let controller = BookSearchController(
            archiveURL: URL(fileURLWithPath: "/tmp/book-a.epub"),
            searchProvider: { query in
                switch query {
                case "none":
                    return Self.makeResults(query: query, totalCount: 0)
                case "one":
                    return Self.makeResults(query: query, totalCount: 1)
                case "three":
                    return Self.makeResults(query: query, totalCount: 3)
                case "many":
                    return Self.makeResults(
                        query: query,
                        displayedCount: 500,
                        totalCount: 612,
                        hitMaxTotalCap: false
                    )
                case "漢":
                    return Self.makeResults(query: query, totalCount: 2)
                default:
                    return .empty(query: query)
                }
            }
        )

        #expect(controller.statusText == "Search this book")

        controller.scheduleSearch(query: "   ", debounceNanoseconds: 0)
        #expect(controller.statusText == "Search this book")

        controller.scheduleSearch(query: "a", debounceNanoseconds: 0)
        #expect(controller.statusText == "Type at least 2 characters")
        #expect(controller.results == nil)
        #expect(controller.isSearching == false)

        // Single CJK punctuation should also require 2 characters.
        controller.scheduleSearch(query: "「", debounceNanoseconds: 0)
        #expect(controller.statusText == "Type at least 2 characters")

        // Single CJK letter is immediately searchable.
        await controller.runSearchImmediately(query: "漢")
        #expect(controller.statusText == "2 matches")

        await controller.runSearchImmediately(query: "none")
        #expect(controller.statusText == "No matches found")

        await controller.runSearchImmediately(query: "one")
        #expect(controller.statusText == "1 match")

        await controller.runSearchImmediately(query: "three")
        #expect(controller.statusText == "3 matches")

        await controller.runSearchImmediately(query: "many")
        #expect(controller.statusText == "500+ matches")
    }

    @Test func testSelectAndStepMatchesRecordsBackStackOnceAndWraps() async {
        let locators = [
            EPUBSearchLocator(
                spineIndex: 0,
                occurrenceInChapter: 0,
                chapterTitle: "Chapter 1",
                utf16Start: 10,
                utf16Length: 4,
                chapterUTF16Length: 100
            ),
            EPUBSearchLocator(
                spineIndex: 1,
                occurrenceInChapter: 0,
                chapterTitle: "Chapter 2",
                utf16Start: 20,
                utf16Length: 4,
                chapterUTF16Length: 100
            ),
            EPUBSearchLocator(
                spineIndex: 2,
                occurrenceInChapter: 0,
                chapterTitle: "Chapter 3",
                utf16Start: 80,
                utf16Length: 4,
                chapterUTF16Length: 100
            ),
        ]
        let expected = Self.makeResults(query: "hero", locators: locators)

        let controller = BookSearchController(
            archiveURL: URL(fileURLWithPath: "/tmp/book-step.epub"),
            searchProvider: { _ in expected }
        )

        await controller.runSearchImmediately(query: "hero")
        #expect(controller.hasActiveHighlight == false)
        #expect(controller.hasRecordedBackStackForSession == false)

        // First jump via selectMatch records Back stack once.
        let firstJump = controller.selectMatch(at: 2)
        #expect(firstJump?.locator == locators[2])
        #expect(firstJump?.query == "hero")
        #expect(firstJump?.shouldRecordBackStack == true)
        #expect(controller.activeMatchIndex == 2)
        #expect(controller.hasActiveHighlight == true)
        #expect(controller.hasRecordedBackStackForSession == true)

        // Subsequent step forward wraps from last (2) -> 0 without recording Back again.
        let wrapForward = controller.stepMatch(delta: 1, currentChapter: 2, currentProgress: 0.8)
        #expect(wrapForward?.locator == locators[0])
        #expect(wrapForward?.shouldRecordBackStack == false)
        #expect(controller.activeMatchIndex == 0)

        // Subsequent step backward wraps from 0 -> last (2) without recording Back again.
        let wrapBackward = controller.stepMatch(delta: -1, currentChapter: 0, currentProgress: 0.1)
        #expect(wrapBackward?.locator == locators[2])
        #expect(wrapBackward?.shouldRecordBackStack == false)
        #expect(controller.activeMatchIndex == 2)

        // Clearing active match resets Back-stack session flag so future jump records Back again.
        controller.clearActiveMatch()
        #expect(controller.activeMatchIndex == nil)
        #expect(controller.hasActiveHighlight == false)
        #expect(controller.hasRecordedBackStackForSession == false)

        // Stepping with no active match selects nearest match to current reader location and records Back.
        let resumedStep = controller.stepMatch(delta: 1, currentChapter: 1, currentProgress: 0.1)
        #expect(resumedStep?.locator == locators[1])
        #expect(resumedStep?.shouldRecordBackStack == true)
        #expect(controller.activeMatchIndex == 1)
        #expect(controller.hasRecordedBackStackForSession == true)
    }

    @Test("A result left behind is unmarked, and counts until another result or search takes its place")
    func aResultLeftBehind() async {
        let locators = (0..<2).map {
            EPUBSearchLocator(
                spineIndex: $0, occurrenceInChapter: 0, chapterTitle: "", utf16Start: 10, utf16Length: 4,
                chapterUTF16Length: 100
            )
        }
        let controller = BookSearchController(
            archiveURL: URL(fileURLWithPath: "/tmp/book-left.epub"),
            searchProvider: { Self.makeResults(query: $0, locators: locators) }
        )
        await controller.runSearchImmediately(query: "hero")
        controller.leaveActiveMatch()
        #expect(!controller.isMatchLeftBehind, "there was none to leave")

        func leaveAMatch() {
            _ = controller.selectMatch(at: 0)
            #expect(!controller.isMatchLeftBehind)
            controller.leaveActiveMatch()
            #expect(!controller.hasActiveHighlight)
            #expect(controller.isMatchLeftBehind)
            #expect(!controller.hasRecordedBackStackForSession)
        }
        leaveAMatch()
        controller.leaveActiveMatch()
        controller.cancelInFlightSearch()
        #expect(controller.isMatchLeftBehind)
        _ = controller.stepMatch(delta: 1, currentChapter: 1, currentProgress: 0)
        #expect(!controller.isMatchLeftBehind)
        leaveAMatch()
        controller.clearActiveMatch()
        #expect(!controller.isMatchLeftBehind)
        leaveAMatch()
        await controller.runSearchImmediately(query: "heroes")
        #expect(!controller.isMatchLeftBehind)
        leaveAMatch()
        controller.scheduleSearch(query: "")
        #expect(!controller.isMatchLeftBehind)
    }

    @Test func testUpdateArchiveCancelsInFlightSearchAndResetsState() async {
        let tracker = AsyncSearchTracker()
        let firstURL = URL(fileURLWithPath: "/tmp/edition-1.epub")
        let secondURL = URL(fileURLWithPath: "/tmp/edition-2.epub")

        let controller = BookSearchController(
            archiveURL: firstURL,
            searchProvider: { query in
                try await tracker.run(query: query)
            }
        )

        // Seed initial active match state before launching an in-flight search that gets superseded by updateArchive.
        controller.scheduleSearch(query: "alpha", debounceNanoseconds: 0)
        await tracker.waitUntilEntered(query: "alpha")
        #expect(controller.isSearching == true)

        // Switching to a new archive URL resets state immediately.
        controller.updateArchive(archiveURL: secondURL) { query in
            Self.makeResults(query: query, totalCount: 1)
        }

        #expect(controller.activeArchiveURL == secondURL)
        #expect(controller.query == "")
        #expect(controller.results == nil)
        #expect(controller.activeMatchIndex == nil)
        #expect(controller.hasActiveHighlight == false)
        #expect(controller.hasRecordedBackStackForSession == false)
        #expect(controller.isSearching == false)

        // Even if the superseded search returns non-empty results ignoring cancellation, stale results are discarded.
        await tracker.finish(
            query: "alpha",
            with: Self.makeResults(query: "alpha", totalCount: 4)
        )
        await Task.yield()

        #expect(controller.query == "")
        #expect(controller.results == nil)
        #expect(controller.activeMatchIndex == nil)
        #expect(controller.hasActiveHighlight == false)
        #expect(controller.isSearching == false)

        // New archive searches work cleanly after switching.
        await controller.runSearchImmediately(query: "beta")
        #expect(controller.results?.totalMatchCount == 1)
        #expect(controller.selectMatch(at: 0)?.shouldRecordBackStack == true)
        #expect(controller.hasActiveHighlight == true)
    }

    @Test func testScheduleSearchDebouncesAndDiscardsSupersededResults() async {
        let tracker = AsyncSearchTracker()
        let controller = BookSearchController(
            archiveURL: URL(fileURLWithPath: "/tmp/debounce.epub"),
            searchProvider: { query in
                try await tracker.run(query: query)
            }
        )

        // Rapidly replace first debounced query before its timer expires.
        controller.scheduleSearch(query: "first", debounceNanoseconds: 500_000_000)
        #expect(controller.isSearching == true)
        #expect(controller.statusText == "Searching…")

        controller.scheduleSearch(query: "second", debounceNanoseconds: 0)
        await tracker.waitUntilEntered(query: "second")

        // Now supersede "second" while it is in flight using runSearchImmediately("third").
        let thirdTask = Task { @MainActor in
            await controller.runSearchImmediately(query: "third")
        }
        await tracker.waitUntilEntered(query: "third")
        await tracker.finish(query: "third", with: Self.makeResults(query: "third", totalCount: 2))
        await thirdTask.value

        #expect(controller.results?.query == "third")
        #expect(controller.results?.totalMatchCount == 2)
        #expect(controller.isSearching == false)

        // Returning stale results from "second" must not overwrite "third".
        await tracker.finish(query: "second", with: Self.makeResults(query: "second", totalCount: 9))
        await Task.yield()

        #expect(controller.results?.query == "third")
        #expect(controller.results?.totalMatchCount == 2)
        let invokedQueries = await tracker.recordedQueries
        #expect(!invokedQueries.contains("first"))
        #expect(invokedQueries.contains("second"))
        #expect(invokedQueries.contains("third"))
    }

    @Test func testStepperLabelFormatsActiveIndexAndTotalCount() async {
        let controller = BookSearchController(
            archiveURL: URL(fileURLWithPath: "/tmp/stepper.epub"),
            searchProvider: { query in
                switch query {
                case "twelve":
                    return Self.makeResults(query: query, totalCount: 12)
                case "capped":
                    return Self.makeResults(
                        query: query,
                        displayedCount: 500,
                        totalCount: 10_000,
                        hitMaxTotalCap: true
                    )
                default:
                    return .empty(query: query)
                }
            }
        )

        #expect(controller.stepperLabel == nil)

        await controller.runSearchImmediately(query: "twelve")
        #expect(controller.stepperLabel == nil)
        _ = controller.selectMatch(at: 0)
        #expect(controller.stepperLabel == "1 / 12")
        _ = controller.selectMatch(at: 11)
        #expect(controller.stepperLabel == "12 / 12")

        await controller.runSearchImmediately(query: "capped")
        #expect(controller.stepperLabel == nil)
        _ = controller.selectMatch(at: 0)
        #expect(controller.stepperLabel == "1 / 10000+")
    }

    @Test func testCancelInFlightSearchAndLocatorIndexLookup() async {
        let tracker = AsyncSearchTracker()
        let locators = [
            EPUBSearchLocator(
                spineIndex: 0,
                occurrenceInChapter: 0,
                chapterTitle: "Chapter 1",
                utf16Start: 4,
                utf16Length: 5,
                chapterUTF16Length: 100
            ),
            EPUBSearchLocator(
                spineIndex: 2,
                occurrenceInChapter: 0,
                chapterTitle: "Chapter 3",
                utf16Start: 12,
                utf16Length: 5,
                chapterUTF16Length: 100
            ),
        ]
        let expected = Self.makeResults(query: "story", locators: locators)

        let controller = BookSearchController(
            archiveURL: URL(fileURLWithPath: "/tmp/cancel.epub"),
            searchProvider: { query in
                try await tracker.run(query: query)
            }
        )

        controller.scheduleSearch(query: "story", debounceNanoseconds: 0)
        await tracker.waitUntilEntered(query: "story")
        #expect(controller.isSearching == true)

        controller.cancelInFlightSearch()
        #expect(controller.isSearching == false)
        #expect(controller.results == nil)

        // Late completion after cancelInFlightSearch() must be ignored.
        await tracker.finish(query: "story", with: expected)
        await Task.yield()
        #expect(controller.results == nil)

        // Re-running succeeds and locatorIndex(for:) resolves displayed matches accurately.
        let rerun = Task { @MainActor in
            await controller.runSearchImmediately(query: "story")
        }
        await tracker.waitUntilEntered(query: "story", occurrence: 2)
        await tracker.finish(query: "story", with: expected)
        await rerun.value

        let secondMatch = controller.results?.displayedMatches[1]
        #expect(secondMatch != nil)
        #expect(secondMatch.flatMap { controller.locatorIndex(for: $0) } == 1)
    }

    @Test func testCancelInFlightSearchClearsStaleResultsFromEarlierQuery() async {
        let tracker = AsyncSearchTracker()
        let controller = BookSearchController(
            archiveURL: URL(fileURLWithPath: "/tmp/stale-cancel.epub"),
            searchProvider: { query in
                try await tracker.run(query: query)
            }
        )

        // Complete an initial search for "alpha" and select a match.
        let alphaTask = Task { @MainActor in
            await controller.runSearchImmediately(query: "alpha")
        }
        await tracker.waitUntilEntered(query: "alpha")
        await tracker.finish(query: "alpha", with: Self.makeResults(query: "alpha", totalCount: 2))
        await alphaTask.value

        #expect(controller.results?.query == "alpha")
        #expect(controller.statusText == "2 matches")
        _ = controller.selectMatch(at: 0)
        #expect(controller.activeMatchIndex == 0)

        // Start searching "beta", which keeps "alpha" results visible while in flight.
        controller.scheduleSearch(query: "beta", debounceNanoseconds: 0)
        await tracker.waitUntilEntered(query: "beta")
        #expect(controller.isSearching == true)
        #expect(controller.results?.query == "alpha")

        // Cancelling mid-flight must drop stale "alpha" results so they don't appear under "beta".
        controller.cancelInFlightSearch()
        #expect(controller.isSearching == false)
        #expect(controller.results == nil)
        #expect(controller.activeMatchIndex == nil)
        #expect(controller.statusText == "Search this book")

        // Late "beta" completion is ignored after cancellation.
        await tracker.finish(query: "beta", with: Self.makeResults(query: "beta", totalCount: 3))
        await Task.yield()
        #expect(controller.results == nil)

        // Calling cancelInFlightSearch when results already match the current query preserves them.
        let gammaTask = Task { @MainActor in
            await controller.runSearchImmediately(query: "gamma")
        }
        await tracker.waitUntilEntered(query: "gamma")
        await tracker.finish(query: "gamma", with: Self.makeResults(query: "gamma", totalCount: 1))
        await gammaTask.value
        controller.cancelInFlightSearch()
        #expect(controller.results?.query == "gamma")
        #expect(controller.statusText == "1 match")
    }

    @Test func testRunSearchImmediatelyPropagatesTaskCancellationWhenSupersededOrCancelled() async {
        let tracker = AsyncSearchTracker()
        let controller = BookSearchController(
            archiveURL: URL(fileURLWithPath: "/tmp/cancel-prop.epub"),
            searchProvider: { query in
                try await tracker.runCancellable(query: query)
            }
        )

        // 1. Superseding an active runSearchImmediately via scheduleSearch cancels its underlying task.
        let slowTask = Task { @MainActor in
            await controller.runSearchImmediately(query: "slow")
        }
        await tracker.waitUntilEntered(query: "slow")
        #expect(controller.isSearching == true)

        controller.scheduleSearch(query: "fast", debounceNanoseconds: 0)
        await tracker.waitUntilCancelled(query: "slow")
        await slowTask.value

        await tracker.waitUntilEntered(query: "fast")
        await tracker.finish(query: "fast", with: Self.makeResults(query: "fast", totalCount: 2))
        await Task.yield()
        #expect(controller.results?.query == "fast")
        #expect(controller.results?.totalMatchCount == 2)
        #expect(controller.isSearching == false)

        // 2. Calling cancelInFlightSearch cancels an active runSearchImmediately task.
        let cancelTarget = Task { @MainActor in
            await controller.runSearchImmediately(query: "abort")
        }
        await tracker.waitUntilEntered(query: "abort")
        controller.cancelInFlightSearch()
        await tracker.waitUntilCancelled(query: "abort")
        await cancelTarget.value
        #expect(controller.isSearching == false)
        #expect(controller.results == nil)

        // 3. Cancelling the caller's Task propagates cancellation into searchProvider.
        let callerTask = Task { @MainActor in
            await controller.runSearchImmediately(query: "caller")
        }
        await tracker.waitUntilEntered(query: "caller")
        callerTask.cancel()
        await tracker.waitUntilCancelled(query: "caller")
        await callerTask.value
        #expect(controller.isSearching == false)
    }

    // MARK: - Helpers

    private nonisolated static func makeResults(
        query: String,
        displayedCount: Int? = nil,
        totalCount: Int,
        hitMaxTotalCap: Bool = false
    ) -> EPUBSearchResults {
        let locators = (0..<totalCount).map { idx in
            EPUBSearchLocator(
                spineIndex: idx % 3,
                occurrenceInChapter: idx / 3,
                chapterTitle: "Chapter \((idx % 3) + 1)",
                utf16Start: (idx + 1) * 10,
                utf16Length: query.utf16.count,
                chapterUTF16Length: 100_000
            )
        }
        return makeResults(
            query: query,
            locators: locators,
            displayedCount: displayedCount ?? totalCount,
            hitMaxTotalCap: hitMaxTotalCap
        )
    }

    private nonisolated static func makeResults(
        query: String,
        locators: [EPUBSearchLocator],
        displayedCount: Int? = nil,
        hitMaxTotalCap: Bool = false
    ) -> EPUBSearchResults {
        let cap = min(displayedCount ?? locators.count, locators.count)
        var displayedMatches: [EPUBSearchMatch] = []
        var groupedBySpine: [Int: (title: String, matches: [EPUBSearchMatch])] = [:]

        for locator in locators.prefix(cap) {
            let match = EPUBSearchMatch(
                locator: locator,
                snippetPrefix: "before ",
                snippetMatch: query,
                snippetSuffix: " after",
                hasLeadingEllipsis: true,
                hasTrailingEllipsis: true
            )
            displayedMatches.append(match)
            var existing = groupedBySpine[locator.spineIndex] ?? (locator.chapterTitle, [])
            existing.matches.append(match)
            groupedBySpine[locator.spineIndex] = existing
        }

        let groups = groupedBySpine.keys.sorted().compactMap { spineIndex -> EPUBSearchChapterGroup? in
            guard let entry = groupedBySpine[spineIndex] else { return nil }
            return EPUBSearchChapterGroup(
                spineIndex: spineIndex,
                chapterTitle: entry.title,
                matches: entry.matches
            )
        }

        return EPUBSearchResults(
            query: query,
            groups: groups,
            displayedMatches: displayedMatches,
            allLocators: locators,
            totalMatchCount: locators.count,
            hitMaxTotalCap: hitMaxTotalCap
        )
    }
}

private actor AsyncSearchTracker {
    private(set) var recordedQueries: [String] = []
    private var entryCounts: [String: Int] = [:]
    private var entryWaiters: [String: [(targetCount: Int, continuation: CheckedContinuation<Void, Never>)]] = [:]
    private var cancelCounts: [String: Int] = [:]
    private var cancelWaiters: [String: [(targetCount: Int, continuation: CheckedContinuation<Void, Never>)]] = [:]
    private var pendingResults: [String: [CheckedContinuation<EPUBSearchResults, any Error>]] = [:]

    func run(query: String) async throws -> EPUBSearchResults {
        recordedQueries.append(query)
        let count = (entryCounts[query] ?? 0) + 1
        entryCounts[query] = count
        resumeWaiters(in: &entryWaiters, for: query, count: count)

        return try await withCheckedThrowingContinuation { continuation in
            pendingResults[query, default: []].append(continuation)
        }
    }

    func runCancellable(query: String) async throws -> EPUBSearchResults {
        recordedQueries.append(query)
        let count = (entryCounts[query] ?? 0) + 1
        entryCounts[query] = count
        resumeWaiters(in: &entryWaiters, for: query, count: count)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    pendingResults[query, default: []].append(continuation)
                }
            }
        } onCancel: {
            Task {
                await self.markCancelled(query: query)
            }
        }
    }

    func waitUntilEntered(query: String, occurrence: Int = 1) async {
        if (entryCounts[query] ?? 0) >= occurrence {
            return
        }
        await withCheckedContinuation { continuation in
            entryWaiters[query, default: []].append((occurrence, continuation))
        }
    }

    func waitUntilCancelled(query: String, occurrence: Int = 1) async {
        if (cancelCounts[query] ?? 0) >= occurrence {
            return
        }
        await withCheckedContinuation { continuation in
            cancelWaiters[query, default: []].append((occurrence, continuation))
        }
    }

    func finish(query: String, with results: EPUBSearchResults) {
        guard var list = pendingResults[query], !list.isEmpty else { return }
        let next = list.removeFirst()
        pendingResults[query] = list.isEmpty ? nil : list
        next.resume(returning: results)
    }

    private func markCancelled(query: String) {
        let count = (cancelCounts[query] ?? 0) + 1
        cancelCounts[query] = count
        resumeWaiters(in: &cancelWaiters, for: query, count: count)

        if var list = pendingResults[query], !list.isEmpty {
            let next = list.removeFirst()
            pendingResults[query] = list.isEmpty ? nil : list
            next.resume(throwing: CancellationError())
        }
    }

    private func resumeWaiters(
        in storage: inout [String: [(targetCount: Int, continuation: CheckedContinuation<Void, Never>)]],
        for query: String,
        count: Int
    ) {
        guard let waiters = storage[query] else { return }
        var remaining: [(targetCount: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in waiters {
            if count >= waiter.targetCount {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        storage[query] = remaining.isEmpty ? nil : remaining
    }
}
