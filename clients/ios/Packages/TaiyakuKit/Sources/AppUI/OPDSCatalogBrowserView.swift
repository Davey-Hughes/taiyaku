import CoreModels
import Foundation
import Observation
import OPDSClient

/// Filters OPDS navigation links to prevent self-pointing loops (e.g. Komga's "Recommended")
/// and deduplicates repeated hrefs within the same feed section.
public enum OPDSNavigationLinkFilter: Sendable {
    public static func normalizedURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil

        var path = components.path
        if path.isEmpty {
            path = "/"
        } else {
            while path.count > 1 && path.hasSuffix("/") {
                path.removeLast()
            }
        }
        components.path = path
        return components.string ?? url.absoluteString
    }

    public static func nextAncestorURLs(
        from ancestorURLs: Set<String>,
        currentFeedURL: URL,
        feedSelfURL: URL?
    ) -> Set<String> {
        var next = ancestorURLs
        next.insert(normalizedURLString(currentFeedURL))
        if let feedSelfURL {
            next.insert(normalizedURLString(feedSelfURL))
        }
        return next
    }

    public static func isSelfLink(
        _ link: OPDSLink,
        currentFeedURL: URL,
        feedSelfURL: URL?,
        ancestorURLs: Set<String> = []
    ) -> Bool {
        if link.hasRel("self") {
            return true
        }
        let normalizedHref = normalizedURLString(link.href)
        if normalizedHref == normalizedURLString(currentFeedURL) {
            return true
        }
        if let feedSelfURL, normalizedHref == normalizedURLString(feedSelfURL) {
            return true
        }
        if ancestorURLs.contains(normalizedHref) {
            return true
        }
        return false
    }

    public static func navigableLinks(
        from links: [OPDSLink],
        currentFeedURL: URL,
        feedSelfURL: URL?,
        ancestorURLs: Set<String> = []
    ) -> [OPDSLink] {
        var seen: Set<String> = []
        var result: [OPDSLink] = []
        for link in links {
            guard !isSelfLink(
                link,
                currentFeedURL: currentFeedURL,
                feedSelfURL: feedSelfURL,
                ancestorURLs: ancestorURLs
            ) else {
                continue
            }
            let key = normalizedURLString(link.href)
            guard seen.insert(key).inserted else {
                continue
            }
            result.append(link)
        }
        return result
    }
}

/// Builds and tracks top-level OPDS section switcher tabs (e.g. Komga's Recommended / Browse)
/// so switching between main headings replaces the active feed in place instead of nesting.
public enum OPDSRootSectionTabs: Sendable {
    public static func buildTabs(rootFeedURL: URL, rootFeed: OPDSFeed) -> [OPDSLink] {
        guard !rootFeed.navigation.isEmpty else {
            return []
        }

        var seen: Set<String> = []
        var tabs: [OPDSLink] = []
        for link in rootFeed.navigation {
            let key = OPDSNavigationLinkFilter.normalizedURLString(link.href)
            guard seen.insert(key).inserted else {
                continue
            }
            tabs.append(link)
        }

        let normalizedRoot = OPDSNavigationLinkFilter.normalizedURLString(rootFeedURL)
        let normalizedSelf = rootFeed.links
            .first(where: { $0.hasRel("self") })
            .map { OPDSNavigationLinkFilter.normalizedURLString($0.href) }

        let hasRootTab = seen.contains(normalizedRoot)
            || (normalizedSelf.map { seen.contains($0) } ?? false)
        let rootHasContent = !rootFeed.groups.isEmpty || !rootFeed.publications.isEmpty

        if !hasRootTab && !rootHasContent {
            return []
        }

        if !hasRootTab && rootHasContent {
            let title = rootFeed.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let rootTab = OPDSLink(
                href: rootFeedURL,
                title: title.isEmpty ? "Catalog" : title,
                rels: ["start"]
            )
            tabs.insert(rootTab, at: 0)
        }

        return tabs
    }

    public static func isActiveTab(
        _ tab: OPDSLink,
        activeFeedURL: URL,
        feedSelfURL: URL?
    ) -> Bool {
        let normalizedTab = OPDSNavigationLinkFilter.normalizedURLString(tab.href)
        if normalizedTab == OPDSNavigationLinkFilter.normalizedURLString(activeFeedURL) {
            return true
        }
        if let feedSelfURL, normalizedTab == OPDSNavigationLinkFilter.normalizedURLString(feedSelfURL) {
            return true
        }
        return false
    }

    public static func normalizedURLSet(for tabs: [OPDSLink]) -> Set<String> {
        Set(tabs.map { OPDSNavigationLinkFilter.normalizedURLString($0.href) })
    }

    public static func shouldLoadFeed(
        hasLoadedFeed: Bool,
        loadedFeedURL: URL?,
        activeFeedURL: URL
    ) -> Bool {
        guard hasLoadedFeed, let loadedFeedURL else { return true }
        return OPDSNavigationLinkFilter.normalizedURLString(loadedFeedURL)
            != OPDSNavigationLinkFilter.normalizedURLString(activeFeedURL)
    }
}

/// The series that a list of books belongs to, for those that do not name one.
struct OPDSSeriesContext: Sendable, Hashable {
    let id: String?
    let title: String
    let coverURL: URL?
}

extension OPDSSeriesContext {
    /// The series that `link` leads to. Nil when it leads to another list, or when it has no title, because a refresh
    /// then takes it for no series either.
    init?(link: OPDSLink) {
        guard link.leadsToOneSeries,
              let title = link.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty
        else {
            return nil
        }
        self.init(id: link.identifier, title: title, coverURL: link.coverURL)
    }
}

/// Pure-Swift capability checks for OPDS publication Read and Download row buttons.
public enum OPDSPublicationActions: Sendable {
    public static func canOpenForReading(_ publication: OPDSPublication) -> Bool {
        if publication.mediaKind == .epub {
            if publication.primaryAcquisitionLink != nil {
                return true
            }
            return publication.links.contains { link in
                if let media = link.normalizedMediaType {
                    return media == "application/epub+zip" || media == "application/epub"
                }
                return link.href.pathExtension.lowercased() == "epub"
            }
        }
        return !publication.readingOrder.isEmpty
            || publication.pseStreamLink != nil
            || publication.manifestLink != nil
    }

    public static func canDownload(_ publication: OPDSPublication) -> Bool {
        guard publication.mediaKind == .comic || publication.mediaKind == .epub else {
            return false
        }
        return publication.primaryAcquisitionLink != nil
    }
}

/// Opens one book of a server at a time for a page that shows which one is on its way.
@MainActor
@Observable
final class PublicationOpener {
    /// What the page calls the book that is on its way.
    private(set) var openingID: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Runs `work` in the place of any other that is still under way. `onFailure` is not called for one that was
    /// cancelled.
    func open(
        _ id: String,
        _ work: @escaping @MainActor () async throws -> Void,
        onFailure: @escaping @MainActor (any Error) -> Void
    ) {
        cancel()
        openingID = id
        task = Task {
            do {
                try await work()
            } catch {
                if !Task.isCancelled, !AppEnvironment.isCancellationError(error) { onFailure(error) }
            }
            // The one that took the place of a cancelled one has set these for itself.
            guard !Task.isCancelled else { return }
            openingID = nil
            task = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        openingID = nil
    }
}

enum PinnedStrip {
    /// The space that a strip has above and below its content. Its background fades out in the lower one.
    static let margin: CGFloat = 8
    /// The space between the chips and a first row without a header above it.
    static let spaceAboveRow: CGFloat = 20

    /// The space between a strip and the list below it. `spaceBelowChips` is what the strip leaves below its chips, nil
    /// without a strip. None where no strip is above the list, and where the list begins with a header, because that
    /// brings its own space.
    static func spaceAboveList(spaceBelowChips: CGFloat?, beginsWithHeader: Bool) -> CGFloat {
        guard let spaceBelowChips, !beginsWithHeader else { return 0 }
        return max(0, spaceAboveRow - spaceBelowChips)
    }

    /// How far a strip moves down to stay below a navigation bar that a pull has stretched. `barBottom` is where the
    /// bar ends, `top` where the strip begins without this, and `stripsAbove` the height of those between the two.
    static func shift(barBottom: CGFloat, top: CGFloat, stripsAbove: CGFloat) -> CGFloat {
        max(0, barBottom + stripsAbove - top)
    }
}

#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

/// Raw OPDS 2.0 / OPDS 1.2 feed browser allowing direct drill-down into arbitrary Komga, Stump,
/// or standard OPDS hierarchies, with on-demand streaming and offline download triggers.
@MainActor
public struct OPDSCatalogBrowserView: View {
    @Environment(AppEnvironment.self) private var environment

    private let source: Source
    private let feedURL: URL
    private let initialTitle: String

    public init(source: Source, feedURL: URL, title: String? = nil) {
        self.source = source
        self.feedURL = feedURL
        self.initialTitle = title ?? source.name
    }

    public var body: some View {
        OPDSFeedView(
            page: OPDSFeedPage(environment: environment, source: source, url: feedURL, isRoot: true),
            initialTitle: initialTitle
        )
        .opensOPDSFeeds()
    }
}

/// What a page about a list of a source shows once the source has another address or is deleted.
struct LostSourceView: View {
    let title: String
    let isRemoved: Bool
    /// Whether the list was that of the books of one series.
    let isSeries: Bool

    var body: some View {
        let list = isSeries ? "This series" : "This list"
        ContentUnavailableView(
            isRemoved ? "Source Removed" : "Source Changed",
            systemImage: "server.rack",
            description: Text(
                isRemoved
                    ? "\(list) was on a source that is no longer in Sources."
                    : "\(list) was at the address that the source had before."
            )
        )
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Leads from one list of a server to another.
private struct OPDSFeedDestination: Hashable {
    /// The source as it was where the link stands, because `url` is from its address.
    let source: Source
    let url: URL
    let title: String
    let ancestorURLs: Set<String>
    let series: OPDSSeriesContext?
}

extension View {
    /// Opens the lists that are chosen in an `OPDSFeedList`, on its page and on those above it. Once in a navigation
    /// stack.
    func opensOPDSFeeds() -> some View {
        modifier(OPDSFeedOpening())
    }
}

private struct OPDSFeedOpening: ViewModifier {
    @Environment(AppEnvironment.self) private var environment

    func body(content: Content) -> some View {
        content.navigationDestination(for: OPDSFeedDestination.self) { destination in
            OPDSFeedView(
                page: OPDSFeedPage(
                    environment: environment, source: destination.source, url: destination.url,
                    series: destination.series, ancestorURLs: destination.ancestorURLs, isRoot: false
                ),
                initialTitle: destination.title
            )
        }
    }
}

/// One list of a server on a page of its own.
struct OPDSFeedView: View {
    @Environment(AppEnvironment.self) private var environment

    /// The first one that the view is given. A later one is for the same list, and has loaded nothing.
    @State private var page: OPDSFeedPage

    private let initialTitle: String

    init(page: OPDSFeedPage, initialTitle: String) {
        _page = State(initialValue: page)
        self.initialTitle = initialTitle
    }

    var body: some View {
        if page.isStale {
            LostSourceView(
                title: initialTitle, isRemoved: environment.source(id: page.source.id) == nil,
                isSeries: page.isOfSeries
            )
        } else {
            OPDSFeedList(page: page)
                .navigationTitle(page.feed?.title.isEmpty == false ? (page.feed?.title ?? initialTitle) : initialTitle)
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

extension OPDSFeedList where FirstRows == EmptyView {
    /// `search` is what found the list, if a server answered a query with it.
    init(page: OPDSFeedPage, answerOf search: LiveCatalogSearch? = nil) {
        // The first list, which stays below the answer to a search, tells the version already.
        self.init(
            page: page, contents: nil, answerOf: search, showsVersion: search == nil, hasFirstRows: false
        ) { EmptyView() }
    }
}

extension View {
    /// Keeps chips or tabs below the navigation bar, on the color of the page, so that no rows show between them. Not in
    /// a `safeAreaBar`, because the effect of that also blurs the large title, and rows can still be read through it.
    /// `spaceBelowChips` tells a list how far the chips are above the lower edge of the strip.
    func pinnedStrip(
        isShown: Bool, spaceBelowChips: CGFloat = PinnedStrip.margin, @ViewBuilder _ strip: () -> some View
    ) -> some View {
        modifier(PinnedStripModifier(isShown: isShown, spaceBelowChips: spaceBelowChips, strip: strip()))
    }
}

private struct PinnedStripModifier<Strip: View>: ViewModifier {
    let isShown: Bool
    let spaceBelowChips: CGFloat
    let strip: Strip

    @Environment(\.pageOfPinnedStrips) private var outerPage
    @Namespace private var ownPage

    func body(content: Content) -> some View {
        let page = outerPage ?? ownPage
        content
            .environment(\.spaceBelowPinnedChips, isShown ? spaceBelowChips : nil)
            .environment(\.pageOfPinnedStrips, page)
            .safeAreaInset(edge: .top, spacing: 0) {
                if isShown {
                    strip
                        .frame(maxWidth: .infinity)
                        .background { PinnedStripBackground() }
                        .modifier(StayBelowNavigationBar(page: page))
                }
            }
            .coordinateSpace(.named(ownPage))
    }
}

/// A modifier of the strip and not of its page, so that what is known of the bar goes away with the strip. One that
/// comes back would else stand where the bar ended when the last one went.
private struct StayBelowNavigationBar: ViewModifier {
    let page: Namespace.ID

    @State private var barBottom: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onNavigationBarBottomChange { barBottom = $0 }
            // Moves only what is drawn. The safe area of the list stays, and with it the list.
            .visualEffect { [barBottom, page] strip, place in
                strip.offset(y: PinnedStrip.shift(
                    barBottom: barBottom,
                    top: place.frame(in: .global).minY,
                    stripsAbove: place.frame(in: .named(page)).minY
                ))
            }
    }
}

extension EnvironmentValues {
    /// What the strip of a view further out leaves below its chips. Nil if none lies directly above the content.
    @Entry fileprivate var spaceBelowPinnedChips: CGFloat?
    /// The coordinate space of the outermost view with strips. It begins where a bar that is not stretched ends.
    @Entry fileprivate var pageOfPinnedStrips: Namespace.ID?
}

/// Covers the rows behind a strip. They fade out below its chips, inside of its edge, so that a list at its top is not
/// touched.
private struct PinnedStripBackground: View {
    @Environment(\.spaceBelowPinnedChips) private var spaceBelowChipsAbove

    var body: some View {
        let page = TaiyakuTheme.surfaceGrouped
        let fade = PinnedStrip.margin
        VStack(spacing: 0) {
            LinearGradient(colors: [page.opacity(0), page], startPoint: .top, endPoint: .bottom)
                .frame(height: fade / 2)
            page
            LinearGradient(colors: [page, page.opacity(0)], startPoint: .top, endPoint: .bottom)
                .frame(height: fade)
        }
        // Under a strip above it is whole already where that one begins to fade out, or the rows would show between the
        // two. Elsewhere it ends lower, or it would cover the lower end of a large title without a search field below
        // it.
        .padding(.top, spaceBelowChipsAbove == nil ? -fade : -2 * fade)
        .ignoresSafeArea(edges: .horizontal)
        .allowsHitTesting(false)
    }
}

/// What stands in the place of a list that could not be loaded.
struct OPDSFailureView: View {
    let title: String
    let message: String
    let tryAgain: () async -> Void

    var body: some View {
        ContentUnavailableView {
            Label {
                Text(title)
                    // It would be cut to one line at the largest text sizes.
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
        } description: {
            Text(message)
        } actions: {
            Button("Try Again") {
                Task { await tryAgain() }
            }
            .taiyakuGlassButtonStyle(prominent: true)
        }
    }
}

/// Draws a list of a server, and loads it. Another `page` needs another identity of this view.
struct OPDSFeedList<FirstRows: View>: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.spaceBelowPinnedChips) private var spaceBelowChipsAbove
    @State private var opener = PublicationOpener()
    /// Whether the list has shown the server's answer without a strip above it, after which a first row without a
    /// header can stand lower below one. A reload can bring the first tabs and take a section away in one update, which
    /// can take a list that is scrolled down to its top if its margin changes with them.
    @State private var keepsOwnMargin = false

    private let page: OPDSFeedPage
    /// What stands below `firstRows`. Nil on a page without them, where a sign of loading or a failure takes the whole
    /// page.
    private let contents: OPDSFeedPage.ListState?
    private let search: LiveCatalogSearch?
    private let isCovered: Bool
    private let showsVersion: Bool
    private let hasFirstRows: Bool
    private let firstRows: FirstRows

    /// `firstRows` stand above the server's, also when those do not come, in a section without a header.
    /// `hasFirstRows` tells whether there are any. `isCovered` tells that the list is only kept below another page.
    init(
        page: OPDSFeedPage, contents: OPDSFeedPage.ListState?, answerOf search: LiveCatalogSearch? = nil,
        isCovered: Bool = false, showsVersion: Bool = true, hasFirstRows: Bool,
        @ViewBuilder firstRows: () -> FirstRows
    ) {
        self.page = page
        self.contents = contents
        self.search = search
        self.isCovered = isCovered
        self.showsVersion = showsVersion
        self.hasFirstRows = hasFirstRows
        self.firstRows = firstRows()
    }

    private var source: Source { page.source }
    private var showsTabs: Bool { page.tabs.count >= 2 }
    /// What the strip right above the list leaves below its chips, nil without one.
    private var spaceBelowChips: CGFloat? { showsTabs ? PinnedStrip.margin : spaceBelowChipsAbove }

    var body: some View {
        Group {
            // A page without `firstRows` does not go by `page.contents`, which is waiting also before the load has
            // begun. It is an empty list for that moment, and has the indicator only from the load on.
            if contents != nil {
                feedContentList
            } else if page.isLoading && page.feed == nil {
                ProgressView("Loading OPDS feed…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
            } else if let errorMessage = page.errorMessage, page.feed == nil {
                failure(errorMessage)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
            } else {
                feedContentList
            }
        }
        .pinnedStrip(isShown: showsTabs) {
            sectionSwitcherBar
        }
        .toolbar {
            if showsVersion, let version = page.version {
                opdsVersionToolbarItem(version)
            }
        }
        .onChange(of: page.activeURL) {
            // It belongs to the list that goes.
            opener.cancel()
        }
        .onChange(of: isCovered) {
            // It would open over the search that has begun since.
            if isCovered { opener.cancel() }
        }
        .task(id: page.activeURL) {
            await page.loadIfNeeded()
        }
        .onDisappear {
            opener.cancel()
        }
    }

    private func failure(_ message: String) -> some View {
        OPDSFailureView(title: "Unable to Load Feed", message: message) { await page.loadIfNeeded() }
    }

    @ToolbarContentBuilder
    private func opdsVersionToolbarItem(_ version: OPDSVersion) -> some ToolbarContent {
        let item = ToolbarItem(placement: .topBarTrailing) {
            Text(version == .v2 ? "OPDS 2.0" : "OPDS 1.2")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize()
                .accessibilityLabel(version == .v2 ? "OPDS 2.0 feed" : "OPDS 1.2 feed")
        }
        if #available(iOS 26.0, *) {
            item.sharedBackgroundVisibility(.hidden)
        } else {
            item
        }
    }

    private var sectionSwitcherBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            TaiyakuGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(Array(page.tabs.enumerated()), id: \.offset) { _, tab in
                        let title = (tab.title?.isEmpty == false ? tab.title! : tab.href.lastPathComponent)
                        let isSelected = page.isActive(tab)
                        Button {
                            page.choose(tab: tab)
                        } label: {
                            Text(title)
                                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? Color.white : Color.primary)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .taiyakuGlassSurface(
                                    in: Capsule(),
                                    role: .regularChrome,
                                    interactive: true,
                                    tint: isSelected ? TaiyakuTheme.accent : nil
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, PinnedStrip.margin)
        }
        .scrollClipDisabled()
    }

    // MARK: - Feed Content

    private var feedContentList: some View {
        List {
            firstRows

            switch contents {
            case .waiting:
                Section {
                    ProgressView("Loading OPDS feed…")
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }
            case .failed(let message):
                Section {
                    failure(message)
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }
            case .empty, .list, nil:
                EmptyView()
            }

            if let statusMessage = page.statusMessage {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(TaiyakuTheme.accent)
                        Text(statusMessage)
                            .font(.caption)
                    }
                }
            }

            let navigation = page.navigation
            if !navigation.isEmpty {
                Section("Browse") {
                    ForEach(Array(navigation.enumerated()), id: \.offset) { _, link in
                        navigationRow(link)
                    }
                }
            }

            ForEach(Array(page.groups.enumerated()), id: \.offset) { _, group in
                let groupNavigation = page.navigation(of: group)
                if !groupNavigation.isEmpty || !group.publications.isEmpty {
                    Section {
                        ForEach(Array(groupNavigation.enumerated()), id: \.offset) { _, link in
                            navigationRow(link)
                        }
                        ForEach(Array(group.publications.enumerated()), id: \.offset) { _, pub in
                            publicationRow(pub)
                        }
                    } header: {
                        HStack {
                            Text(group.title)
                            Spacer()
                            if let count = group.numberOfItems {
                                Text("\(count)")
                                    .monospacedDigit()
                            }
                        }
                    }
                }
            }

            let publications = page.publications
            if !publications.isEmpty {
                Section("Publications") {
                    ForEach(Array(publications.enumerated()), id: \.offset) { _, pub in
                        publicationRow(pub)
                    }
                }
            }

            if page.nextPageURL != nil {
                Section {
                    Button {
                        Task { await page.loadMore() }
                    } label: {
                        HStack {
                            Spacer()
                            if page.isLoadingMore {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("Load More")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(page.isLoadingMore)
                }
            }

            if contents.map({ $0 == .empty }) ?? page.isEmpty {
                Section {
                    Text(
                        search != nil
                            ? "The server found nothing."
                            : "This OPDS feed contains no navigation links or publications."
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        // Below a strip the list has none of its own, whatever is first, but for `keepsOwnMargin`. A margin that
        // changes at the moment a section comes in above the rows on screen can take the list to its top, so the space
        // is part of the safe area.
        .contentMargins(.top, spaceBelowChips == nil || keepsOwnMargin ? nil : 0, for: .scrollContent)
        .safeAreaPadding(
            .top,
            PinnedStrip.spaceAboveList(
                spaceBelowChips: spaceBelowChips, beginsWithHeader: !hasFirstRows && page.beginsWithHeader
            )
        )
        .onChange(of: page.feed != nil && spaceBelowChips == nil, initial: true) { _, isWithoutStrip in
            if isWithoutStrip { keepsOwnMargin = true }
        }
        .refreshable {
            await environment.waitForPull(Task {
                if let search { await search.reload() } else { await page.reload() }
            })
        }
    }

    @ViewBuilder
    private func navigationRow(_ link: OPDSLink) -> some View {
        let title = (link.title?.isEmpty == false ? link.title! : link.href.lastPathComponent)
        let destination = OPDSFeedDestination(
            source: source, url: link.href, title: title, ancestorURLs: page.ancestorURLsOfNextList,
            series: OPDSSeriesContext(link: link)
        )
        NavigationLink(value: destination) {
            HStack(spacing: 12) {
                if let coverURL = link.coverURL {
                    AuthenticatedCoverImage(
                        url: coverURL,
                        authHeader: environment.authHeader(for: source),
                        sourceID: source.id,
                        title: title,
                        cornerRadius: 4,
                        refreshToken: Int(truncatingIfNeeded: page.loadGeneration)
                    )
                    .frame(width: 32)
                } else {
                    Image(systemName: "folder")
                        .font(.body)
                        .foregroundStyle(TaiyakuTheme.accent)
                        .frame(width: 28)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let count = link.numberOfItems {
                        Text("\(count) \(count == 1 ? "item" : "items")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func publicationRow(_ publication: OPDSPublication) -> some View {
        let isEPUB = publication.mediaKind == .epub
        let canRead = OPDSPublicationActions.canOpenForReading(publication)
        let canDownload = OPDSPublicationActions.canDownload(publication)

        return HStack(alignment: .top, spacing: 12) {
            AuthenticatedCoverImage(
                url: publication.coverURL,
                authHeader: environment.authHeader(for: source),
                sourceID: source.id,
                title: publication.title,
                author: publication.primaryAuthor,
                cornerRadius: 6,
                refreshToken: Int(truncatingIfNeeded: page.loadGeneration)
            )
            .frame(width: 52)

            VStack(alignment: .leading, spacing: 5) {
                Text(publication.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)

                if !publication.authors.isEmpty {
                    Text(publication.authors.joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if publication.effectivePageCount > 0 || isEPUB {
                    HStack(spacing: 8) {
                        if publication.effectivePageCount > 0 {
                            Text("\(publication.effectivePageCount) pages")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if isEPUB {
                            Text("EPUB")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(TaiyakuTheme.accent)
                                .fixedSize()
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(TaiyakuTheme.accent.opacity(0.12), in: Capsule())
                        }
                    }
                }

                if canRead || canDownload {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            publicationActionButtons(
                                publication,
                                canRead: canRead,
                                canDownload: canDownload,
                                fixedHorizontal: true
                            )
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            publicationActionButtons(
                                publication,
                                canRead: canRead,
                                canDownload: canDownload,
                                fixedHorizontal: false
                            )
                        }
                    }
                    .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func publicationActionButtons(
        _ publication: OPDSPublication,
        canRead: Bool,
        canDownload: Bool,
        fixedHorizontal: Bool
    ) -> some View {
        // Use explicit HStacks instead of Label so List row label styling does not tint
        // the icon with the accent color (invisible on borderedProminent) or add list icon gaps.
        if canRead {
            let isOpeningThis = opener.openingID == publication.id
            Button {
                guard opener.openingID == nil else { return }
                startOpeningPublication(publication)
            } label: {
                ZStack {
                    HStack(spacing: 5) {
                        Image(systemName: "book.fill")
                            .imageScale(.small)
                            .accessibilityHidden(true)
                        Text("Read")
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: fixedHorizontal, vertical: false)
                    .opacity(isOpeningThis ? 0 : 1)
                    .accessibilityHidden(isOpeningThis)

                    if isOpeningThis {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                    }
                }
                .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .allowsHitTesting(opener.openingID == nil)
            .disabled(opener.openingID != nil && !isOpeningThis)
        }

        if canDownload {
            Button {
                downloadPublication(publication)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.circle")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                    Text("Download")
                }
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: fixedHorizontal, vertical: false)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
        }
    }

    // MARK: - Actions

    private func startOpeningPublication(_ publication: OPDSPublication) {
        opener.open(publication.id) {
            try await environment.openOPDSPublication(publication, source: source, in: page.seriesOfBooks)
        } onFailure: { error in
            page.show(status: error.localizedDescription)
        }
    }

    private func downloadPublication(_ publication: OPDSPublication) {
        do {
            try environment.enqueueOPDSPublicationDownload(publication, source: source, in: page.seriesOfBooks)
            page.show(status: "Queued “\(publication.title)” for offline download.")
        } catch {
            page.show(status: error.localizedDescription)
        }
    }
}
#endif
