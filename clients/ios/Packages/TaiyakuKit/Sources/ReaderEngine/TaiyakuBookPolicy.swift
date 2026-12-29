import CoreModels
import Foundation
import TaiyakuAPI

/// What can stand at the bottom of the bare page. The stepper takes the place of chapter and progress, and the pill of
/// the highlight match mode stands between them.
enum BookBottomPill {
    case highlightMatch, searchStepper
}

/// Pure-Swift gating, companion resolution, layout policy, and reset rules
/// for the `/book`-backed EPUB reader.
public enum TaiyakuBookPolicy: Sendable {
    /// Minimum viewport width required for side-by-side compare columns and two-column spreads.
    public static let wideViewportMinWidth: Double = BookThemeCSSGenerator.twoColumnMinWidth

    /// Filters to EPUB editions that are also present in `book` when a `/book` document is loaded.
    public static func eligibleEditions(
        from editions: [Edition],
        in book: TaiyakuBookDocument?
    ) -> [Edition] {
        editions.filter { edition in
            guard edition.mediaKind == .epub else { return false }
            if let book {
                return book.editions[edition.key] != nil
            }
            return true
        }
    }

    /// Returns editions selectable in the current connectivity state.
    /// Offline mode requires each edition's own archive to be downloaded locally.
    public static func selectableEditions(
        from editions: [Edition],
        in book: TaiyakuBookDocument?,
        isOffline: Bool
    ) -> [Edition] {
        let eligible = eligibleEditions(from: editions, in: book)
        guard isOffline else { return eligible }
        return eligible.filter { $0.downloadState.isCompleted }
    }

    /// Resolves the active presentation mode without mutating the user's stored preference.
    public static func effectiveViewMode(
        preferred: BookEditionViewMode,
        selectableEditions: [Edition],
        hasBookDocument: Bool
    ) -> BookEditionViewMode {
        guard hasBookDocument, selectableEditions.count >= 2 else {
            return .oneEdition
        }
        return preferred
    }

    /// The view mode once a companion is picked: one edition has no companion to show, so the pick
    /// opens the paired view.
    public static func viewModeAfterPickingCompanion(
        current: BookEditionViewMode,
        paired: BookEditionViewMode
    ) -> BookEditionViewMode {
        current == .oneEdition ? paired : current
    }

    /// Whether chapter and progress are on screen. The open menu always has them; on the bare page
    /// anything drawn over them takes their place. The highlight match mode's pill is not: the row keeps room for it.
    static func showsReadingLine(
        isEnabled: Bool,
        isMenuOpen: Bool,
        bottomPill: BookBottomPill?,
        showsEndOfVolume: Bool
    ) -> Bool {
        isMenuOpen || (isEnabled && bottomPill != .searchStepper && !showsEndOfVolume)
    }

    /// The one pill at the bottom of the page. The menu, a panel (the search or the text settings) and the
    /// end-of-volume banner take its place. The highlight match mode goes before the search: its pill is the only
    /// way to see that the mode is on and to end it, and the search is as it was once the mode is over.
    static func bottomPill(
        isMenuOpen: Bool,
        isPanelOpen: Bool,
        showsEndOfVolume: Bool,
        isHighlightMatchModeOn: Bool,
        hasSearchMatch: Bool
    ) -> BookBottomPill? {
        guard !isMenuOpen, !isPanelOpen, !showsEndOfVolume else { return nil }
        if isHighlightMatchModeOn { return .highlightMatch }
        return hasSearchMatch ? .searchStepper : nil
    }

    /// Returns `true` only in `.compare` mode when the viewport is at least `wideViewportMinWidth`.
    public static func usesSideBySideColumns(
        mode: BookEditionViewMode,
        viewportWidth: Double
    ) -> Bool {
        mode == .compare
            && viewportWidth.isFinite
            && viewportWidth >= wideViewportMinWidth
    }

    /// Picks the companion edition, honoring `preferredCompanionKey` when valid and distinct from
    /// `activeEditionKey`, otherwise wrapping to the next selectable edition.
    public static func resolvedCompanionEdition(
        activeEditionKey: String,
        preferredCompanionKey: String?,
        selectableEditions: [Edition]
    ) -> Edition? {
        guard selectableEditions.count >= 2 else { return nil }
        if let preferredCompanionKey,
           preferredCompanionKey != activeEditionKey,
           let match = selectableEditions.first(where: { $0.key == preferredCompanionKey })
        {
            return match
        }
        if let activeIndex = selectableEditions.firstIndex(where: { $0.key == activeEditionKey }) {
            return selectableEditions[(activeIndex + 1) % selectableEditions.count]
        }
        return selectableEditions.first(where: { $0.key != activeEditionKey }) ?? selectableEditions.first
    }

    /// Compare and interlinear views stay horizontal so aligned passages remain readable side by side
    /// or stacked under each sentence.
    ///
    /// `knownIsJapanese` is `TaiyakuBookEngine.isJapanese(edition:)` of `activeEdition` from a caller that
    /// keeps it: an edition with no usable language tag is classified by sampling its text, which is too
    /// much to do at every scroll event.
    public static func resolvesToVertical(
        mode: BookEditionViewMode,
        writingDirection: BookWritingDirection,
        activeEdition: TaiyakuBookEdition,
        knownIsJapanese: Bool? = nil
    ) -> Bool {
        guard mode == .oneEdition else { return false }
        let isJapanese = knownIsJapanese ?? TaiyakuBookEngine.isJapanese(edition: activeEdition)
        let prefersVertical = activeEdition.pageProgressionDirection?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() == "rtl"
        return writingDirection.resolvesToVertical(
            isJapanese: isJapanese,
            prefersVertical: prefersVertical
        )
    }

    /// Shows the furigana toggle whenever any currently displayed edition is Japanese.
    ///
    /// `knownActiveIsJapanese` and `knownCompanionIsJapanese` are what `knownIsJapanese` is to
    /// `resolvesToVertical`. The companion's is asked for only when it decides.
    public static func showsFuriganaToggle(
        mode: BookEditionViewMode,
        activeEdition: TaiyakuBookEdition,
        companionEdition: TaiyakuBookEdition?,
        knownActiveIsJapanese: Bool? = nil,
        knownCompanionIsJapanese: @autoclosure () -> Bool? = nil
    ) -> Bool {
        if knownActiveIsJapanese ?? TaiyakuBookEngine.isJapanese(edition: activeEdition) {
            return true
        }
        guard mode != .oneEdition, let companionEdition else {
            return false
        }
        return knownCompanionIsJapanese() ?? TaiyakuBookEngine.isJapanese(edition: companionEdition)
    }

    /// Two-column spreads apply only to single-edition paged reading.
    public static func allowsTwoColumnOnWideScreens(
        mode: BookEditionViewMode,
        layoutMode: BookLayoutMode
    ) -> Bool {
        mode == .oneEdition && layoutMode == .paged
    }

    /// Explains why the wide-screen two-column toggle is unavailable in the active view mode.
    public static func twoColumnDisabledReason(mode: BookEditionViewMode) -> String? {
        switch mode {
        case .oneEdition:
            return nil
        case .compare:
            return "Not available while comparing editions"
        case .interlinear:
            return "Not available in interlinear mode"
        }
    }

    /// Resets appearance, typography, layout, and direction preferences while preserving the
    /// edition presentation mode, the paired view and the interlinear reveal preference.
    public static func preferencesAfterReset(_ current: BookReaderPreferences) -> BookReaderPreferences {
        var reset = BookReaderPreferences.default
        reset.editionViewMode = current.editionViewMode
        reset.hideInterlinearTranslation = current.hideInterlinearTranslation
        reset.pairedViewMode = current.pairedViewMode
        return reset
    }

    /// A search of spaces alone finds nothing, so the panel holding it counts as empty.
    static func isSearchEmpty(_ query: String) -> Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Explains why multi-edition `/book` modes are unavailable in the current state, or `nil`
    /// when no restriction message applies.
    public static func unavailableModeMessage(
        isOffline: Bool,
        eligibleCount: Int,
        selectableCount: Int,
        fallbackReason: TaiyakuBookUnavailableReason?
    ) -> String? {
        if let fallbackReason {
            switch fallbackReason {
            case .streamingNotAllowed:
                return "Your account does not permit streaming for book alignment."
            case .endpointUnsupported:
                return "This server does not support book alignment."
            }
        }
        if isOffline, eligibleCount >= 2, selectableCount < 2 {
            return "Download another edition to compare offline."
        }
        return nil
    }
}
