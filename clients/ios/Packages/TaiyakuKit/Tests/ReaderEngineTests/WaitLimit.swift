import Foundation
import TestSupport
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

/// The end of `task`, as `TestSupport` waits for it. `FakeStore` lets a read that it holds back go on after ten
/// seconds, so a limit as long as that would pass a flip that waits for the store.
func outcome<Value: Sendable, Failure: Error>(
    of task: Task<Value, Failure>,
    _ what: String,
    at location: SourceLocation = #_sourceLocation
) async throws -> Result<Value, Failure> {
    try await TestSupport.outcome(of: task, what, within: .seconds(8), at: location)
}
