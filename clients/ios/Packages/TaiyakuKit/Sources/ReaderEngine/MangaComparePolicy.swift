import CoreModels

/// Pure-Swift gating, companion resolution, side ordering, and placeholder copy
/// for side-by-side manga edition comparison.
public enum MangaComparePolicy: Sendable {
    /// Minimum viewport width required for side-by-side compare, matching EPUB two-column mode.
    public static let minViewportWidth: Double = BookThemeCSSGenerator.twoColumnMinWidth

    /// Returns `true` when at least two comic editions exist to compare.
    public static func isAvailable(editions: [Edition]) -> Bool {
        editions.reduce(0) { count, edition in
            edition.mediaKind == .comic ? count + 1 : count
        } >= 2
    }

    /// Resolves the active layout mode, falling back from `.compare` to `.single`
    /// when fewer than two comic editions exist or the viewport is narrower than `minViewportWidth`.
    public static func effectiveLayoutMode(
        preferred: PageLayoutMode,
        editions: [Edition],
        viewportWidth: Double
    ) -> PageLayoutMode {
        guard preferred == .compare else {
            return preferred
        }
        guard isAvailable(editions: editions),
              viewportWidth.isFinite,
              viewportWidth >= minViewportWidth
        else {
            return .single
        }
        return .compare
    }

    /// Picks the companion comic edition, honoring `preferredCompanionKey` when valid
    /// and distinct from `activeEditionKey`, otherwise wrapping to the next comic edition.
    public static func resolvedCompanionEdition(
        activeEditionKey: String,
        preferredCompanionKey: String?,
        editions: [Edition]
    ) -> Edition? {
        let comics = editions.filter { $0.mediaKind == .comic }
        guard comics.count >= 2 else {
            return nil
        }
        if let preferred = preferredCompanionKey,
           preferred != activeEditionKey,
           let match = comics.first(where: { $0.key == preferred })
        {
            return match
        }
        if let activeIndex = comics.firstIndex(where: { $0.key == activeEditionKey }) {
            return comics[(activeIndex + 1) % comics.count]
        }
        return comics.first
    }

    /// Maps reading direction to left/right pane assignment so the active edition
    /// sits on the reading-leading side.
    public static func sideOrder(readingDirection: ReadingDirection) -> (leftIsCompanion: Bool, rightIsCompanion: Bool) {
        switch readingDirection {
        case .rtl:
            return (leftIsCompanion: true, rightIsCompanion: false)
        case .ltr:
            return (leftIsCompanion: false, rightIsCompanion: true)
        }
    }

    public static func gapMessage(companionLabel: String) -> String {
        "\(companionLabel) has no page here."
    }

    public static func unalignedMessage(companionLabel: String, activeLabel: String) -> String {
        "\(companionLabel) is not aligned with \(activeLabel)."
    }
}
