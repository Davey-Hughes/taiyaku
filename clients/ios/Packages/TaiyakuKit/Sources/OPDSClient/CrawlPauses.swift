import CoreModels
import Foundation

/// The pauses that servers have asked a crawl for.
struct CrawlPauses {
    /// What a crawl stores it stores at its end, so it cannot wait for a server without limit.
    private let maxInAll: Duration
    private var waited: Duration = .zero
    private var ends: [WebOrigin?: ContinuousClock.Instant] = [:]

    init(maxInAll: TimeInterval) {
        self.maxInAll = .seconds(maxInAll)
    }

    /// When the server may be asked again, if it has asked for a pause.
    func end(for server: WebOrigin?) -> ContinuousClock.Instant? {
        ends[server]
    }

    /// Returns `false`, and adds nothing, when the crawl would then wait too long in all. Lists that wait
    /// for the same server wait together, so their pauses count once.
    mutating func add(_ seconds: TimeInterval, for server: WebOrigin?, at now: ContinuousClock.Instant) -> Bool {
        let end = now + .seconds(seconds)
        let added = end - max(now, ends[server] ?? now)
        guard added > .zero else { return true }
        guard waited + added <= maxInAll else { return false }
        waited += added
        ends[server] = end
        return true
    }
}
