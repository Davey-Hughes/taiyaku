import CoreModels
import Foundation
import Observation

/// The search of a source that is browsed live. The server's answer is one more of its lists, shown whole.
@MainActor
@Observable
final class LiveCatalogSearch {
    @ObservationIgnored private let environment: AppEnvironment
    @ObservationIgnored private let source: Source
    @ObservationIgnored private let revision: Int?
    @ObservationIgnored private let pause: @Sendable (Duration) async throws -> Void

    /// The answer to the last query that was answered. It stands while the next is looked for.
    private(set) var results: OPDSFeedPage?
    var isSearching: Bool { searchUnderWay != nil }
    /// Why there is no answer to the last query.
    private(set) var errorMessage: String?
    /// Whether a search goes on and nothing is there to stand meanwhile.
    var isBlank: Bool { isSearching && results == nil }

    @ObservationIgnored private var answeredQuery: String?
    private var searchUnderWay: (query: String, task: Task<Void, Never>)?

    /// `pause` waits for typing to pause. A test hands in its own.
    init(
        environment: AppEnvironment, source: Source,
        pause: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.environment = environment
        self.source = source
        self.pause = pause
        revision = environment.sourceRevision(for: source.id)
    }

    enum AnswerState {
        case waiting
        case failed(String)
        case answer(OPDSFeedPage)
    }

    /// What stands in the place of the source's first list. Nil without a query, when that list itself is shown.
    func contents(for query: String) -> AnswerState? {
        if query.isEmpty { return nil }
        if let results { return .answer(results) }
        return errorMessage.map(AnswerState.failed) ?? .waiting
    }

    /// Asks the server once typing has paused, unless the answer is there already. For a task with the query as its ID.
    /// An empty query clears what was found. Another query ends the search for the one before and its request, and
    /// nothing else does: it goes on when the caller is cancelled, and a second call with the same query waits for it, as
    /// `OPDSFeedPage.loadIfNeeded` does.
    func run(_ query: String) async {
        guard !Task.isCancelled else { return }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let searchUnderWay, searchUnderWay.query == query {
            await searchUnderWay.task.value
            return
        }
        searchUnderWay?.task.cancel()
        searchUnderWay = nil
        errorMessage = nil
        guard !query.isEmpty, query != answeredQuery else {
            if query.isEmpty { show(nil, for: nil) }
            return
        }
        let task = Task {
            await search(query)
            // The one that has ended this has taken its place already.
            if !Task.isCancelled { searchUnderWay = nil }
        }
        searchUnderWay = (query, task)
        await task.value
    }

    /// Asks the server again for the answer that is shown, which stays until the new one is there.
    func reload() async {
        guard let results, let answeredQuery else { return }
        await results.reload()
        if let error = results.reloadError { forgetAddress(results.activeURL, of: answeredQuery, after: error) }
    }

    private func forgetAddress(_ url: URL, of query: String, after error: any Error) {
        environment.forgetOPDSSearch(ofSourceID: source.id, at: url, query: query, since: revision, after: error)
    }

    private func search(_ query: String) async {
        // After an edit, the page that is made for the source as it is now asks for the same words.
        func isCurrent() -> Bool {
            !Task.isCancelled && environment.sourceRevision(for: source.id) == revision
        }
        do {
            try await pause(.milliseconds(250))
            guard isCurrent() else { return }
            guard let url = try await environment.opdsSearchURL(sourceID: source.id, query: query) else {
                if isCurrent() { show(nil, for: nil) }
                return
            }
            guard isCurrent() else { return }
            let page = OPDSFeedPage(environment: environment, source: source, url: url, isRoot: false)
            await page.loadForCallerAlone()
            if let error = page.loadError {
                forgetAddress(url, of: query, after: error)
                throw error
            }
            if isCurrent(), page.feed != nil { show(page, for: query) }
        } catch {
            // One that the system has ended is a failure too, or the page would wait with nothing under way.
            guard isCurrent() else { return }
            show(nil, for: nil)
            errorMessage = error.localizedDescription
        }
    }

    private func show(_ page: OPDSFeedPage?, for query: String?) {
        results = page
        answeredQuery = query
    }
}
