import Foundation
import os
import Testing

/// Says what a test waited for in vain, and where.
struct TimedOut: Error, CustomStringConvertible {
    let description: String

    init(_ problem: String, at location: SourceLocation) {
        description = "\(problem) (\(location.fileName):\(location.line))"
    }
}

/// Waits until `condition` holds, and throws when it has not after five seconds or more. A test that waits
/// without a limit holds up the whole run when what it waits for is broken, and does not say what that was.
func waitUntil(
    _ what: String,
    at location: SourceLocation = #_sourceLocation,
    isolation: isolated (any Actor)? = #isolation,
    _ condition: () async -> Bool
) async throws {
    for _ in 0..<250 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw TimedOut("Waited in vain until \(what)", at: location)
}

/// The end of `task`, waited for with the same limit. Waiting for its value goes on for as long as the task
/// does, whatever happens to the one waiting.
func outcome<Value: Sendable>(
    of task: Task<Value, any Error>,
    _ what: String,
    at location: SourceLocation = #_sourceLocation
) async throws -> Result<Value, any Error> {
    let outcome = OSAllocatedUnfairLock<Result<Value, any Error>?>(initialState: nil)
    Task {
        let result = await task.result
        outcome.withLock { $0 = result }
    }
    try await waitUntil(what, at: location) { outcome.withLock { $0 != nil } }
    return try #require(outcome.withLock { $0 })
}
