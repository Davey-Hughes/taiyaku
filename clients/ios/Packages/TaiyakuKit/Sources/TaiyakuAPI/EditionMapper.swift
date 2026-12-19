import Foundation

/// Outcome of resolving a page in one edition against another edition's L0 alignments.
public enum EditionPageCorrespondence: Sendable, Equatable {
    case aligned(pageIndex: Int)
    /// The two editions are connected by alignment data, but this page has no counterpart.
    case gap
    /// No alignment path connects the two editions (or the source/target page cannot be queried).
    case unaligned
}

/// Lightweight edition-to-edition page mapper.
///
/// Uses L0 alignment runs from `TaiyakuWorkDetail` when a direct, inverted, or
/// hub-composed correspondence exists. `correspondence(...)` preserves `.gap` and
/// `.unaligned` distinctly for side-by-side comparison, while `targetPage(...)`
/// falls back to proportional mapping for manual edition switching.
public enum EditionMapper {
    public static func correspondence(
        fromEdition: String,
        pageIndex: Int,
        toEdition: String,
        detail: TaiyakuWorkDetail
    ) -> EditionPageCorrespondence {
        guard let toData = detail.editions[toEdition], toData.totalPages > 0 else {
            return .unaligned
        }

        if fromEdition == toEdition {
            return .aligned(pageIndex: clamp(pageIndex, to: toData.totalPages))
        }

        return resolveCorrespondence(
            fromEdition: fromEdition,
            pageIndex: pageIndex,
            toEdition: toEdition,
            toData: toData,
            detail: detail
        )
    }

    public static func targetPage(
        fromEdition: String,
        pageIndex: Int,
        toEdition: String,
        detail: TaiyakuWorkDetail
    ) -> Int {
        guard let toEditionData = detail.editions[toEdition] else {
            return max(0, pageIndex)
        }
        let toPageCount = toEditionData.totalPages
        guard toPageCount > 0 else {
            return 0
        }

        if case let .aligned(alignedPage) = correspondence(
            fromEdition: fromEdition,
            pageIndex: pageIndex,
            toEdition: toEdition,
            detail: detail
        ) {
            return alignedPage
        }

        let fromPageCount = detail.editions[fromEdition]?.totalPages ?? 0
        guard fromPageCount > 0 else {
            return clamp(pageIndex, to: toPageCount)
        }

        let clampedSource = max(0, pageIndex)
        let ratio = Double(clampedSource) / Double(fromPageCount)
        let scaled = Int((ratio * Double(toPageCount)).rounded())
        return clamp(scaled, to: toPageCount)
    }

    // MARK: - L0 Alignment Resolution

    private enum SlotHalf: Equatable {
        case left
        case right
    }

    private struct Slot: Equatable {
        let page: Int
        let half: SlotHalf?
    }

    private struct SlotRange: Equatable {
        let start: Int
        let end: Int

        var length: Int { end - start + 1 }

        func contains(_ slot: Int) -> Bool {
            slot >= start && slot <= end
        }
    }

    private struct SlotRun: Equatable {
        let a: SlotRange
        let b: SlotRange?
    }

    private static func resolveCorrespondence(
        fromEdition: String,
        pageIndex: Int,
        toEdition: String,
        toData: TaiyakuSidecarEdition,
        detail: TaiyakuWorkDetail
    ) -> EditionPageCorrespondence {
        guard pageIndex >= 0,
              let fromData = detail.editions[fromEdition]
        else {
            return .unaligned
        }

        let reading = detail.work.reading
        let fromSlots = expandSlots(for: fromData, reading: reading)
        let toSlots = expandSlots(for: toData, reading: reading)

        // Check every slot owned by `pageIndex` in reading order so a spread where only
        // one half is paired still aligns to its counterpart page.
        let sourceSlotIndices = fromSlots.indices.filter { fromSlots[$0].page == pageIndex }
        guard !sourceSlotIndices.isEmpty else {
            return .unaligned
        }

        if edgeBetween(fromEdition, toEdition, in: detail.alignments) != nil {
            guard let runs = orientedRuns(
                from: fromEdition,
                to: toEdition,
                fromSlots: fromSlots,
                toSlots: toSlots,
                alignments: detail.alignments
            ) else {
                return .unaligned
            }
            for sourceSlotIndex in sourceSlotIndices {
                if let targetSlotIndex = counterpart(in: runs, slot: sourceSlotIndex),
                   targetSlotIndex >= 0,
                   targetSlotIndex < toSlots.count
                {
                    return .aligned(pageIndex: clamp(toSlots[targetSlotIndex].page, to: toData.totalPages))
                }
            }
            return .gap
        }

        // Compose two legs through the sidecar's hub.
        guard detail.hub != fromEdition,
              detail.hub != toEdition,
              let hubData = detail.editions[detail.hub]
        else {
            return .unaligned
        }
        let hubSlots = expandSlots(for: hubData, reading: reading)
        guard let firstLeg = orientedRuns(
            from: fromEdition,
            to: detail.hub,
            fromSlots: fromSlots,
            toSlots: hubSlots,
            alignments: detail.alignments
        ),
        let secondLeg = orientedRuns(
            from: detail.hub,
            to: toEdition,
            fromSlots: hubSlots,
            toSlots: toSlots,
            alignments: detail.alignments
        ) else {
            return .unaligned
        }
        for sourceSlotIndex in sourceSlotIndices {
            if let hubSlotIndex = counterpart(in: firstLeg, slot: sourceSlotIndex),
               let targetSlotIndex = counterpart(in: secondLeg, slot: hubSlotIndex),
               targetSlotIndex >= 0,
               targetSlotIndex < toSlots.count
            {
                return .aligned(pageIndex: clamp(toSlots[targetSlotIndex].page, to: toData.totalPages))
            }
        }
        return .gap
    }

    private static func orientedRuns(
        from: String,
        to: String,
        fromSlots: [Slot],
        toSlots: [Slot],
        alignments: [TaiyakuAlignment]
    ) -> [SlotRun]? {
        guard let edge = edgeBetween(from, to, in: alignments) else {
            return nil
        }
        if edge.from == from {
            return parseRuns(edge, fromSlots: fromSlots, toSlots: toSlots)
        } else {
            guard let parsed = parseRuns(edge, fromSlots: toSlots, toSlots: fromSlots) else {
                return nil
            }
            return invert(parsed)
        }
    }

    private static func edgeBetween(
        _ a: String,
        _ b: String,
        in alignments: [TaiyakuAlignment]
    ) -> TaiyakuAlignment? {
        if let direct = alignments.first(where: { $0.from == a && $0.to == b }) {
            return direct
        }
        return alignments.first(where: { $0.from == b && $0.to == a })
    }

    private static func expandSlots(
        for edition: TaiyakuSidecarEdition,
        reading: TaiyakuReadingDirection
    ) -> [Slot] {
        let spreadSet = Set(edition.spreads)
        let firstHalf: SlotHalf = reading == .rtl ? .right : .left
        let secondHalf: SlotHalf = reading == .rtl ? .left : .right

        var slots: [Slot] = []
        slots.reserveCapacity(edition.totalPages + spreadSet.count)
        for page in 0..<edition.totalPages {
            if spreadSet.contains(page) {
                slots.append(Slot(page: page, half: firstHalf))
                slots.append(Slot(page: page, half: secondHalf))
            } else {
                slots.append(Slot(page: page, half: nil))
            }
        }
        return slots
    }

    private static func parseRuns(
        _ alignment: TaiyakuAlignment,
        fromSlots: [Slot],
        toSlots: [Slot]
    ) -> [SlotRun]? {
        var result: [SlotRun] = []
        result.reserveCapacity(alignment.runs.count)
        for entry in alignment.runs {
            guard let aRange = parseRange(entry.a, in: fromSlots) else {
                return nil
            }
            let bRange: SlotRange?
            if let bText = entry.b {
                guard let parsedB = parseRange(bText, in: toSlots),
                      parsedB.length == aRange.length
                else {
                    return nil
                }
                bRange = parsedB
            } else {
                bRange = nil
            }
            result.append(SlotRun(a: aRange, b: bRange))
        }
        return result
    }

    private static func parseRange(_ text: String, in slots: [Slot]) -> SlotRange? {
        guard let (startSlot, endSlot) = parseSpan(text),
              let startIndex = slotIndex(in: slots, matching: startSlot),
              let endIndex = slotIndex(in: slots, matching: endSlot),
              startIndex <= endIndex
        else {
            return nil
        }
        return SlotRange(start: startIndex, end: endIndex)
    }

    private static func parseSpan(_ text: String) -> (start: Slot, end: Slot)? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            guard let slot = parseSlot(String(parts[0])) else { return nil }
            return (slot, slot)
        case 2:
            guard let start = parseSlot(String(parts[0])),
                  let end = parseSlot(String(parts[1]))
            else {
                return nil
            }
            return (start, end)
        default:
            return nil
        }
    }

    private static func parseSlot(_ text: String) -> Slot? {
        guard !text.isEmpty else { return nil }
        let half: SlotHalf?
        let digits: Substring
        switch text.last {
        case "L":
            half = .left
            digits = text.dropLast()
        case "R":
            half = .right
            digits = text.dropLast()
        default:
            half = nil
            digits = text[...]
        }
        guard !digits.isEmpty,
              digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let page = Int(digits)
        else {
            return nil
        }
        return Slot(page: page, half: half)
    }

    private static func slotIndex(in slots: [Slot], matching target: Slot) -> Int? {
        slots.firstIndex { candidate in
            candidate.page == target.page && (target.half == nil || candidate.half == target.half)
        }
    }

    private static func invert(_ runs: [SlotRun]) -> [SlotRun] {
        runs.compactMap { run in
            guard let b = run.b else { return nil }
            return SlotRun(a: b, b: run.a)
        }
        .sorted { $0.a.start < $1.a.start }
    }

    private static func counterpart(in runs: [SlotRun], slot: Int) -> Int? {
        guard let run = runs.first(where: { $0.a.contains(slot) }),
              let target = run.b
        else {
            return nil
        }
        return target.start + (slot - run.a.start)
    }

    private static func clamp(_ value: Int, to count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(value, 0), count - 1)
    }
}
