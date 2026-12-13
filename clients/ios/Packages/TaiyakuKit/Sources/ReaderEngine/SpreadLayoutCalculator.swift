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
}

/// Pure-Swift layout calculator for single, double-spread (with regroup offset),
/// vertical scroll modes, RTL/LTR index mapping, and prefetch windows.
public enum SpreadLayoutCalculator: Sendable {
    /// Builds display slots for a volume of `pageCount` pages.
    ///
    /// - Parameters:
    ///   - pageCount: Total number of pages in the active edition.
    ///   - landscapePages: Zero-based indices of wide/landscape spread images (`width > height`).
    ///     Landscape pages always render solo and never pair with neighboring portrait pages.
    ///   - mode: Active reader layout mode.
    ///   - regroupOffset: In `.doubleSpread` mode, `false` keeps page `0` (cover) solo;
    ///     `true` shifts pairing to start at page `0`.
    public static func buildSlots(
        pageCount: Int,
        landscapePages: Set<Int> = [],
        mode: PageLayoutMode,
        regroupOffset: Bool = false
    ) -> [PageSlot] {
        guard pageCount > 0 else { return [] }

        switch mode {
        case .single, .vertical:
            return (0..<pageCount).map { .single($0) }

        case .doubleSpread:
            var slots: [PageSlot] = []
            slots.reserveCapacity((pageCount + 1) / 2 + 1)
            var index = 0

            if !regroupOffset {
                slots.append(.single(0))
                index = 1
            }

            while index < pageCount {
                if landscapePages.contains(index) {
                    slots.append(.single(index))
                    index += 1
                } else if index + 1 < pageCount && !landscapePages.contains(index + 1) {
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
