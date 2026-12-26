import CoreModels
import Foundation
import OPDSClient
import os
import Storage

/// Saves the series that a first read hands over, and shows them in Library while the rest is still being read.
///
/// It keeps to a pace, because a reload reads every series of the library again on the main thread.
@MainActor
final class FirstReadBatches {
    /// What the crawl's thread shares with the main actor.
    private struct Queue {
        var waiting: [OPDSFinishedSeries] = []
        /// Nil when nothing waits and the next series can be saved at once.
        var runner: Task<Void, Never>?
        var hasEnded = false
    }

    private static let log = Logger(subsystem: "dev.taiyaku", category: "FirstReadBatches")
    private static let firstWait: Duration = .seconds(1)
    private static let shortestWait: Duration = .seconds(5)

    private let sleep: @Sendable (Duration) async throws -> Void
    private let save: @MainActor ([OPDSFinishedSeries]) async throws -> Void
    private let show: @MainActor () -> Duration?
    private let queue = OSAllocatedUnfairLock(initialState: Queue())
    /// How long to wait before the next batch, until that wait is over.
    private var nextWait: Duration? = FirstReadBatches.firstWait
    private var lastReload: Duration = .zero
    private var isSaving = false
    private var isShowing = false
    /// Whether the store can have series that Library has not read, those of a save under way included.
    private var isLibraryBehind = false

    /// Whether the store can have series of these batches that Library does not show. False during a save, because its
    /// batch is shown after it.
    var hasUnshownSeries: Bool {
        isLibraryBehind && !isSaving
    }

    nonisolated var hasEnded: Bool {
        queue.withLock { $0.hasEnded }
    }

    /// Whether a series waits, or a wait goes on that the next one has to sit out.
    nonisolated var isRunning: Bool {
        queue.withLock { $0.runner != nil }
    }

    /// `save` throws when the batches have to end. `show` reloads Library, which has to call `libraryDidReload(in:)`, and
    /// returns how long that took, or nil when nothing was shown, as while a book is open or Library is scrolled down.
    init(
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        save: @escaping @MainActor ([OPDSFinishedSeries]) async throws -> Void,
        show: @escaping @MainActor () -> Duration?
    ) {
        self.sleep = sleep
        self.save = save
        self.show = show
    }

    /// Reads a catalog whose finished series go to `batches`, and ends these before it returns or throws. When the task
    /// is cancelled they end at once, also in the middle of a save. The crawl gets the `seriesFinished` to call.
    static func read<Index: Sendable>(
        with batches: FirstReadBatches?,
        _ crawl: @MainActor ((@Sendable (OPDSFinishedSeries) -> Void)?) async throws -> Index
    ) async throws -> Index {
        guard let batches else { return try await crawl(nil) }
        return try await withTaskCancellationHandler {
            do {
                let index = try await crawl { batches.add($0) }
                await batches.end()
                return index
            } catch {
                await batches.end()
                throw error
            }
        } onCancel: {
            batches.cancel()
        }
    }

    /// Returns at once, because the crawl waits for it.
    nonisolated func add(_ finished: OPDSFinishedSeries) {
        queue.withLock { queue in
            guard !queue.hasEnded else { return }
            queue.waiting.append(finished)
            if queue.runner == nil { queue.runner = makeRunner() }
        }
    }

    /// Takes in that Library was reloaded, for whatever reason, and how long that took.
    func libraryDidReload(in duration: Duration) {
        lastReload = duration
        // Reloads that show nothing of these batches must not put the next one off, or it might never come.
        guard hasUnshownSeries else { return }
        isLibraryBehind = false
        nextWait = pace
        // The runner that asked for the reload waits next anyway.
        guard !isShowing else { return }
        queue.withLock { queue in
            guard !queue.hasEnded else { return }
            // The wait begins anew, because it counts from when Library last showed a batch.
            queue.runner?.cancel()
            queue.runner = makeRunner()
        }
    }

    /// Takes no more, waits for a save under way, and returns. What is not saved yet is left to the final save.
    func end() async {
        let runner = takeNoMore()
        if !isSaving { runner?.cancel() }
        await runner?.value
    }

    /// Ends the batches without waiting. A save under way writes nothing more.
    nonisolated func cancel() {
        takeNoMore()?.cancel()
    }

    @discardableResult
    private nonisolated func takeNoMore() -> Task<Void, Never>? {
        queue.withLock { queue in
            queue.hasEnded = true
            queue.waiting = []
            return queue.runner
        }
    }

    private nonisolated func makeRunner() -> Task<Void, Never> {
        Task { @MainActor in await self.run() }
    }

    private var pace: Duration {
        max(Self.shortestWait, lastReload * 10)
    }

    /// Saves and shows one batch after the other until nothing waits.
    private func run() async {
        do {
            // A save that the end waited for is the last thing to do.
            while !hasEnded {
                if let nextWait {
                    try await sleep(nextWait)
                    // Another runner can have taken over when the wait was already done.
                    try Task.checkCancellation()
                    self.nextWait = nil
                }
                guard let batch = takeBatch() else { return }
                try await saveAndShow(batch)
            }
        } catch {
            // A runner that was replaced leaves the batches to the next one.
            guard !Task.isCancelled else { return }
            takeNoMore()
            let details = error as NSError
            Self.log.error("""
                The batches end: \(details.domain, privacy: .public) \(details.code, privacy: .public), \
                \(String(describing: error), privacy: .private)
                """)
        }
    }

    private func takeBatch() -> [OPDSFinishedSeries]? {
        queue.withLock { queue in
            guard !queue.waiting.isEmpty else {
                queue.runner = nil
                return nil
            }
            defer { queue.waiting = [] }
            return queue.waiting
        }
    }

    private func saveAndShow(_ batch: [OPDSFinishedSeries]) async throws {
        // Before the save, because one that fails can have stored some of them.
        isLibraryBehind = true
        let saving = try await timeOfSaving(batch)
        // The final save comes next, and Library is reloaded after it.
        let reload = hasEnded ? nil : showSeries()
        nextWait = pace
        let shown = reload.map { "shown in \(($0 / .seconds(1)).formatted(.number.precision(.fractionLength(2)))) s" }
        Self.log.notice("""
            Batch of \(batch.count) series: saved in \(saving / .seconds(1), format: .fixed(precision: 2)) s, \
            \(shown ?? "not shown", privacy: .public)
            """)
    }

    private func timeOfSaving(_ batch: [OPDSFinishedSeries]) async throws -> Duration {
        isSaving = true
        defer { isSaving = false }
        let start = ContinuousClock.now
        try await save(batch)
        return .now - start
    }

    private func showSeries() -> Duration? {
        isShowing = true
        defer { isShowing = false }
        return show()
    }
}

/// Saves the batches of one first read in the library.
@MainActor
final class FirstReadBatchStore {
    /// Why a batch cannot be told from what the library has. Only the whole crawl can tell which books moved.
    enum Conflict: Error {
        case volumeListedOnAnotherServer
        case volumeOnANewServer
    }

    private let catalogStore: CatalogStore
    private let sourceID: String
    private let noteAddress: @MainActor () -> Void
    /// The servers in the IDs of the volumes that the library had before the first batch.
    private var serversBefore: Set<WebOrigin>?

    /// `noteAddress` notes the address at which the books are found.
    init(catalogStore: CatalogStore, sourceID: String, noteAddress: @escaping @MainActor () -> Void) {
        self.catalogStore = catalogStore
        self.sourceID = sourceID
        self.noteAddress = noteAddress
    }

    func save(_ batch: [OPDSFinishedSeries]) async throws {
        let volumes = batch.flatMap(\.volumes)
        let servers = try await loadServersBefore()
        if !servers.isEmpty, await Self.hasVolume(among: volumes, notOn: servers, sourceID: sourceID) {
            throw Conflict.volumeOnANewServer
        }
        // The source may be gone by now, and its addresses with it.
        try Task.checkCancellation()
        // Before the books are stored, because that can end halfway, and an edit of the address can follow.
        noteAddress()
        try await catalogStore.addFirstReadBatch(
            series: batch.map(\.series),
            volumes: volumes,
            sourceID: sourceID,
            // Also those without a series yet, so that one can be chosen in Library, which has it read next. They are the
            // same for each series, because the crawl finds all of them before it reads one.
            libraries: batch.first?.sourceLibraries ?? [],
            seriesLibraryIDs: Dictionary(
                batch.map { ($0.series.id, Set($0.libraries.map(\.id))) }, uniquingKeysWith: { $0.union($1) }
            )
        )
    }

    /// Off the main actor, because it parses an address for each volume. One without a server in its ID does not count.
    private nonisolated static func hasVolume(
        among volumes: [Volume], notOn servers: Set<WebOrigin>, sourceID: String
    ) async -> Bool {
        volumes.contains { volume in
            CatalogStore.volumeServer(ofVolumeID: volume.id, sourceID: sourceID).map { !servers.contains($0) } ?? false
        }
    }

    private func loadServersBefore() async throws -> Set<WebOrigin> {
        if let serversBefore { return serversBefore }
        guard let servers = try await catalogStore.volumeIDServers(sourceID: sourceID) else {
            throw Conflict.volumeListedOnAnotherServer
        }
        serversBefore = servers
        return servers
    }
}
