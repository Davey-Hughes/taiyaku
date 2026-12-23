import CoreModels

/// This session's measurements, over the ones the store keeps between sessions.
///
/// A flip asks for its correction on the main thread, so every answer comes from memory and the store is only
/// used off it: another write to the same database can take long. A store that throws costs measuring again.
@MainActor
public final class PageMatchCache {
    private let store: (any PageMatchStoring)?
    /// Each pair low to high, as the store has it.
    private var measured: [PageMatchFiles: [PageMatchPair: PageMeasurement]] = [:]
    /// The reads under way, for whoever asks for the same files meanwhile.
    private(set) var loads: [PageMatchFiles: Task<Void, Never>] = [:]
    private var loaded: Set<PageMatchFiles> = []
    private var lastSave: Task<Void, Never>?

    public init(store: (any PageMatchStoring)?) {
        self.store = store
    }

    /// Reads what earlier sessions measured between any of these files, `first` before the rest. The store is asked
    /// which pairs it has, since a volume of many files makes thousands and the store keeps few. Once the caller is
    /// cancelled, only the read under way goes on.
    public func load(among files: Set<String>, first: PageMatchFiles?) async {
        guard let store else { return }
        let stored = await Task.detached(priority: .utility) {
            (try? store.filePairs(among: files)) ?? []
        }.value
        let inTurn = stored.filter { $0 == first } + stored.filter { $0 != first }
        for pair in inTurn {
            guard !Task.isCancelled else { return }
            await load(pair)
        }
        guard !Task.isCancelled, !inTurn.isEmpty else { return }
        // Turned round, so that `first` ends as the last used and the rest keep their order: the store drops the pair
        // used longest ago. Marked even if all were in memory, since the reader can have opened at another pair.
        await Task.detached(priority: .utility) { try? store.markUsed(inTurn.reversed()) }.value
    }

    /// Reads what earlier sessions measured of these files, once a session however often it is asked.
    public func load(_ files: PageMatchFiles) async {
        guard let store, !loaded.contains(files) else { return }
        if let load = loads[files] {
            await load.value
            return
        }
        let load = Task {
            let stored = await Task.detached(priority: .utility) {
                (try? store.measurements(for: files)) ?? [:]
            }.value
            // What was measured while the store was read is newer than what it held.
            measured[files, default: [:]].merge(stored) { session, _ in session }
            loaded.insert(files)
            loads[files] = nil
        }
        loads[files] = load
        await load.value
    }

    /// Oriented `a` to `b`, whichever way it was measured.
    public func measurement(for pair: PageMatchPair) -> PageMeasurement? {
        let kept = measured[PageMatchFiles(pair)]
        return pair.aIsLow ? kept?[pair] : kept?[pair.inverted]?.inverted
    }

    /// `measurement` is oriented `a` to `b`.
    public func put(_ measurement: PageMeasurement, for pair: PageMatchPair) {
        measured[PageMatchFiles(pair), default: [:]][pair.aIsLow ? pair : pair.inverted]
            = pair.aIsLow ? measurement : measurement.inverted
        guard let store else { return }
        // One after another: the later measurement of a pair is the one to keep, and saves that wait on a busy
        // database hold one thread between them.
        lastSave = Task.detached(priority: .utility) { [lastSave] in
            await lastSave?.value
            try? store.save(measurement, for: pair)
        }
    }

    /// What to draw for the pair: its own measurement, else its files' typical correction, and none for a landscape page.
    public func fit(for pair: PageMatchPair) -> PageFit? {
        switch measurement(for: pair) {
        case .landscape:
            nil
        case let .matched(_, s, dx, dy, aspectA, _):
            PageFit(s: s, dx: dx, dy: dy, aspectA: aspectA)
        case .weak, .blank, nil:
            typicalFit(for: pair)
        }
    }

    /// The scale is the whole file's; left and right pages sit differently in a scan, so the shift comes only from
    /// pages on the read page's side.
    private func typicalFit(for pair: PageMatchPair) -> PageFit? {
        let matched = (measured[PageMatchFiles(pair)] ?? [:]).compactMap { kept, measurement -> (page: Int, fit: PageFit)? in
            let page = pair.aIsLow ? kept.a.page : kept.b.page
            guard case let .matched(_, s, dx, dy, _, _) = pair.aIsLow ? measurement : measurement.inverted else {
                return nil
            }
            return (page, PageFit(s: s, dx: dx, dy: dy, aspectA: nil))
        }
        guard let s = Self.median(matched.map(\.fit.s)) else { return nil }
        let sameSide = matched.filter { $0.page.isMultiple(of: 2) == pair.a.page.isMultiple(of: 2) }
        return PageFit(
            s: s,
            dx: Self.median(sameSide.map(\.fit.dx)) ?? 0,
            dy: Self.median(sameSide.map(\.fit.dy)) ?? 0,
            aspectA: nil
        )
    }

    /// The upper middle value of an even count, so a median is always one measured value.
    private static func median(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.sorted()[values.count / 2]
    }
}
