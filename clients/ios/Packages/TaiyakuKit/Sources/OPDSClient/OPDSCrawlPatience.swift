import Foundation

/// How often a crawl asks its own server again for a list that got no answer, and how long it waits between.
public struct OPDSCrawlPatience: Sendable {
    public static let standard = OPDSCrawlPatience { try await Task.sleep(for: $0) }
    /// As many tries, without the pauses between them.
    public static let withoutPauses = OPDSCrawlPatience { _ in }

    /// The wait before a server is asked again that gave nothing to read the last time. A device that wakes up can need
    /// this long to find its network, and until then all requests fail at once, so that the other pauses are soon used
    /// up. A server that turned the last lists away, for example with 401 or 503, gets the same wait, because the crawl
    /// counts them with those that got no answer.
    static let waitForTheNetwork: Duration = .seconds(15)

    /// A server that has stopped answering has to be given up soon, so more patience ends here.
    private static let patientUpToUnanswered = 6

    /// Waits so long. A test can note here what a crawl waits for, and let it go on at once.
    let pause: @Sendable (Duration) async throws -> Void

    /// The pauses before each further try. Empty once `unansweredInARow` reaches six.
    ///
    /// - Parameter unansweredInARow: The lists in a row that got nothing to read from the server: no
    ///   answer, a refusal to sign in (401 or `ForeignServerRefusal`), or 429, 502, 503 or 504.
    func pauses(isNeeded: Bool, unansweredInARow: Int) -> [Duration] {
        guard unansweredInARow < Self.patientUpToUnanswered else { return [] }
        // Other lists depend on a needed one, so it is worth one more try.
        return isNeeded ? [.seconds(2), .seconds(5)] : [.seconds(1)]
    }
}
