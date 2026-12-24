import Foundation
import Testing
@testable import AppUI

@Suite("Waiting until the app is in front", .timeLimit(.minutes(1)))
@MainActor
struct ForegroundGateTests {
    /// Someone who waits at a gate. No test awaits the end of that, because a time limit could not end a test that
    /// a gate keeps for good.
    @MainActor
    private final class Waiter {
        private var hasStarted = false
        /// What the wait has ended with, if it has.
        private var result: Result<Int, any Error>?
        private var task: Task<Void, Never>?

        init(at gate: ForegroundGate) {
            task = Task {
                hasStarted = true
                do {
                    result = .success(try await gate.wait())
                } catch {
                    result = .failure(error)
                }
            }
        }

        var isWaiting: Bool { hasStarted && result == nil }

        var departures: Int? { try? result?.get() }

        var wasCancelled: Bool {
            guard case .failure(is CancellationError) = result else { return false }
            return true
        }

        func cancel() {
            task?.cancel()
        }
    }

    /// Work that ends when a test says so.
    @MainActor
    private final class Work {
        private(set) var hasEnded = false
        private(set) var task = Task<Void, Never> {}
        private let ending = AsyncStream<Void>.makeStream()

        init() {
            task = Task {
                for await _ in ending.stream { break }
                hasEnded = true
            }
        }

        func end() {
            ending.continuation.yield()
        }
    }

    /// Lets everything that is ready to run on the main actor do so.
    private func settle() async {
        for _ in 0..<50 {
            await Task.yield()
        }
    }

    @Test("An open gate keeps nobody")
    func openGate() async {
        let gate = ForegroundGate()
        #expect(gate.isOpen)
        let first = Waiter(at: gate)
        await settle()
        #expect(first.departures == 0)
        gate.close()
        gate.open()
        let second = Waiter(at: gate)
        await settle()
        #expect(second.departures == 1)
    }

    @Test("Everyone who waits goes on when the gate opens")
    func opening() async {
        let gate = ForegroundGate()
        gate.close()
        let waiters = [Waiter(at: gate), Waiter(at: gate), Waiter(at: gate)]
        await settle()
        #expect(waiters.allSatisfy { $0.isWaiting })
        gate.open()
        await settle()
        #expect(waiters.map(\.departures) == [1, 1, 1])
    }

    @Test("Nobody goes on when the app leaves again before they could")
    func closingAgain() async {
        let gate = ForegroundGate()
        gate.close()
        let waiter = Waiter(at: gate)
        await settle()
        gate.open()
        gate.close()
        await settle()
        #expect(waiter.isWaiting)
        gate.open()
        await settle()
        #expect(waiter.departures == 2)
    }

    @Test("Who is cancelled stops waiting, and the others stay")
    func cancellation() async {
        let gate = ForegroundGate()
        gate.close()
        let (first, cancelled, last) = (Waiter(at: gate), Waiter(at: gate), Waiter(at: gate))
        await settle()
        cancelled.cancel()
        await settle()
        #expect(cancelled.wasCancelled)
        #expect(first.isWaiting)
        #expect(last.isWaiting)
        gate.open()
        await settle()
        #expect(first.departures == 1)
        #expect(last.departures == 1)
    }

    @Test("Who is cancelled goes no further, though the gate opens at the same time")
    func cancellationAtTheOpening() async {
        let gate = ForegroundGate()
        gate.close()
        let waiter = Waiter(at: gate)
        await settle()
        waiter.cancel()
        gate.open()
        await settle()
        #expect(waiter.wasCancelled)
    }

    @Test("Who was cancelled before does not get through either", arguments: [false, true])
    func cancelledBefore(isOpen: Bool) async {
        let gate = ForegroundGate()
        if !isOpen { gate.close() }
        // It gets its first turn only when this test waits.
        let waiter = Waiter(at: gate)
        waiter.cancel()
        await settle()
        #expect(waiter.wasCancelled)
    }

    @Test(
        "Who waits for work goes on when the app leaves, and the work does so too",
        arguments: [false, true], [nil, .seconds(60)] as [Duration?]
    )
    func departureDuringWork(isCancelled: Bool, limit: Duration?) async throws {
        let gate = ForegroundGate()
        let work = Work()
        var hasGoneOn = false
        let wait = Task {
            await gate.waitUntilDeparture(orEndOf: work.task, atMost: limit)
            hasGoneOn = true
        }
        await settle()
        // SwiftUI cancels the task of a pull as soon as its refresh begins. The pull stays all the same.
        if isCancelled { wait.cancel() }
        await settle()
        #expect(!hasGoneOn)
        gate.close()
        await settle()
        #expect(hasGoneOn)
        #expect(!work.hasEnded)
        #expect(!work.task.isCancelled)
        work.end()
        try await eventually("The work does not end") { work.hasEnded }
    }

    @Test("Who waits for work goes on when it ends")
    func endOfWork() async throws {
        let gate = ForegroundGate()
        let work = Work()
        var hasGoneOn = false
        Task {
            await gate.waitUntilDeparture(orEndOf: work.task)
            hasGoneOn = true
        }
        await settle()
        #expect(!hasGoneOn)
        work.end()
        try await eventually("The wait does not end with the work") { hasGoneOn }
        // Nobody is left to wake a second time.
        gate.close()
    }

    @Test(
        "Who waits for work goes on at the limit, and the work does so too",
        arguments: [false, true], [.zero, .milliseconds(20)] as [Duration]
    )
    func limit(isCancelled: Bool, limit: Duration) async throws {
        let gate = ForegroundGate()
        let work = Work()
        var hasGoneOn = false
        let wait = Task {
            await gate.waitUntilDeparture(orEndOf: work.task, atMost: limit)
            hasGoneOn = true
        }
        if isCancelled { wait.cancel() }
        try await eventually("The wait does not end at its limit") { hasGoneOn }
        #expect(!work.hasEnded)
        #expect(!work.task.isCancelled)
        // Nobody is left to wake a second time.
        gate.close()
        work.end()
        try await eventually("The work does not end") { work.hasEnded }
        await settle()
    }

    @Test("Who goes on before the limit leaves nothing behind that waits for it", arguments: [false, true])
    func endBeforeTheLimit(appLeaves: Bool) async throws {
        let work = Work()
        var hasGoneOn = false
        weak var remaining: ForegroundGate?
        do {
            let gate = ForegroundGate()
            remaining = gate
            Task {
                await gate.waitUntilDeparture(orEndOf: work.task, atMost: .seconds(60))
                hasGoneOn = true
            }
            await settle()
            #expect(!hasGoneOn)
            if appLeaves {
                gate.close()
                try await eventually("The wait does not end when the app leaves") { hasGoneOn }
            }
        }
        work.end()
        try await eventually("The wait does not end with the work") { hasGoneOn }
        // What still waits for the limit would keep the gate.
        try await eventually("Something waits for the limit") { remaining == nil }
    }

    @Test("Who would wait for work while the app is away does not wait")
    func workWhileAway() async {
        let gate = ForegroundGate()
        gate.close()
        let work = Work()
        var hasGoneOn = false
        Task {
            await gate.waitUntilDeparture(orEndOf: work.task)
            hasGoneOn = true
        }
        await settle()
        #expect(hasGoneOn)
        work.end()
    }

    @Test("Each time that the app leaves counts once, and each change is told once")
    func changes() {
        let gate = ForegroundGate()
        var told: [(isOpen: Bool, departures: Int)] = []
        gate.didChange = { told.append((gate.isOpen, gate.departures)) }
        gate.open()
        #expect(gate.departures == 0)
        gate.close()
        gate.close()
        #expect(gate.departures == 1)
        gate.open()
        gate.open()
        gate.close()
        #expect(gate.departures == 2)
        #expect(told.map(\.isOpen) == [false, true, false])
        #expect(told.map(\.departures) == [1, 1, 2])
    }

    @Test("Only a return from an absence counts as one")
    func returnDate() {
        let gate = ForegroundGate()
        let dates = [1000.0, 2000, 3000].map(Date.init(timeIntervalSince1970:))
        gate.open(at: dates[0])
        #expect(gate.lastReturnDate == .distantPast)
        gate.close()
        gate.open(at: dates[1])
        gate.open(at: dates[2])
        #expect(gate.lastReturnDate == dates[1])
    }

    @Test("What begins while the app is away begins under no number")
    func departuresInFront() {
        let gate = ForegroundGate()
        #expect(gate.departuresInFront == 0)
        gate.close()
        #expect(gate.departuresInFront == nil)
        gate.open()
        #expect(gate.departuresInFront == 1)
    }
}
