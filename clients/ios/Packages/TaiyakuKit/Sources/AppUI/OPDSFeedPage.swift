import CoreModels
import Foundation
import Observation
import OPDSClient

/// The list of one series, as far as it is loaded.
struct OPDSSeriesList: Sendable {
    let series: OPDSSeriesContext
    /// Can have books that name another series.
    let books: [OPDSPublication]
    let nextPage: URL?
    /// The addresses of the pages that `books` are from, in the form in which `OPDSNavigationLinkFilter` compares them.
    var addressesRead: Set<String> = []

    /// The series that the list gives `book`.
    func seriesID(of book: OPDSPublication, sourceID: String) -> String {
        OPDSAdapter.seriesID(
            sourceID: sourceID, publication: book, contextID: series.id, contextTitle: series.title
        )
    }

    /// The series that the books go into which the list has in one series with `book`. `savedSeriesID` is the one in which
    /// the library has `book`, or gets it. A book that is saved by itself has that from its own entry, where the others do
    /// not belong, so they go into the series of the list.
    ///
    /// Nil when the list is of another series than the one that the library has `book` in, which has the title
    /// `savedTitle`: neither their IDs nor their titles agree. The others would be filed under a series that is not theirs,
    /// and nothing ever corrects that in a live source. The ID alone does not tell, because a server can give a series
    /// another one in its lists than in its books.
    func sharedSeriesID(
        with book: OPDSPublication, savedIn savedSeriesID: String, titled savedTitle: String?, sourceID: String
    ) -> String? {
        let listedSeriesID = seriesID(of: book, sourceID: sourceID)
        func isOfASeries(_ id: String) -> Bool { id.hasPrefix("\(sourceID):series:") }
        guard isOfASeries(savedSeriesID), savedSeriesID != listedSeriesID else {
            return isOfASeries(listedSeriesID) ? listedSeriesID : savedSeriesID
        }
        let listedTitle = Self.key(book.series?.name) ?? Self.key(series.title)
        return listedTitle == Self.key(savedTitle) ? savedSeriesID : nil
    }

    /// Whether `book` names this series, or none. The link to the list can have an ID that the book does not give, so the
    /// title counts too.
    func isOfSameSeries(as book: OPDSPublication) -> Bool {
        guard let named = book.series, let name = Self.key(named.name) else { return true }
        return name == Self.key(series.title) || Self.key(named.identifier).map { $0 == Self.key(series.id) } ?? false
    }

    /// What titles and IDs are compared by. Nil for one that says nothing.
    private static func key(_ text: String?) -> String? {
        text.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// One list of a server as it is browsed: what is shown of it, and when the server is asked.
///
/// It belongs to the address that the source had when the page was made. Once the source has another or is deleted, the
/// page asks and takes nothing more, because the stored sign-in is not for the addresses that it knows.
@MainActor
@Observable
final class OPDSFeedPage {
    @ObservationIgnored private let sourceAtFirst: Source
    @ObservationIgnored private let environment: AppEnvironment
    /// The list that the page was made for. A tab puts another in its place.
    @ObservationIgnored private let url: URL
    @ObservationIgnored private let series: OPDSSeriesContext?
    @ObservationIgnored private let ancestorURLs: Set<String>
    @ObservationIgnored let isRoot: Bool

    private(set) var feed: OPDSFeed?
    private(set) var version: OPDSVersion?
    /// The sections that the first list of a root names. Empty for any other page.
    private(set) var tabs: [OPDSLink] = []
    private(set) var activeURL: URL
    private(set) var isLoading = false
    var isLoadingMore: Bool { furtherPageOnItsWay != nil }
    /// Why there is no feed to show.
    private(set) var loadError: (any Error)?
    var errorMessage: String? { loadError?.localizedDescription }
    /// Why the last reload has left the feed as it was. A failed `reloadIfOld` is not noted here, because nobody has asked
    /// for it.
    @ObservationIgnored private(set) var reloadError: (any Error)?
    /// What is said above the feed that is shown.
    private(set) var statusMessage: String?
    private(set) var nextPageURL: URL?
    /// Counts the loads that a person knows of, by which covers are asked for again.
    private(set) var loadGeneration: UInt64 = 0
    /// Whether `statusMessage` tells of a load that failed, which is no longer true once the list has come.
    @ObservationIgnored private var statusIsOfAFailure = false
    /// When the first page of the list that is shown came.
    @ObservationIgnored private var answerDate: Date?

    private var loadedURL: URL?
    private var furtherNavigation: [OPDSLink] = []
    private var furtherGroups: [OPDSGroup] = []
    private var furtherPublications: [OPDSPublication] = []
    private var furtherPageURLs: [URL] = []
    /// The request for a further page of the list that is shown. One whose list was replaced since is no longer here.
    private var furtherPageOnItsWay: UUID?
    /// Counts the loads that have begun, so that an answer to an earlier one is known.
    @ObservationIgnored private var lastLoad: UInt64 = 0
    /// The last load that has begun, until it ends.
    @ObservationIgnored private var loadUnderWay: LoadUnderWay?

    private struct LoadUnderWay {
        /// Its number in `lastLoad`.
        let number: UInt64
        let url: URL
        let revision: Int?
        let keepsList: Bool
        /// Whether nobody has asked for it, so that nothing may show that it goes on or has failed.
        var isSilent: Bool
        /// Whether a further page was asked for since it began.
        var isBehindFurtherPage = false
        let task: Task<Void, Never>
    }

    /// `series` is the one whose books `url` lists, if it lists those of one. `ancestorURLs` are the lists that led here,
    /// which are not offered again.
    init(
        environment: AppEnvironment, source: Source, url: URL, series: OPDSSeriesContext? = nil,
        ancestorURLs: Set<String> = [], isRoot: Bool
    ) {
        self.environment = environment
        sourceAtFirst = source
        self.url = url
        self.series = series
        self.ancestorURLs = ancestorURLs
        self.isRoot = isRoot
        activeURL = url
    }

    /// Whether the source is gone, or no longer at the address that the page was made with. Another name or sign-in
    /// leaves the page as it is.
    var isStale: Bool { sourceNow == nil }

    /// The source with its present name and sign-in, or that of a stale page as it was.
    var source: Source { sourceNow ?? sourceAtFirst }

    private var sourceNow: Source? {
        guard let source = environment.source(id: sourceAtFirst.id), source.baseURL == sourceAtFirst.baseURL else {
            return nil
        }
        return source
    }

    // MARK: - What is shown

    /// The lists to choose from. One that is a tab or has led here is not among them.
    var navigation: [OPDSLink] {
        navigableLinks(from: (feed?.navigation ?? []) + furtherNavigation)
    }

    var groups: [OPDSGroup] {
        (feed?.groups ?? []) + furtherGroups
    }

    var publications: [OPDSPublication] {
        (feed?.publications ?? []) + furtherPublications
    }

    /// Whether nothing is there to choose, also before anything is loaded.
    var isEmpty: Bool {
        navigation.isEmpty && publications.isEmpty
            && !groups.contains { !navigation(of: $0).isEmpty || !$0.publications.isEmpty }
    }

    /// Whether what is shown of the page has a header at its top. Every list and book stands below one. What is said
    /// above them, or in their place, does not.
    var beginsWithHeader: Bool { statusMessage == nil && !isEmpty }

    enum ListState: Equatable {
        case waiting
        case failed(String)
        /// The server's answer has nothing to choose.
        case empty
        case list
    }

    /// What there is of the server's list.
    var contents: ListState {
        guard feed != nil else { return errorMessage.map(ListState.failed) ?? .waiting }
        return isEmpty ? .empty : .list
    }

    func navigation(of group: OPDSGroup) -> [OPDSLink] {
        navigableLinks(from: group.navigation)
    }

    func isActive(_ tab: OPDSLink) -> Bool {
        OPDSRootSectionTabs.isActiveTab(tab, activeFeedURL: activeURL, feedSelfURL: selfURL)
    }

    /// The series of the books on the page. A tab puts another list in the place of the one that `series` is for.
    var seriesOfBooks: OPDSSeriesContext? {
        guard let loadedURL, Self.isSame(loadedURL, url) else { return nil }
        return series
    }

    /// The list of that series, which a book is opened from.
    var seriesList: OPDSSeriesList? {
        seriesOfBooks.map {
            OPDSSeriesList(
                series: $0, books: publications + groups.flatMap(\.publications), nextPage: nextPageURL,
                addressesRead: Set(
                    ([loadedURL].compactMap { $0 } + furtherPageURLs).map(OPDSNavigationLinkFilter.normalizedURLString)
                )
            )
        }
    }

    /// Whether the page is about one series, also before its books are loaded.
    var isOfSeries: Bool { series != nil && Self.isSame(activeURL, url) }

    /// The `ancestorURLs` of a list that is opened from this one.
    var ancestorURLsOfNextList: Set<String> {
        OPDSNavigationLinkFilter.nextAncestorURLs(
            from: urlsNotOffered, currentFeedURL: activeURL, feedSelfURL: selfURL
        )
    }

    private var selfURL: URL? {
        feed?.links.first { $0.hasRel("self") }?.href
    }

    private var urlsNotOffered: Set<String> {
        tabs.count >= 2 ? ancestorURLs.union(OPDSRootSectionTabs.normalizedURLSet(for: tabs)) : ancestorURLs
    }

    private func navigableLinks(from links: [OPDSLink]) -> [OPDSLink] {
        OPDSNavigationLinkFilter.navigableLinks(
            from: links, currentFeedURL: activeURL, feedSelfURL: selfURL, ancestorURLs: urlsNotOffered
        )
    }

    private static func isSame(_ one: URL, _ other: URL) -> Bool {
        OPDSNavigationLinkFilter.normalizedURLString(one) == OPDSNavigationLinkFilter.normalizedURLString(other)
    }

    /// Says something above the feed, in the place of what was said there before.
    func show(status: String) {
        statusMessage = status
        statusIsOfAFailure = false
    }

    private func show(failure: String) {
        statusMessage = failure
        statusIsOfAFailure = true
    }

    // MARK: - Asking the server

    /// Loads the list of the active tab, unless it is there already. The load goes on when the caller is cancelled, and
    /// a second call waits for it: Library makes its page anew when the search field comes or goes, and for a moment the
    /// one that goes and the one that stays both ask for the same list.
    func loadIfNeeded() async {
        guard OPDSRootSectionTabs.shouldLoadFeed(
            hasLoadedFeed: feed != nil, loadedFeedURL: loadedURL, activeFeedURL: activeURL
        ) else {
            return
        }
        // What is there now is the list of another tab. A reload keeps it until its answer, and also when it fails.
        let keepsListOfAnotherTab = loadUnderWay?.keepsList == true && feed != nil
        let earlier = keepsListOfAnotherTab ? nil : loadToJoin
        await (earlier ?? beginLoad(keepingList: false))?.value
    }

    /// Loads the list of a page that nobody else has yet, and ends the request when the caller is cancelled.
    func loadForCallerAlone() async {
        guard let load = beginLoad(keepingList: false) else { return }
        await withTaskCancellationHandler {
            await load.value
        } onCancel: {
            load.cancel()
        }
    }

    /// Asks for the list again, and keeps what is shown until the answer is there. Goes on when the caller is cancelled,
    /// and a second call for the same list waits for the first.
    func reload() async {
        let earlier = loadUnderWay?.keepsList == true ? loadToJoin : nil
        if earlier != nil, loadUnderWay?.isSilent == true {
            // Whoever pulls gets an answer, also if it is that the load has failed.
            loadUnderWay?.isSilent = false
            showThatALoadBegins()
        }
        await (earlier ?? beginLoad(keepingList: true))?.value
    }

    /// Asks for the list again, and keeps what is shown, if its answer is older than the cooldown of refreshes. Nothing
    /// shows that it goes on, and a failure is not told, because nobody has asked for it. Goes on when the caller is
    /// cancelled.
    ///
    /// Not with further pages, because the list would shrink under the person who reads on in it.
    func reloadIfOld(now: Date = Date()) async {
        guard loadedURL == activeURL, loadUnderWay == nil, furtherPageURLs.isEmpty, !isLoadingMore,
              !environment.isCoolingDown(at: now, since: answerDate)
        else { return }
        await beginLoad(keepingList: true, isSilent: true)?.value
    }

    /// The load under way for the active list. Not one from before an edit of the source, because that can fail for a
    /// sign-in that is no longer the source's.
    private var loadToJoin: Task<Void, Never>? {
        guard let loadUnderWay, loadUnderWay.url == activeURL,
              loadUnderWay.revision == environment.sourceRevision(for: source.id)
        else { return nil }
        return loadUnderWay.task
    }

    /// Only makes the tab the active one. `loadIfNeeded` then loads its list.
    func choose(tab: OPDSLink) {
        guard !isActive(tab) else { return }
        activeURL = tab.href
    }

    private func beginLoad(keepingList: Bool, isSilent: Bool = false) -> Task<Void, Never>? {
        guard !isStale else { return nil }
        lastLoad &+= 1
        let (target, number) = (activeURL, lastLoad)
        // Any edit drops what is known of the server, and only an answer to a later request may bring it back.
        let revision = environment.sourceRevision(for: source.id)
        if !isSilent { showThatALoadBegins() }
        if !keepingList {
            feed = nil
            loadedURL = nil
            dropFurtherPages()
            nextPageURL = nil
            statusMessage = nil
        }
        let task = Task {
            await load(target, number: number, revision: revision)
            if loadUnderWay?.number == number { loadUnderWay = nil }
        }
        loadUnderWay = LoadUnderWay(
            number: number, url: target, revision: revision, keepsList: keepingList, isSilent: isSilent, task: task
        )
        return task
    }

    private func showThatALoadBegins() {
        loadGeneration &+= 1
        isLoading = true
        loadError = nil
        reloadError = nil
    }

    private func load(_ target: URL, number: UInt64, revision: Int?) async {
        defer {
            if number == lastLoad, target == activeURL, isLoading { isLoading = false }
        }

        do {
            let (version, loaded) = try await fetch(target)
            guard takesAnswer(for: target), number == lastLoad else { return }
            let isSilent = loadUnderWay?.isSilent == true
            // The list would shrink, as in `reloadIfOld`.
            if isSilent, loadUnderWay?.isBehindFurtherPage == true { return }
            self.version = version
            feed = loaded
            loadedURL = target
            answerDate = Date()
            dropFurtherPages()
            nextPageURL = loaded.nextURL
            reloadError = nil
            // Anything else that is said there still holds, and can be news.
            if !isSilent || statusIsOfAFailure { statusMessage = nil }
            if isRoot, tabs.isEmpty {
                tabs = OPDSRootSectionTabs.buildTabs(rootFeedURL: url, rootFeed: loaded)
            }
            if isRoot, source.browsesLive, let address = source.baseURL, Self.isSame(target, address),
               environment.sourceRevision(for: source.id) == revision
            {
                environment.noteFirstFeed(loaded, version: version, ofSourceID: source.id)
            }
        } catch {
            guard takesAnswer(for: target), number == lastLoad else { return }
            if feed == nil {
                // Also one that the system has ended, or the page would wait with nothing under way.
                loadError = error
            } else if loadUnderWay?.isSilent != true, !AppEnvironment.isCancellationError(error) {
                reloadError = error
                show(failure: "Refresh failed: \(error.localizedDescription)")
            }
        }
    }

    /// Adds the next page, unless one is on its way. A reload that is under way does not hold it up, but the answer to
    /// the reload takes its place, unless nobody has asked for the reload.
    func loadMore() async {
        guard let nextPageURL, furtherPageOnItsWay == nil, !isStale else { return }
        let target = activeURL
        let id = UUID()
        furtherPageOnItsWay = id
        loadUnderWay?.isBehindFurtherPage = true
        defer {
            if furtherPageOnItsWay == id { furtherPageOnItsWay = nil }
        }

        do {
            let (_, loaded) = try await fetch(nextPageURL)
            guard takesAnswer(for: target), furtherPageOnItsWay == id else { return }
            furtherNavigation.append(contentsOf: loaded.navigation)
            furtherGroups.append(contentsOf: loaded.groups)
            furtherPublications.append(contentsOf: loaded.publications)
            furtherPageURLs.append(nextPageURL)
            self.nextPageURL = loaded.nextURL
        } catch {
            guard takesAnswer(for: target), furtherPageOnItsWay == id, !AppEnvironment.isCancellationError(error)
            else { return }
            show(failure: "Failed to load next page: \(error.localizedDescription)")
        }
    }

    /// Throws `CancellationError` on a stale page. That is asked here, because a load begins a turn before its request,
    /// and nothing may wait between the two lines below: the address could get a sign-in that is not for it.
    private func fetch(_ url: URL) async throws -> (version: OPDSVersion, feed: OPDSFeed) {
        guard !isStale else { throw CancellationError() }
        return try await environment.makeOPDSAdapter().detectAndFetchFeed(
            url: url, authHeader: environment.authHeader(for: source)
        )
    }

    private func takesAnswer(for target: URL) -> Bool {
        !Task.isCancelled && target == activeURL && !isStale
    }

    private func dropFurtherPages() {
        furtherPageOnItsWay = nil
        furtherNavigation = []
        furtherGroups = []
        furtherPublications = []
        furtherPageURLs = []
    }
}
