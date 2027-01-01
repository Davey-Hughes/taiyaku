/// Whether the condition holds within ten seconds. Nothing tells a test when a page has been drawn, so this looks again and
/// again.
@MainActor
public func comes(_ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(10)
    while await !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}
