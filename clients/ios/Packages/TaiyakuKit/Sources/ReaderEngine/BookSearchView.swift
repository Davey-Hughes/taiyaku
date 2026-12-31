import ArchiveReader
import Foundation
import Observation

/// Cross-platform observable controller managing debounced full-book EPUB search,
/// active match selection/stepping, single-entry back-stack discipline, and edition changes.
@MainActor
@Observable
public final class BookSearchController: Sendable {
    public typealias SearchProvider = @Sendable (String) async throws -> EPUBSearchResults

    public static let defaultDebounceNanoseconds: UInt64 = 180_000_000

    public private(set) var query: String = ""
    public private(set) var results: EPUBSearchResults?
    public private(set) var activeMatchIndex: Int? {
        didSet { isMatchLeftBehind = false }
    }
    /// Whether the marked match was unmarked without being given up: the reader went on to another chapter or by a
    /// link, or the page does not hold it. Counts until another match is chosen, another search begins or the match
    /// is cleared.
    private(set) var isMatchLeftBehind = false
    public private(set) var isSearching: Bool = false
    public private(set) var hasRecordedBackStackForSession: Bool = false
    public private(set) var activeArchiveURL: URL

    private var searchProvider: SearchProvider
    private var searchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0

    public convenience init(archive: EPUBArchive) {
        let session = EPUBSearchSession(archive: archive)
        self.init(archiveURL: archive.fileURL) { query in
            try await session.search(query: query)
        }
    }

    internal init(
        archiveURL: URL,
        searchProvider: @escaping SearchProvider
    ) {
        self.activeArchiveURL = archiveURL
        self.searchProvider = searchProvider
    }

    public var hasActiveHighlight: Bool {
        activeLocatorID != nil
    }

    public var activeLocatorID: String? {
        guard let results,
              let activeMatchIndex,
              results.allLocators.indices.contains(activeMatchIndex)
        else {
            return nil
        }
        return results.allLocators[activeMatchIndex].id
    }

    public var statusText: String {
        let normalized = EPUBSearchQueryRules.normalizeQueryWhitespace(query)
        guard !normalized.isEmpty else {
            return "Search this book"
        }
        guard EPUBSearchQueryRules.isSearchable(normalized) else {
            return "Type at least 2 characters"
        }
        if isSearching {
            return "Searching…"
        }
        guard let results else {
            return "Search this book"
        }
        if results.totalMatchCount == 0 {
            return "No matches found"
        }
        if results.isTruncated {
            return "\(EPUBSearchResults.defaultDisplayLimit)+ matches"
        }
        if results.totalMatchCount == 1 {
            return "1 match"
        }
        return "\(results.totalMatchCount) matches"
    }

    public var stepperLabel: String? {
        guard let results,
              let activeMatchIndex,
              results.allLocators.indices.contains(activeMatchIndex)
        else {
            return nil
        }
        let total = max(results.totalMatchCount, results.allLocators.count)
        return results.hitMaxTotalCap
            ? "\(activeMatchIndex + 1) / \(total)+"
            : "\(activeMatchIndex + 1) / \(total)"
    }

    /// Switches to a new EPUB archive when its file URL changes, cancelling any in-flight search.
    public func updateArchive(_ archive: EPUBArchive) {
        guard archive.fileURL != activeArchiveURL else { return }
        let session = EPUBSearchSession(archive: archive)
        updateArchive(archiveURL: archive.fileURL) { query in
            try await session.search(query: query)
        }
    }

    internal func updateArchive(
        archiveURL: URL,
        searchProvider: @escaping SearchProvider
    ) {
        guard archiveURL != activeArchiveURL else { return }
        activeArchiveURL = archiveURL
        self.searchProvider = searchProvider
        resetState()
    }

    /// Cancels any pending or running search task, clearing stale results from an earlier query.
    public func cancelInFlightSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        isSearching = false
        let normalized = EPUBSearchQueryRules.normalizeQueryWhitespace(query)
        if results?.query != normalized {
            results = nil
            activeMatchIndex = nil
        }
    }

    /// Schedules a debounced full-book search for `newQuery`, cancelling any prior pending scan.
    public func scheduleSearch(
        query newQuery: String,
        debounceNanoseconds: UInt64 = BookSearchController.defaultDebounceNanoseconds
    ) {
        let previousNormalized = EPUBSearchQueryRules.normalizeQueryWhitespace(query)
        query = newQuery
        let normalized = EPUBSearchQueryRules.normalizeQueryWhitespace(newQuery)

        guard EPUBSearchQueryRules.isSearchable(normalized) else {
            searchTask?.cancel()
            searchTask = nil
            searchGeneration &+= 1
            results = nil
            activeMatchIndex = nil
            isSearching = false
            return
        }

        if normalized == previousNormalized,
           results?.query == normalized,
           !isSearching,
           searchTask == nil
        {
            return
        }

        searchTask?.cancel()
        searchGeneration &+= 1
        let expectedGeneration = searchGeneration
        let expectedArchiveURL = activeArchiveURL

        activeMatchIndex = nil
        isSearching = true

        searchTask = Task { @MainActor [weak self] in
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
            }
            guard let self,
                  !Task.isCancelled,
                  self.searchGeneration == expectedGeneration,
                  self.activeArchiveURL == expectedArchiveURL
            else {
                return
            }
            await self.executeSearch(
                normalizedQuery: normalized,
                expectedGeneration: expectedGeneration,
                expectedArchiveURL: expectedArchiveURL
            )
        }
    }

    /// Immediately executes a search for `newQuery`, cancelling any earlier debounced or running task.
    public func runSearchImmediately(query newQuery: String) async {
        query = newQuery
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        let expectedGeneration = searchGeneration
        let expectedArchiveURL = activeArchiveURL

        let normalized = EPUBSearchQueryRules.normalizeQueryWhitespace(newQuery)
        guard EPUBSearchQueryRules.isSearchable(normalized) else {
            results = nil
            activeMatchIndex = nil
            isSearching = false
            return
        }

        isSearching = true
        activeMatchIndex = nil

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeSearch(
                normalizedQuery: normalized,
                expectedGeneration: expectedGeneration,
                expectedArchiveURL: expectedArchiveURL
            )
        }
        searchTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Selects the match at `index` in `results.allLocators` and marks back-stack recording once per search session.
    public func selectMatch(at index: Int) -> (locator: EPUBSearchLocator, query: String, shouldRecordBackStack: Bool)? {
        guard let results, results.allLocators.indices.contains(index) else {
            return nil
        }
        activeMatchIndex = index
        let shouldRecord = !hasRecordedBackStackForSession
        hasRecordedBackStackForSession = true
        return (locator: results.allLocators[index], query: results.query, shouldRecordBackStack: shouldRecord)
    }

    /// Resolves the `allLocators` index corresponding to a displayed match row.
    public func locatorIndex(for match: EPUBSearchMatch) -> Int? {
        guard let results else { return nil }
        let displayedCap = min(results.displayedMatches.count, results.allLocators.count)
        if let index = results.allLocators[..<displayedCap].firstIndex(where: { $0.id == match.id }) {
            return index
        }
        return results.allLocators.firstIndex(where: { $0.id == match.id })
    }

    /// Steps forward or backward across `results.allLocators` (wrapping around), or picks the nearest match if unset.
    public func stepMatch(
        delta: Int,
        currentChapter: Int,
        currentProgress: Double
    ) -> (locator: EPUBSearchLocator, query: String, shouldRecordBackStack: Bool)? {
        guard let results,
              let nextIndex = results.steppedIndex(
                  from: activeMatchIndex,
                  delta: delta,
                  fallbackChapter: currentChapter,
                  fallbackProgress: currentProgress
              ),
              results.allLocators.indices.contains(nextIndex)
        else {
            return nil
        }
        activeMatchIndex = nextIndex
        let shouldRecord = !hasRecordedBackStackForSession
        hasRecordedBackStackForSession = true
        return (locator: results.allLocators[nextIndex], query: results.query, shouldRecordBackStack: shouldRecord)
    }

    /// Clears the active match highlight and resets back-stack tracking so a subsequent search jump records Back again.
    public func clearActiveMatch() {
        activeMatchIndex = nil
        hasRecordedBackStackForSession = false
    }

    /// Clears the match as the reader goes on elsewhere in the book, which is not the reader's giving it up.
    func leaveActiveMatch() {
        guard activeMatchIndex != nil else { return }
        clearActiveMatch()
        isMatchLeftBehind = true
    }

    private func resetState() {
        searchTask?.cancel()
        searchTask = nil
        searchGeneration &+= 1
        query = ""
        results = nil
        activeMatchIndex = nil
        isSearching = false
        hasRecordedBackStackForSession = false
    }

    private func executeSearch(
        normalizedQuery: String,
        expectedGeneration: UInt64,
        expectedArchiveURL: URL
    ) async {
        do {
            let searchResults = try await searchProvider(normalizedQuery)
            guard !Task.isCancelled,
                  searchGeneration == expectedGeneration,
                  activeArchiveURL == expectedArchiveURL
            else {
                if searchGeneration == expectedGeneration && activeArchiveURL == expectedArchiveURL {
                    isSearching = false
                    searchTask = nil
                }
                return
            }
            results = searchResults
            isSearching = false
            searchTask = nil
        } catch is CancellationError {
            if searchGeneration == expectedGeneration && activeArchiveURL == expectedArchiveURL {
                isSearching = false
                searchTask = nil
            }
        } catch {
            if searchGeneration == expectedGeneration && activeArchiveURL == expectedArchiveURL {
                results = .empty(query: normalizedQuery)
                isSearching = false
                searchTask = nil
            }
        }
    }
}

#if canImport(UIKit)
import CoreModels
import SwiftUI
import TaiyakuDesign
import UIKit

/// Adaptive EPUB search panel shared between the docked iPad trailing column and the iPhone sheet.
@MainActor
struct BookSearchPanelView: View {
    let controller: BookSearchController
    let focusOnAppear: Bool
    let focusTrigger: Int
    let isDocked: Bool
    /// Goes up with every result chosen, also with the one that is current already.
    let choiceCount: Int
    let canReturnToStart: Bool
    let onSelectMatch: (Int) -> Void
    let onSubmitSearch: () -> Void
    let onReturnToStart: () -> Void
    let onClose: () -> Void

    @FocusState private var isSearchFieldFocused: Bool
    @State private var scroll = SearchListScroll()

    var body: some View {
        let activeLocatorID = controller.activeLocatorID
        VStack(spacing: 0) {
            searchHeader

            Divider()

            Group {
                if let results = controller.results, !results.groups.isEmpty {
                    resultsList(results: results, activeLocatorID: activeLocatorID)
                } else {
                    emptyStateView
                }
            }
            .searchWayBack(
                isOffered: canReturnToStart,
                scroll: scroll,
                hasResults: controller.results?.groups.isEmpty == false,
                choiceCount: choiceCount,
                action: onReturnToStart
            )
        }
        .background(TaiyakuTheme.surfaceGrouped)
        .onAppear {
            if focusOnAppear || controller.results == nil || controller.query.isEmpty {
                isSearchFieldFocused = true
            }
            let normalized = EPUBSearchQueryRules.normalizeQueryWhitespace(controller.query)
            if controller.results?.query != normalized,
               EPUBSearchQueryRules.isSearchable(normalized),
               !controller.isSearching
            {
                controller.scheduleSearch(query: controller.query, debounceNanoseconds: 0)
            }
        }
        .onChange(of: focusTrigger) { _, _ in
            isSearchFieldFocused = true
        }
    }

    private var searchHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)

                    TextField(
                        "Search this book",
                        text: Binding(
                            get: { controller.query },
                            set: { newValue in
                                guard newValue != controller.query else { return }
                                controller.scheduleSearch(query: newValue)
                            }
                        )
                    )
                    .accessibilityLabel("Search this book")
                    .focused($isSearchFieldFocused)
                    .submitLabel(.search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .onSubmit {
                        onSubmitSearch()
                    }
                    .steadyTextFieldHeight()

                    if !controller.query.isEmpty {
                        Button {
                            controller.scheduleSearch(query: "", debounceNanoseconds: 0)
                            isSearchFieldFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear Search")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    TaiyakuTheme.surfaceSecondary,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )

                Button("Done") {
                    onClose()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(TaiyakuTheme.accent)
                .accessibilityLabel("Close Search")
            }

            HStack(spacing: 6) {
                if controller.isSearching {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(controller.statusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, isDocked ? 12 : 18)
        .padding(.bottom, 10)
    }

    private func resultsList(results: EPUBSearchResults, activeLocatorID: String?) -> some View {
        ScrollViewReader { scrollProxy in
            List {
                ForEach(results.groups) { group in
                    Section {
                        ForEach(group.matches) { match in
                            matchRow(
                                match,
                                isActive: match.id == activeLocatorID
                            )
                            .id(match.id)
                            .tellsScroll(scroll)
                        }
                    } header: {
                        HStack(spacing: 8) {
                            Text(group.chapterTitle)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(group.matches.count)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption.weight(.semibold))
                        .textCase(nil)
                    }
                }

                if results.isTruncated {
                    Section {
                        let totalText = results.hitMaxTotalCap
                            ? "\(results.totalMatchCount)+"
                            : "\(results.totalMatchCount)"
                        Text("Showing first \(results.displayedMatches.count) results. Use Next and Previous controls to step through all \(totalText) matches.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                if let activeLocatorID {
                    scrollProxy.scrollTo(activeLocatorID, anchor: .center)
                }
            }
            .onChange(of: activeLocatorID) { _, newID in
                if let newID {
                    withAnimation(.easeOut(duration: 0.15)) {
                        scrollProxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
    }

    private func matchRow(_ match: EPUBSearchMatch, isActive: Bool) -> some View {
        Button {
            if let index = controller.locatorIndex(for: match) {
                onSelectMatch(index)
            }
        } label: {
            Text(highlightedSnippet(for: match, isActive: isActive))
                .font(.subheadline)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(
            isActive
                ? TaiyakuTheme.accent.opacity(0.10)
                : TaiyakuTheme.surfaceSecondary
        )
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func highlightedSnippet(for match: EPUBSearchMatch, isActive: Bool) -> AttributedString {
        var combined = AttributedString()
        if match.hasLeadingEllipsis {
            var ellipsis = AttributedString("…")
            ellipsis.foregroundColor = .secondary
            combined.append(ellipsis)
        }
        if !match.snippetPrefix.isEmpty {
            var prefix = AttributedString(match.snippetPrefix)
            prefix.foregroundColor = .secondary
            combined.append(prefix)
        }
        var hit = AttributedString(match.snippetMatch)
        hit.font = .subheadline.weight(.bold)
        hit.foregroundColor = TaiyakuTheme.accent
        hit.backgroundColor = TaiyakuTheme.accent.opacity(isActive ? 0.22 : 0.14)
        combined.append(hit)
        if !match.snippetSuffix.isEmpty {
            var suffix = AttributedString(match.snippetSuffix)
            suffix.foregroundColor = .secondary
            combined.append(suffix)
        }
        if match.hasTrailingEllipsis {
            var ellipsis = AttributedString("…")
            ellipsis.foregroundColor = .secondary
            combined.append(ellipsis)
        }
        return combined
    }

    private var emptyStateView: some View {
        let symbolName: String = if controller.isSearching {
            "doc.text.magnifyingglass"
        } else if controller.results?.totalMatchCount == 0 {
            "text.magnifyingglass"
        } else {
            "magnifyingglass"
        }
        return VStack(spacing: 10) {
            Spacer(minLength: 24)
            Image(systemName: symbolName)
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.secondary)
            Text(controller.statusText)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer(minLength: 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TaiyakuTheme.surfaceGrouped)
    }
}

/// Closes the menu when an open search panel comes to hold text: the first character typed, or a panel opened with the
/// last search still in it. A view of its own for the query to be read in, so that a keystroke does not run the reader's
/// body.
struct BookSearchClosesMenu: ViewModifier {
    let panelHoldsText: () -> Bool
    let closeMenu: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: panelHoldsText()) { _, holdsText in
            if holdsText {
                withAnimation(.easeOut(duration: 0.14)) {
                    closeMenu()
                }
            }
        }
    }
}

/// Compact floating Liquid Glass capsule for stepping through search matches while reading.
@MainActor
struct BookSearchStepperPill: View {
    let label: String
    let canGoBack: Bool
    let totalMatches: Int
    let onBack: () -> Void
    let onSearch: () -> Void
    let onPrevious: () -> Void
    let onNext: () -> Void
    let onClear: () -> Void

    /// The least that a finger needs, both ways. The buttons meet at the dividers, and the glass is as high as they are.
    private static let side: CGFloat = 44

    var body: some View {
        HStack(spacing: 0) {
            if canGoBack {
                Button(action: onBack) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(TaiyakuTheme.accent, in: Circle())
                        .modifier(TouchRoom())
                }
                .buttonStyle(.plain)
                .takesTaps()
                .accessibilityLabel("Return to Previous Location")
            }

            Button(action: onSearch) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .modifier(TouchRoom())
            }
            .buttonStyle(.plain)
            .takesTaps()
            .accessibilityLabel("Search Book")

            Divider()
                .frame(height: 16)

            Button(action: onPrevious) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .modifier(TouchRoom())
            }
            .buttonStyle(.plain)
            .takesTaps()
            .disabled(totalMatches == 0)
            .accessibilityLabel("Previous Match")

            Text(label)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .padding(4)

            Button(action: onNext) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .modifier(TouchRoom())
            }
            .buttonStyle(.plain)
            .takesTaps()
            .disabled(totalMatches == 0)
            .accessibilityLabel("Next Match")

            Divider()
                .frame(height: 16)

            Button(action: onClear) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .modifier(TouchRoom())
            }
            .buttonStyle(.plain)
            .takesTaps()
            .accessibilityLabel("Clear Search")
        }
        .taiyakuGlassSurface(in: Capsule(), role: .regularChrome, interactive: true)
        .keepsTaps(in: Capsule())
    }

    private struct TouchRoom: ViewModifier {
        func body(content: Content) -> some View {
            content
                // Narrower only where a long count and a narrow window leave no room for all.
                .frame(
                    minWidth: 32,
                    idealWidth: BookSearchStepperPill.side,
                    maxWidth: BookSearchStepperPill.side,
                    minHeight: BookSearchStepperPill.side
                )
                .contentShape(Rectangle())
        }
    }
}
#endif
