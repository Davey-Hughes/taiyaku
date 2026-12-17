import CoreModels
import Foundation
import TaiyakuAPI

/// A rendered unit inside the manga reader: either a single page or a side-by-side pair.
public enum PageSlot: Sendable, Hashable {
    case single(Int)
    case pair(leading: Int, trailing: Int)

    /// Primary 0-based page index representing this slot for progress reporting and edition mapping.
    public var primaryPageIndex: Int {
        switch self {
        case let .single(page):
            return page
        case let .pair(leading, _):
            return leading
        }
    }

    /// All 0-based page indices rendered in this slot in reading order.
    public var pageIndices: [Int] {
        switch self {
        case let .single(page):
            return [page]
        case let .pair(leading, trailing):
            return [leading, trailing]
        }
    }

    /// Returns `true` when this slot displays `page`.
    public func contains(page: Int) -> Bool {
        switch self {
        case let .single(index):
            return index == page
        case let .pair(leading, trailing):
            return leading == page || trailing == page
        }
    }

    /// The reader's page once the pages come to rest on this slot, when it was `page` before. A reader can be
    /// on the second page of a pair, and one who is still on the same pair has not turned to its first.
    public func settledPage(from page: Int) -> Int {
        contains(page: page) ? page : primaryPageIndex
    }
}

/// Pure-Swift layout calculator for single, double-spread (with arbitrary per-page
/// regroup breakpoints), vertical scroll modes, RTL/LTR index mapping, and prefetch windows.
public enum SpreadLayoutCalculator: Sendable {
    /// Builds display slots for a volume of `pageCount` pages using arbitrary regroup breakpoints.
    ///
    /// Double-spread pairing rules:
    /// - Default (empty `regroupBreakpoints`): page `0` renders solo (`.single(0)`), and
    ///   subsequent consecutive portrait pages pair as `(1, 2), (3, 4), ...`.
    /// - Breakpoint at `0`: overrides the default solo cover so page `0` pairs with page `1`
    ///   (`(0, 1), (2, 3), ...`), unless either page is landscape or `1` is also a breakpoint.
    /// - Breakpoint at `p > 0`: forces a spread boundary immediately before `p` so `p` always
    ///   begins a fresh slot (`.pair(p, p + 1)` or `.single(p)`). If `p` would otherwise have
    ///   been the trailing page of `(p - 1, p)`, page `p - 1` renders as `.single(p - 1)`.
    /// - Landscape pages (`width > height`) always render solo and naturally start fresh
    ///   pairing on the following page.
    ///
    /// - Parameters:
    ///   - pageCount: Total number of pages in the active edition.
    ///   - landscapePages: Zero-based indices of wide/landscape spread images (`width > height`).
    ///   - mode: Active reader layout mode.
    ///   - regroupBreakpoints: Zero-based page indices where double-spread pairing resets.
    public static func buildSlots(
        pageCount: Int,
        landscapePages: Set<Int> = [],
        mode: PageLayoutMode,
        regroupBreakpoints: Set<Int>
    ) -> [PageSlot] {
        guard pageCount > 0 else { return [] }

        switch mode {
        case .single, .vertical:
            return (0..<pageCount).map { .single($0) }

        case .doubleSpread:
            var slots: [PageSlot] = []
            slots.reserveCapacity((pageCount + 1) / 2 + 1)
            var index = 0

            if !regroupBreakpoints.contains(0) {
                slots.append(.single(0))
                index = 1
            }

            while index < pageCount {
                if landscapePages.contains(index) {
                    slots.append(.single(index))
                    index += 1
                } else if index + 1 < pageCount,
                          !landscapePages.contains(index + 1),
                          !regroupBreakpoints.contains(index + 1)
                {
                    slots.append(.pair(leading: index, trailing: index + 1))
                    index += 2
                } else {
                    slots.append(.single(index))
                    index += 1
                }
            }
            return slots
        }
    }

    /// Backwards-compatible overload accepting a whole-volume cover `regroupOffset` boolean.
    ///
    /// - Parameters:
    ///   - pageCount: Total number of pages in the active edition.
    ///   - landscapePages: Zero-based indices of wide/landscape spread images (`width > height`).
    ///   - mode: Active reader layout mode.
    ///   - regroupOffset: In `.doubleSpread` mode, `false` keeps page `0` (cover) solo;
    ///     `true` shifts pairing to start at page `0` (equivalent to `regroupBreakpoints: [0]`).
    public static func buildSlots(
        pageCount: Int,
        landscapePages: Set<Int> = [],
        mode: PageLayoutMode,
        regroupOffset: Bool = false
    ) -> [PageSlot] {
        buildSlots(
            pageCount: pageCount,
            landscapePages: landscapePages,
            mode: mode,
            regroupBreakpoints: regroupOffset ? [0] : []
        )
    }

    /// Toggles double-spread regrouping at `page` so invoking "Regroup from this page" on any
    /// displayed slot produces a clean parity flip from that point onward, and toggling again
    /// undoes it without leaving redundant breakpoints.
    ///
    /// - Parameters:
    ///   - page: Zero-based page index targeted by the user.
    ///   - pageCount: Total number of pages in the active edition.
    ///   - landscapePages: Zero-based indices of landscape spread images.
    ///   - currentBreakpoints: Active regroup breakpoints for the edition.
    /// - Returns: Updated breakpoint set (unchanged when regrouping at `page` has no valid effect,
    ///   such as a landscape page or an unpaired trailing single page).
    public static func toggleRegroup(
        at page: Int,
        pageCount: Int,
        landscapePages: Set<Int> = [],
        currentBreakpoints: Set<Int>
    ) -> Set<Int> {
        guard pageCount > 0, page >= 0, page < pageCount else {
            return currentBreakpoints
        }

        let currentSlots = buildSlots(
            pageCount: pageCount,
            landscapePages: landscapePages,
            mode: .doubleSpread,
            regroupBreakpoints: currentBreakpoints
        )
        guard let slotIdx = slotIndex(forPage: page, in: currentSlots) else {
            return currentBreakpoints
        }

        var updated = currentBreakpoints
        let slot = currentSlots[slotIdx]

        switch slot {
        case let .pair(leading, trailing):
            if page == leading {
                if page == 0 {
                    // Cover pair `(0, 1)` came from breakpoint 0; remove it to return cover solo.
                    updated.remove(0)
                } else if updated.contains(page) {
                    // `page` started a regroup boundary; remove it if doing so merges back with `page - 1`.
                    // If `page` was redundant (did not affect pairing), strip it before inserting `trailing`
                    // so we never leave stale breakpoints behind.
                    var candidate = updated
                    candidate.remove(page)
                    let candidateSlots = buildSlots(
                        pageCount: pageCount,
                        landscapePages: landscapePages,
                        mode: .doubleSpread,
                        regroupBreakpoints: candidate
                    )
                    if candidateSlots != currentSlots {
                        updated = candidate
                    } else if trailing < pageCount {
                        candidate.insert(trailing)
                        updated = candidate
                    }
                } else if trailing < pageCount {
                    // Force a boundary before `trailing` so `page` becomes solo and `(page + 1, page + 2)` pair.
                    updated.insert(trailing)
                }
            } else {
                // `page` is the trailing page of `.pair(page - 1, page)`:
                // split before `page` so `page - 1` becomes solo and `page` starts a fresh slot.
                if page == 1 && updated.contains(0) {
                    // Avoid leaving a redundant `{0, 1}` pair when unpairing `(0, 1)`.
                    updated.remove(0)
                } else {
                    updated.insert(page)
                }
            }

        case .single:
            if page == 0 {
                if pageCount > 1, !landscapePages.contains(0), !landscapePages.contains(1) {
                    updated.insert(0)
                    updated.remove(1)
                } else if updated.contains(0) {
                    // Clear a stale cover breakpoint when cover 0 cannot pair (e.g. landscape page 0/1 or 1-page volume).
                    updated.remove(0)
                }
            } else if updated.contains(page + 1),
                      page + 1 < pageCount,
                      !landscapePages.contains(page),
                      !landscapePages.contains(page + 1)
            {
                // `page` was forced solo by breakpoint at `page + 1`; remove it to re-pair `(page, page + 1)`.
                updated.remove(page + 1)
            } else if updated.contains(page) {
                // `page` started a boundary and ended up solo (e.g. before landscape or end of volume);
                // remove breakpoint if that merges `page` back with `page - 1`.
                var candidate = updated
                candidate.remove(page)
                let candidateSlots = buildSlots(
                    pageCount: pageCount,
                    landscapePages: landscapePages,
                    mode: .doubleSpread,
                    regroupBreakpoints: candidate
                )
                if candidateSlots != currentSlots {
                    updated = candidate
                }
            }
        }

        return normalizeBreakpoints(
            updated,
            pageCount: pageCount,
            landscapePages: landscapePages
        )
    }

    /// Removes out-of-range or redundant breakpoints that have no effect on the resulting
    /// double-spread slots while preserving the exact slot sequence produced by `breakpoints`.
    public static func normalizeBreakpoints(
        _ breakpoints: Set<Int>,
        pageCount: Int,
        landscapePages: Set<Int>
    ) -> Set<Int> {
        guard pageCount > 0, !breakpoints.isEmpty else { return [] }
        let targetSlots = buildSlots(
            pageCount: pageCount,
            landscapePages: landscapePages,
            mode: .doubleSpread,
            regroupBreakpoints: breakpoints
        )
        var effective = breakpoints.filter { $0 >= 0 && $0 < pageCount }
        for breakpoint in effective.sorted(by: >) {
            var candidate = effective
            candidate.remove(breakpoint)
            let candidateSlots = buildSlots(
                pageCount: pageCount,
                landscapePages: landscapePages,
                mode: .doubleSpread,
                regroupBreakpoints: candidate
            )
            if candidateSlots == targetSlots {
                effective = candidate
            }
        }
        return effective
    }

    /// Returns `true` when `slot` begins at an active regroup breakpoint.
    public static func hasBreakpoint(in slot: PageSlot, breakpoints: Set<Int>) -> Bool {
        breakpoints.contains(slot.primaryPageIndex)
    }

    /// Finds the slot index containing `page`, or `nil` if not present.
    public static func slotIndex(forPage page: Int, in slots: [PageSlot]) -> Int? {
        slots.firstIndex { $0.contains(page: page) }
    }

    /// Returns `true` when the slot displaying `pageIndex` reaches the final page (`pageCount - 1`).
    ///
    /// Handles double-spread volumes ending on a `.pair(leading: n-2, trailing: n-1)` slot where
    /// `primaryPageIndex` is `n-2` even though the final page `n-1` is already on screen.
    public static func isCompleted(
        pageIndex: Int,
        pageCount: Int,
        in slots: [PageSlot]
    ) -> Bool {
        guard pageCount > 0 else { return false }
        if let slotIdx = slotIndex(forPage: pageIndex, in: slots) {
            return (slots[slotIdx].pageIndices.max() ?? pageIndex) >= pageCount - 1
        }
        return pageIndex >= pageCount - 1
    }

    /// Returns sorted page indices to prefetch within `0..<pageCount`, covering `currentPage ± radius`.
    public static func prefetchIndices(
        around currentPage: Int,
        pageCount: Int,
        radius: Int = 3
    ) -> [Int] {
        guard pageCount > 0 else { return [] }
        let clampedCenter = min(max(currentPage, 0), pageCount - 1)
        let effectiveRadius = max(0, radius)
        let lower = max(0, clampedCenter - effectiveRadius)
        let upper = min(pageCount - 1, clampedCenter + effectiveRadius)
        return Array(lower...upper)
    }

    /// Returns prefetch indices ordered outward from `currentPage` (center, +1, -1, +2, -2, ...).
    public static func prefetchPriorityOrder(
        around currentPage: Int,
        pageCount: Int,
        radius: Int = 3
    ) -> [Int] {
        guard pageCount > 0 else { return [] }
        let clampedCenter = min(max(currentPage, 0), pageCount - 1)
        let effectiveRadius = max(0, radius)
        var result: [Int] = [clampedCenter]
        result.reserveCapacity(effectiveRadius * 2 + 1)

        if effectiveRadius > 0 {
            for offset in 1...effectiveRadius {
                let forward = clampedCenter + offset
                if forward < pageCount {
                    result.append(forward)
                }
                let backward = clampedCenter - offset
                if backward >= 0 {
                    result.append(backward)
                }
            }
        }
        return result
    }

    /// Maps a logical reading-order slot index to a collection-view item index.
    ///
    /// Horizontal `.rtl` reverses display order so slot `0` sits on the right and swiping
    /// left-to-right advances toward higher slot indices. Vertical mode never reverses.
    public static func displayIndex(
        forSlot slotIndex: Int,
        slotCount: Int,
        direction: ReadingDirection,
        mode: PageLayoutMode
    ) -> Int {
        guard slotCount > 0 else { return 0 }
        let clamped = min(max(slotIndex, 0), slotCount - 1)
        if mode != .vertical && direction == .rtl {
            return (slotCount - 1) - clamped
        }
        return clamped
    }

    /// Maps a collection-view item index back to a logical reading-order slot index.
    public static func slotIndex(
        forDisplayIndex displayIndex: Int,
        slotCount: Int,
        direction: ReadingDirection,
        mode: PageLayoutMode
    ) -> Int {
        displayIndexForSymmetricInverse(
            displayIndex: displayIndex,
            slotCount: slotCount,
            direction: direction,
            mode: mode
        )
    }

    private static func displayIndexForSymmetricInverse(
        displayIndex: Int,
        slotCount: Int,
        direction: ReadingDirection,
        mode: PageLayoutMode
    ) -> Int {
        guard slotCount > 0 else { return 0 }
        let clamped = min(max(displayIndex, 0), slotCount - 1)
        if mode != .vertical && direction == .rtl {
            return (slotCount - 1) - clamped
        }
        return clamped
    }

    /// Returns `true` when pixel dimensions represent a landscape spread.
    public static func isLandscape(width: Int, height: Int) -> Bool {
        width > height && height > 0
    }
}

/// Maps a 0-based page index from one edition key to the corresponding page index in another edition.
public typealias EditionPageMapper = @Sendable (
    _ fromEditionKey: String,
    _ pageIndex: Int,
    _ toEditionKey: String
) -> Int

/// Helpers for constructing `EditionPageMapper` closures backed by `TaiyakuAPI.EditionMapper`
/// with proportional fallback when sidecar alignment metadata is unavailable.
public enum ReaderEditionMapping: Sendable {
    public static func makeMapper(
        detail: TaiyakuWorkDetail?,
        editions: [Edition]
    ) -> EditionPageMapper {
        let pageCounts = Dictionary(uniqueKeysWithValues: editions.map { ($0.key, $0.pageCount) })
        return { fromKey, pageIndex, toKey in
            if let detail {
                return EditionMapper.targetPage(
                    fromEdition: fromKey,
                    pageIndex: pageIndex,
                    toEdition: toKey,
                    detail: detail
                )
            }
            let toCount = pageCounts[toKey] ?? 0
            guard toCount > 0 else { return 0 }
            if fromKey == toKey {
                return min(max(pageIndex, 0), toCount - 1)
            }
            let fromCount = pageCounts[fromKey] ?? 0
            guard fromCount > 0 else {
                return min(max(pageIndex, 0), toCount - 1)
            }
            let clampedSource = max(0, pageIndex)
            let ratio = Double(clampedSource) / Double(fromCount)
            let scaled = Int((ratio * Double(toCount)).rounded())
            return min(max(scaled, 0), toCount - 1)
        }
    }
}
