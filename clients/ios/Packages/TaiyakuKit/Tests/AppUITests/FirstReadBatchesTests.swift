import Foundation
import Testing
@testable import AppUI
import CoreModels
import OPDSClient

/// When the batches of a first read are saved and shown, and what ends them.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct FirstReadBatchesTests {
    @Test("The first batch goes one second after the first series, with all that is there by then")
    func firstBatch() async throws {
        let library = BatchLibrary()
        library.add("a")
        try await library.waits([.seconds(1)])
        library.add("b", "c")
        #expect(library.saved == [])
        library.wait.end()
        try await library.shows([["a", "b", "c"]])
        #expect(library.saved == [["a", "b", "c"]])
        #expect(!library.batches.hasUnshownSeries)
    }

    @Test("The next batch goes five seconds after the last was shown")
    func nextBatch() async throws {
        let library = BatchLibrary()
        try await library.showFirstBatch("a")
        try await library.waits([.seconds(1), .seconds(5)])
        library.add("b", "c")
        #expect(library.saved == [["a"]])
        library.wait.end()
        try await library.shows([["a"], ["b", "c"]])
        try await library.waits([.seconds(1), .seconds(5), .seconds(5)])
    }

    @Test("A series that comes when the wait is over is saved at once")
    func seriesAfterTheWait() async throws {
        let library = BatchLibrary()
        try await library.showFirstBatch("a")
        try await library.waits([.seconds(1), .seconds(5)])
        library.wait.end()
        try await eventually("The wait does not end") { !library.batches.isRunning }
        library.add("b")
        try await library.shows([["a"], ["b"]])
        #expect(library.waitsAtSaves == [1, 2])
    }

    @Test("After a slow reload the next batch waits ten times as long as that took")
    func slowReload() async throws {
        let library = BatchLibrary()
        library.reload = .milliseconds(800)
        try await library.showFirstBatch("a")
        try await library.waits([.seconds(1), .seconds(8)])
    }

    @Test("While a book is open batches are saved, and shown together when it closes")
    func openBook() async throws {
        let library = BatchLibrary()
        library.isBookOpen = true
        library.add("a")
        try await library.waits([.seconds(1)])
        library.wait.end()
        try await library.waits([.seconds(1), .seconds(5)])
        library.add("b")
        library.wait.end()
        try await library.waits([.seconds(1), .seconds(5), .seconds(5)])
        #expect(library.saved == [["a"], ["b"]])
        #expect(library.shown == [])
        #expect(library.batches.hasUnshownSeries)

        library.isBookOpen = false
        library.reload = .seconds(2)
        library.reloadLibrary()
        #expect(library.shown == [["a"], ["b"]])
        #expect(!library.batches.hasUnshownSeries)
        // The next batch reloads Library again, so its wait counts from here.
        library.add("c")
        try await library.waits([.seconds(1), .seconds(5), .seconds(5), .seconds(20)])
        #expect(library.saved.count == 2)
        library.wait.end()
        try await library.shows([["a"], ["b"], ["c"]])
        #expect(library.reloadCount == 2)
    }

    @Test("A reload that shows nothing new does not put the next batch off")
    func reloadWithoutABatch() async throws {
        let library = BatchLibrary()
        try await library.showFirstBatch("a")
        try await library.waits([.seconds(1), .seconds(5)])
        library.reload = .seconds(2)
        library.reloadLibrary()
        library.add("b")
        library.wait.end()
        try await library.shows([["a"], ["b"]])
        #expect(library.waitsAtSaves == [1, 2])
    }

    @Test("A batch whose save goes on while Library is reloaded is shown after it")
    func reloadDuringASave() async throws {
        let library = BatchLibrary()
        library.isBookOpen = true
        let save = library.holdSaves()
        library.add("a")
        try await library.waits([.seconds(1)])
        library.wait.end()
        try await eventually("Nothing is saved") { save.isReached }
        library.isBookOpen = false
        // Nobody has to reload Library for a batch that is not saved yet.
        #expect(!library.batches.hasUnshownSeries)
        library.reloadLibrary()
        save.open()
        try await library.shows([["a"]])
        #expect(library.reloadCount == 2)
        #expect(!library.batches.hasUnshownSeries)
    }

    @Test("A save that fails ends the batches")
    func failedSave() async throws {
        let library = BatchLibrary()
        library.failure = CocoaError(.fileWriteOutOfSpace)
        library.add("a")
        try await library.waits([.seconds(1)])
        library.wait.end()
        try await eventually("The batches do not end") { library.batches.hasEnded }
        library.failure = nil
        library.add("b")
        await library.batches.end()
        #expect(library.saveCount == 1)
        #expect(library.reloadCount == 0)
        // It can have stored a part.
        #expect(library.batches.hasUnshownSeries)
        #expect(library.wait.asked == [.seconds(1)])
    }

    @Test("The end waits for a save under way, and leaves what is not saved")
    func endDuringASave() async throws {
        let library = BatchLibrary()
        let save = library.holdSaves()
        library.add("a")
        try await library.waits([.seconds(1)])
        library.wait.end()
        try await eventually("Nothing is saved") { save.isReached }
        library.add("b")
        let end = RefreshUnderWay { await library.batches.end() }
        try await eventually("The batches do not end") { library.batches.hasEnded }
        library.add("c")
        // The end has had its turn on the main actor by now, and would be over if it did not wait.
        for _ in 0..<100 { await Task.yield() }
        #expect(end.result == nil)
        save.open()
        try await end.end().get()
        #expect(library.saved == [["a"]])
        #expect(library.wasCancelledAtSaves == [false])
        #expect(library.wait.asked == [.seconds(1)])
        #expect(library.batches.hasUnshownSeries)
    }

    @Test("The end does not wait for the time of the next batch", arguments: [false, true])
    func endDuringAWait(hasSaved: Bool) async throws {
        let library = BatchLibrary()
        if hasSaved { try await library.showFirstBatch("a") }
        library.add("b")
        try await library.waits(hasSaved ? [.seconds(1), .seconds(5)] : [.seconds(1)])
        try await RefreshUnderWay { await library.batches.end() }.end().get()
        library.wait.end()
        library.add("c")
        await library.batches.end()
        #expect(library.saved == (hasSaved ? [["a"]] : []))
    }

    @Test("A read that is cancelled cancels the save under way, and drops what still comes")
    func cancelledRead() async throws {
        let library = BatchLibrary()
        let save = library.holdSaves()
        let read = Task {
            try await FirstReadBatches.read(with: library.batches) { _ in
                library.add("a")
                try await Task.sleep(for: .seconds(60))
            }
        }
        try await library.waits([.seconds(1)])
        library.wait.end()
        try await eventually("Nothing is saved") { save.isReached }
        read.cancel()
        library.add("b")
        save.open()
        let result = try await RefreshUnderWay { try await read.value }.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(library.wasCancelledAtSaves == [true])
        #expect(library.saveCount == 1)
        #expect(library.reloadCount == 0)
    }

    @Test("When a read returns or fails its batches have ended", arguments: [false, true])
    func endOfARead(fails: Bool) async throws {
        let library = BatchLibrary()
        let read = RefreshUnderWay {
            try await FirstReadBatches.read(with: library.batches) { _ in
                library.add("a")
                if fails { throw CocoaError(.fileReadUnknown) }
            }
        }
        let result = try await read.end()
        if fails {
            #expect(throws: CocoaError.self) { try result.get() }
        } else {
            try result.get()
        }
        #expect(library.batches.hasEnded)
        #expect(library.saveCount == 0)
    }

    @Test("A read whose crawl returns or fails during a save ends after it", arguments: [false, true])
    func endOfACrawlDuringASave(fails: Bool) async throws {
        let library = BatchLibrary()
        let save = library.holdSaves()
        var savedAtTheEnd: [[String]]?
        let read = RefreshUnderWay {
            // What follows the read in the app is the final save.
            defer { savedAtTheEnd = library.saved }
            try await FirstReadBatches.read(with: library.batches) { _ in
                library.add("a")
                try await library.waits([.seconds(1)])
                library.wait.end()
                try await eventually("Nothing is saved") { save.isReached }
                if fails { throw CocoaError(.fileReadUnknown) }
            }
        }
        try await eventually("The batches do not end") { library.batches.hasEnded }
        // The read has had its turn on the main actor by now, and would be over if it did not wait.
        for _ in 0..<100 { await Task.yield() }
        #expect(read.result == nil)
        save.open()
        _ = try await read.end()
        #expect(savedAtTheEnd == [["a"]])
        #expect(library.wasCancelledAtSaves == [false])
    }
}

/// Batches whose saves and reloads a test sees, and whose waits it ends.
@MainActor
private final class BatchLibrary {
    /// Holds each save back until it is opened.
    @MainActor
    final class SaveGate {
        private(set) var isReached = false
        private var isOpen = false

        func open() { isOpen = true }

        func pass() async {
            isReached = true
            while !isOpen { await Self.pause() }
        }

        /// Not `Task.sleep` alone, which returns at once in a task that is cancelled.
        private static func pause() async {
            await Task { try? await Task.sleep(for: .milliseconds(1)) }.value
        }
    }

    let wait = HeldWaits()
    var isBookOpen = false
    var reload: Duration = .milliseconds(100)
    var failure: (any Error)?
    private(set) var saved: [[String]] = []
    private(set) var shown: [[String]] = []
    private(set) var saveCount = 0
    private(set) var reloadCount = 0
    /// How many waits had begun at each save.
    private(set) var waitsAtSaves: [Int] = []
    private(set) var wasCancelledAtSaves: [Bool] = []
    private var saveGate: SaveGate?

    private(set) lazy var batches = FirstReadBatches(
        sleep: wait.sleep,
        save: { [unowned self] in try await save($0) },
        show: { [unowned self] in show() }
    )

    func add(_ titles: String...) {
        for title in titles {
            let series = Series(id: title, sourceID: "source", title: title)
            batches.add(OPDSFinishedSeries(series: series, volumes: [], libraries: []))
        }
    }

    func holdSaves() -> SaveGate {
        let gate = SaveGate()
        saveGate = gate
        return gate
    }

    func showFirstBatch(_ title: String) async throws {
        add(title)
        try await waits([.seconds(1)])
        wait.end()
        try await shows([[title]])
    }

    /// Returns once the batches have asked for these waits.
    func waits(_ expected: [Duration], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("The batches do not wait", sourceLocation: sourceLocation) {
            wait.asked.count >= expected.count
        }
        #expect(wait.asked == expected, sourceLocation: sourceLocation)
    }

    func shows(_ expected: [[String]], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("The batch is not shown", sourceLocation: sourceLocation) { shown.count >= expected.count }
        #expect(shown == expected, sourceLocation: sourceLocation)
    }

    private func save(_ batch: [OPDSFinishedSeries]) async throws {
        saveCount += 1
        waitsAtSaves.append(wait.asked.count)
        await saveGate?.pass()
        wasCancelledAtSaves.append(Task.isCancelled)
        try Task.checkCancellation()
        if let failure { throw failure }
        saved.append(batch.map(\.series.title))
    }

    func reloadLibrary() {
        reloadCount += 1
        shown = saved
        batches.libraryDidReload(in: reload)
    }

    private func show() -> Duration? {
        guard !isBookOpen else { return nil }
        reloadLibrary()
        return reload
    }
}

/// Waits that a test ends, in place of real ones.
final class HeldWaits: Sendable {
    private let state = AppUITestBox((asked: [Duration](), ended: 0))

    /// All that were asked for, those that were cancelled included.
    var asked: [Duration] { state.get().asked }

    @Sendable func sleep(for duration: Duration) async throws {
        let begun = AppUITestBox(0)
        state.modify {
            $0.asked.append(duration)
            begun.set($0.asked.count)
        }
        let number = begun.get()
        while state.get().ended < number { try await Task.sleep(for: .milliseconds(1)) }
    }

    /// Ends the waits that have begun.
    func end() {
        state.modify { $0.ended = $0.asked.count }
    }
}
