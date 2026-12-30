import os
import Testing

/// The end of `task`, for which a test waits only so long. Waiting for its value goes on for as long as the task
/// does, whatever happens to the one waiting. A task that hangs would hold up the whole run, and nothing would say
/// what was waited for.
///
/// The limit goes by the clock. A busy Mac can take many times as long as an idle one, but the minute that a suite has
/// must not run out first. A test whose stub lets a held answer go by itself needs a limit shorter than the stub's.
public func outcome<Value: Sendable, Failure: Error>(
    of task: Task<Value, Failure>,
    _ what: String,
    within limit: Duration = .seconds(20),
    at location: SourceLocation = #_sourceLocation
) async throws -> Result<Value, Failure> {
    let outcome = OSAllocatedUnfairLock<Result<Value, Failure>?>(initialState: nil)
    Task {
        let result = await task.result
        outcome.withLock { $0 = result }
    }
    let deadline = ContinuousClock.now + limit
    while true {
        if let result = outcome.withLock({ $0 }) { return result }
        try #require(ContinuousClock.now < deadline, "Waited in vain until \(what)", sourceLocation: location)
        try await Task.sleep(for: .milliseconds(5))
    }
}
