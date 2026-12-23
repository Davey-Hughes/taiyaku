import ArchiveReader
import CoreGraphics
import CoreModels
import Foundation

/// One pair to measure, and where its two pages come from.
public struct PageMatchJob: Sendable {
    struct PageSource: Sendable {
        /// Within the provider's edition, where the pair counts within the member file.
        let pageIndex: Int
        let provider: any PageProvider
        /// The page as the reader holds it, or `nil` when it has to be fetched. Asked for off the main thread.
        let decoded: @Sendable () -> CGImage?
    }

    let pair: PageMatchPair
    let a: PageSource
    let b: PageSource
}

/// Measures one pair at a time, so the reader's own loads never compete with a queue of them.
///
/// The queue is `web/src/pageMatch/measurer.ts`'s, with two differences. One measurer serves the whole app, so only a
/// page that will not decode is given up for the session: it would fail the same way each time, and a fetch may not.
/// And a flip here goes on at its cap: only those still waiting have a place in the queue, the newest of them first.
@MainActor
public final class PageMeasurer {
    /// A flip waiting in `ensure`.
    private struct Flip {
        let id = UUID()
        let job: PageMatchJob
        let goOn: AsyncStream<Void>.Continuation
    }

    public let cache: PageMatchCache
    private let measure: @Sendable (PageMatchJob) async throws -> PageMeasurement

    /// Oldest first. The newest goes first: its page is the one the reader is waiting to see.
    private var flips: [Flip] = []
    /// The jobs of the place the reader rests on, and whether that place has been left.
    private var planned: [PageMatchJob] = []
    private var isStale: @MainActor () -> Bool = { true }
    /// The reader that last planned a place or had a flip wait. The whole queue counts as its own.
    private weak var lastToAsk: AnyObject?
    /// How many times a place has been planned, to tell one planned while a pair was in hand.
    private(set) var plans = 0
    private var isWorking = false
    private var running: Task<PageMeasurement, any Error>?
    private var failed: Set<PageMatchPair> = []

    public convenience init(cache: PageMatchCache) {
        self.init(cache: cache, measure: Self.fetchAndMatch)
    }

    init(cache: PageMatchCache, measure: @escaping @Sendable (PageMatchJob) async throws -> PageMeasurement) {
        self.cache = cache
        self.measure = measure
    }

    /// Replaces the place's jobs not yet started; pairs flips are waiting for stay. `stale` is asked before each job
    /// starts, and once it answers true the rest are dropped.
    public func ahead(_ jobs: [PageMatchJob], for reader: AnyObject, stale: @escaping @MainActor () -> Bool) {
        lastToAsk = reader
        planned = jobs
        isStale = stale
        plans += 1
        work()
    }

    /// For a reader that closes, or whose app is left: the pair in hand fetches nothing more, and a waiting flip goes
    /// on without its pair. Does nothing for a reader that was not the last to ask: the next volume's opens before the
    /// one it follows has closed, and either can close first.
    public func stop(for reader: AnyObject) {
        guard lastToAsk === reader else { return }
        planned = []
        running?.cancel()
        for flip in flips { flip.goOn.finish() }
        flips = []
    }

    /// Measures this pair before any other not yet started, unless a newer flip asks for its own. Returns once it is
    /// kept or has failed, or at `cap`, and at once when the caller is cancelled. Once this has returned, the pair is
    /// measured and kept only if it was in hand by then, or a place or another flip asks for it.
    public func ensure(_ job: PageMatchJob, for reader: AnyObject, upTo cap: Duration) async {
        guard !isSettled(job.pair) else { return }
        lastToAsk = reader
        // Whichever pair is in hand, this flip waits for it to end.
        if let running { Self.hurry(running) }
        let (waiting, goOn) = AsyncStream<Void>.makeStream()
        let flip = Flip(job: job, goOn: goOn)
        flips.append(flip)
        work()
        // A pair already in the store need not wait for its turn.
        Task {
            await cache.load(PageMatchFiles(job.pair))
            if isSettled(job.pair) { release(job.pair) }
        }
        // Not a task group, which would wait for the store or the fetch to end, whatever the cap.
        let limit = Task {
            try? await Task.sleep(for: cap)
            goOn.finish()
        }
        for await _ in waiting {}
        limit.cancel()
        flips.removeAll { $0.id == flip.id }
    }

    /// What to measure next, once a place that was left has been dropped.
    private func next() -> PageMatchJob? {
        if let flip = flips.last { return flip.job }
        if !planned.isEmpty, isStale() { planned = [] }
        return planned.first
    }

    private func work() {
        guard !isWorking else { return }
        isWorking = true
        Task(priority: .utility) {
            while let candidate = next() {
                await cache.load(PageMatchFiles(candidate.pair))
                // The queue may have changed, or the place been left, while the store was read.
                guard let job = next(), job.pair == candidate.pair else { continue }
                let isWaitedFor = !flips.isEmpty
                // A flip stays until it goes on.
                if !isWaitedFor { planned.removeFirst() }
                if isSettled(job.pair) {
                    release(job.pair)
                } else {
                    await run(job, priority: isWaitedFor ? .userInitiated : .utility)
                }
            }
            isWorking = false
        }
    }

    private func run(_ job: PageMatchJob, priority: TaskPriority) async {
        let task = Task.detached(priority: priority) { [measure] in try await measure(job) }
        running = task
        let plan = plans
        let result = await task.result
        running = nil
        switch result {
        case let .success(measurement):
            cache.put(measurement, for: job.pair)
        case let .failure(error) where error is Unreadable:
            failed.insert(Self.key(job.pair))
        case .failure:
            // Whoever wants a pair that was stopped has asked for it since.
            if task.isCancelled { return }
            // Tried when next asked for, and a place planned since it was started has asked.
            if plan == plans {
                let key = Self.key(job.pair)
                planned.removeAll { Self.key($0.pair) == key }
            }
        }
        release(job.pair)
    }

    private func isSettled(_ pair: PageMatchPair) -> Bool {
        failed.contains(Self.key(pair)) || cache.measurement(for: pair) != nil
    }

    /// Lets the flips waiting for the pair go on.
    private func release(_ pair: PageMatchPair) {
        let key = Self.key(pair)
        for flip in flips where Self.key(flip.job.pair) == key { flip.goOn.finish() }
        flips.removeAll { Self.key($0.job.pair) == key }
    }

    /// The pair whichever way round it is read.
    private static func key(_ pair: PageMatchPair) -> PageMatchPair {
        pair.aIsLow ? pair : pair.inverted
    }

    /// Raises the task's priority: it takes on that of a task waiting for it.
    private static func hurry(_ task: Task<PageMeasurement, any Error>) {
        Task.detached(priority: .userInitiated) { _ = await task.result }
    }
}

extension PageMeasurer {
    /// A page that was fetched and will not decode.
    struct Unreadable: Error {}

    /// A portrait page is compared at `PageMatch.grayHeight` and a landscape one only by its shape, so nothing is
    /// lost by decoding no larger than this.
    private nonisolated static let longEdge = 512

    private nonisolated static func fetchAndMatch(_ job: PageMatchJob) async throws -> PageMeasurement {
        let a = try await gray(job.a)
        let b = try await gray(job.b)
        return PageMatcher.measure(a, b)
    }

    private nonisolated static func gray(_ source: PageMatchJob.PageSource) async throws -> PageGray {
        if let held = source.decoded(), let gray = PageGray(held) { return gray }
        // A provider that reads a file does not notice that it was stopped.
        try Task.checkCancellation()
        let data = try await source.provider.smallPageData(at: source.pageIndex)
        guard let image = PageImageDecoder.decodeCGImage(from: data, maxPixelSize: longEdge),
              let gray = PageGray(image)
        else { throw Unreadable() }
        return gray
    }
}
