import Foundation

/// Keeps work waiting while the app may not work: it is not in front, where the system soon suspends it and drops its
/// connections, and no background task runs.
@MainActor
final class ForegroundGate {
    private(set) var isOpen = true
    /// How often the gate has closed. When this changes during a request, the app can have been suspended in between,
    /// even if the gate is open again by the end.
    private(set) var departures = 0
    /// When the gate last opened: at a return, or when a background task began during an absence.
    private(set) var lastReturnDate = Date.distantPast
    /// Called after each change of `isOpen`.
    var didChange: (@MainActor () -> Void)?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var waitersForDeparture: [UUID: CheckedContinuation<Void, Never>] = [:]

    var waiterCount: Int { waiters.count }

    /// How often the gate has closed, or nil while it is closed. What began under another number has probably lost its
    /// connection since.
    var departuresInFront: Int? { isOpen ? departures : nil }

    /// Does nothing when the gate is open already.
    func open(at date: Date = Date()) {
        guard !isOpen else { return }
        isOpen = true
        lastReturnDate = date
        let waiting = waiters.values
        waiters = [:]
        waiting.forEach { $0.resume() }
        didChange?()
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        departures += 1
        endWaitsForDeparture()
        didChange?()
    }

    /// For when the app leaves and the gate stays open, because a background task runs.
    func endWaitsForDeparture() {
        let waiting = waitersForDeparture.values
        waitersForDeparture = [:]
        waiting.forEach { $0.resume() }
    }

    /// Returns once the gate is open, with how often it has closed. Throws when the task is cancelled.
    func wait() async throws -> Int {
        try Task.checkCancellation()
        // The gate can close again before a waiter gets its turn.
        while !isOpen {
            await waitForChange()
            try Task.checkCancellation()
        }
        return departures
    }

    /// Returns when the work has ended, the app leaves or the limit has passed, whichever comes first, and at once
    /// while the gate is closed. The work goes on in any case, and so does the wait when its own task is cancelled.
    func waitUntilDeparture(orEndOf work: Task<Void, Never>, atMost limit: Duration? = nil) async {
        guard isOpen else { return }
        let id = UUID()
        // A task of its own, because a sleep in the caller's would end at once when that is cancelled. It gets its
        // first turn only when this one waits, so it finds the waiter also when the limit is zero.
        let timer = limit.map { limit in
            Task {
                guard (try? await Task.sleep(for: limit)) != nil else { return }
                waitersForDeparture.removeValue(forKey: id)?.resume()
            }
        }
        await withCheckedContinuation { continuation in
            waitersForDeparture[id] = continuation
            Task {
                await work.value
                waitersForDeparture.removeValue(forKey: id)?.resume()
            }
        }
        timer?.cancel()
    }

    /// Returns when the gate opens or the task is cancelled.
    private func waitForChange() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in
                waiters.removeValue(forKey: id)?.resume()
            }
        }
    }
}
