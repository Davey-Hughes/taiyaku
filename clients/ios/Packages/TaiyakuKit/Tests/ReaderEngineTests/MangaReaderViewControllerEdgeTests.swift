import Foundation
import Testing
@testable import ReaderEngine

@Suite(.timeLimit(.minutes(1)))
struct MangaReaderViewControllerEdgeTests {
    private func load() -> Task<Void, Never> {
        Task { try? await Task.sleep(for: .seconds(60)) }
    }

    @Test func onlyTheLoadsOfPagesThatAreGoneAreCancelled() {
        let loads = (0..<4).map { _ in load() }
        var tracker = CellLoadTaskTracker<Int>()
        for (page, task) in loads.enumerated() {
            tracker.register(for: page, token: UUID(), task: task)
        }

        tracker.cancel(for: 0)
        #expect(loads.map(\.isCancelled) == [true, false, false, false])
        tracker.cancelAll { $0 >= 2 }
        #expect(loads.map(\.isCancelled) == [true, false, true, true])
        #expect((0..<4).map { tracker.activeToken(for: $0) != nil } == [false, true, false, false])

        tracker.cancelAll()
        #expect(loads.map(\.isCancelled) == [true, true, true, true])
    }
}
