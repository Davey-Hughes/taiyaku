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

#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

/// Raw OPDS 2.0 / OPDS 1.2 feed browser allowing direct drill-down into arbitrary Komga, Stump,
/// or standard OPDS hierarchies, with on-demand streaming and offline download triggers.
@MainActor
public struct OPDSCatalogBrowserView: View {
    private struct FeedDestination: Hashable {
        let url: URL
        let title: String
        let ancestorURLs: Set<String>
        let series: OPDSSeriesContext?
    }

    @Environment(AppEnvironment.self) private var environment

    private let source: Source
    private let feedURL: URL
    private let initialTitle: String
    private let isRootBrowser: Bool
    private let ancestorURLs: Set<String>
    private let series: OPDSSeriesContext?

    @State private var activeFeedURL: URL
    @State private var loadedFeedURL: URL?
    @State private var rootSectionTabs: [OPDSLink] = []
    @State private var feed: OPDSFeed?
    @State private var detectedVersion: OPDSVersion?
    @State private var extraNavigation: [OPDSLink] = []
    @State private var extraGroups: [OPDSGroup] = []
    @State private var extraPublications: [OPDSPublication] = []
    @State private var nextPageURL: URL?

    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var opener = PublicationOpener()
    @State private var statusBanner: String?
    @State private var loadGeneration: UInt64 = 0
    @State private var activeRefreshTask: Task<Void, Never>?
    @State private var activeRefreshURL: URL?
    @State private var activeRefreshID: UUID?

    public init(source: Source, feedURL: URL, title: String? = nil) {
        self.init(source: source, feedURL: feedURL, title: title, series: nil)
    }

    /// `series` is the one whose books `feedURL` lists, if it lists those of one.
    init(source: Source, feedURL: URL, title: String?, series: OPDSSeriesContext?) {
        self.init(
            source: source, feedURL: feedURL, title: title, isRootBrowser: true, ancestorURLs: [], series: series
        )
    }

    private init(
        source: Source,
        feedURL: URL,
        title: String?,
        isRootBrowser: Bool,
        ancestorURLs: Set<String>,
        series: OPDSSeriesContext?
    ) {
        self.source = source
        self.feedURL = feedURL
        self.initialTitle = title ?? source.name
        self.isRootBrowser = isRootBrowser
        self.ancestorURLs = ancestorURLs
        self.series = series
        _activeFeedURL = State(initialValue: feedURL)
    }

    public var body: some View {
        applyingFeedDestination(to: browserContent)
    }

    private var browserContent: some View {
        Group {
            if isLoading && feed == nil {
                ProgressView("Loading OPDS feed…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
            } else if let errorMessage, feed == nil {
                ContentUnavailableView {
                    Label("Unable to Load Feed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Try Again") {
                        Task { await loadFeed(for: activeFeedURL) }
                    }
                    .taiyakuGlassButtonStyle(prominent: true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
            } else {
                feedContentList
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if isRootBrowser && rootSectionTabs.count >= 2 {
                sectionSwitcherBar
            }
        }
        .navigationTitle(feed?.title.isEmpty == false ? (feed?.title ?? initialTitle) : initialTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let detectedVersion {
                opdsVersionToolbarItem(detectedVersion)
            }
        }
        .task(id: activeFeedURL) {
            guard OPDSRootSectionTabs.shouldLoadFeed(
                hasLoadedFeed: feed != nil,
                loadedFeedURL: loadedFeedURL,
                activeFeedURL: activeFeedURL
            ) else {
                return
            }
            await loadFeed(for: activeFeedURL)
        }
        .onDisappear {
            opener.cancel()
        }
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
                    ForEach(Array(rootSectionTabs.enumerated()), id: \.offset) { _, tab in
                        let title = (tab.title?.isEmpty == false ? tab.title! : tab.href.lastPathComponent)
                        let isSelected = OPDSRootSectionTabs.isActiveTab(
                            tab,
                            activeFeedURL: activeFeedURL,
                            feedSelfURL: feedSelfURL
                        )
                        Button {
                            guard !isSelected else { return }
                            opener.cancel()
                            activeFeedURL = tab.href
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
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func applyingFeedDestination<Content: View>(to content: Content) -> some View {
        if isRootBrowser {
            content.navigationDestination(for: FeedDestination.self) { dest in
                OPDSCatalogBrowserView(
                    source: source,
                    feedURL: dest.url,
                    title: dest.title,
                    isRootBrowser: false,
                    ancestorURLs: dest.ancestorURLs,
                    series: dest.series
                )
            }
        } else {
            content
        }
    }

    // MARK: - Feed Content

    private var feedSelfURL: URL? {
        feed?.links.first(where: { $0.hasRel("self") })?.href
    }

    /// The series of the books on the page. A section tab puts another list in the place of the one that `series` is for.
    private var seriesOfLoadedFeed: OPDSSeriesContext? {
        guard let loadedFeedURL,
              OPDSNavigationLinkFilter.normalizedURLString(loadedFeedURL)
                  == OPDSNavigationLinkFilter.normalizedURLString(feedURL)
        else {
            return nil
        }
        return series
    }

    private var effectiveAncestorURLs: Set<String> {
        if isRootBrowser && rootSectionTabs.count >= 2 {
            return ancestorURLs.union(OPDSRootSectionTabs.normalizedURLSet(for: rootSectionTabs))
        }
        return ancestorURLs
    }

    private var allNavigation: [OPDSLink] {
        OPDSNavigationLinkFilter.navigableLinks(
            from: (feed?.navigation ?? []) + extraNavigation,
            currentFeedURL: activeFeedURL,
            feedSelfURL: feedSelfURL,
            ancestorURLs: effectiveAncestorURLs
        )
    }

    private var allGroups: [OPDSGroup] {
        (feed?.groups ?? []) + extraGroups
    }

    private func navigableLinks(for group: OPDSGroup) -> [OPDSLink] {
        OPDSNavigationLinkFilter.navigableLinks(
            from: group.navigation,
            currentFeedURL: activeFeedURL,
            feedSelfURL: feedSelfURL,
            ancestorURLs: effectiveAncestorURLs
        )
    }

    private var allPublications: [OPDSPublication] {
        (feed?.publications ?? []) + extraPublications
    }

    private var hasVisibleGroupContent: Bool {
        allGroups.contains { group in
            !navigableLinks(for: group).isEmpty || !group.publications.isEmpty
        }
    }

    private var feedContentList: some View {
        List {
            if let statusBanner {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(TaiyakuTheme.accent)
                        Text(statusBanner)
                            .font(.caption)
                    }
                }
            }

            if !allNavigation.isEmpty {
                Section("Browse") {
                    ForEach(Array(allNavigation.enumerated()), id: \.offset) { _, link in
                        navigationRow(link)
                    }
                }
            }

            ForEach(Array(allGroups.enumerated()), id: \.offset) { _, group in
                let groupNavigation = navigableLinks(for: group)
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

            if !allPublications.isEmpty {
                Section("Publications") {
                    ForEach(Array(allPublications.enumerated()), id: \.offset) { _, pub in
                        publicationRow(pub)
                    }
                }
            }

            if nextPageURL != nil {
                Section {
                    Button {
                        Task { await loadNextPage() }
                    } label: {
                        HStack {
                            Spacer()
                            if isLoadingMore {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("Load More")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                    }
                    .disabled(isLoadingMore)
                }
            }

            if allNavigation.isEmpty && !hasVisibleGroupContent && allPublications.isEmpty {
                Section {
                    Text("This OPDS feed contains no navigation links or publications.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            let targetURL = activeFeedURL
            let task: Task<Void, Never>
            if let existing = activeRefreshTask, activeRefreshURL == targetURL {
                task = existing
            } else {
                let refreshID = UUID()
                let newTask = Task { @MainActor in
                    defer {
                        if activeRefreshID == refreshID {
                            activeRefreshTask = nil
                            activeRefreshURL = nil
                            activeRefreshID = nil
                        }
                    }
                    await loadFeed(for: targetURL, clearExisting: false)
                }
                activeRefreshTask = newTask
                activeRefreshURL = targetURL
                activeRefreshID = refreshID
                task = newTask
            }
            await environment.waitForPull(task)
        }
    }

    @ViewBuilder
    private func navigationRow(_ link: OPDSLink) -> some View {
        let title = (link.title?.isEmpty == false ? link.title! : link.href.lastPathComponent)
        let nextAncestors = OPDSNavigationLinkFilter.nextAncestorURLs(
            from: effectiveAncestorURLs,
            currentFeedURL: activeFeedURL,
            feedSelfURL: feedSelfURL
        )
        let destination = FeedDestination(
            url: link.href, title: title, ancestorURLs: nextAncestors, series: OPDSSeriesContext(link: link)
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
                        refreshToken: Int(truncatingIfNeeded: loadGeneration)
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
                refreshToken: Int(truncatingIfNeeded: loadGeneration)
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

    private func loadFeed(for targetURL: URL, clearExisting: Bool = true) async {
        loadGeneration &+= 1
        let generation = loadGeneration
        isLoading = true
        isLoadingMore = false
        errorMessage = nil
        if clearExisting {
            opener.cancel()
            activeRefreshTask = nil
            activeRefreshURL = nil
            activeRefreshID = nil
            feed = nil
            loadedFeedURL = nil
            extraNavigation = []
            extraGroups = []
            extraPublications = []
            nextPageURL = nil
            statusBanner = nil
        }
        defer {
            if generation == loadGeneration, targetURL == activeFeedURL {
                isLoading = false
            }
        }

        do {
            let adapter = environment.makeOPDSAdapter()
            let (version, loaded) = try await adapter.detectAndFetchFeed(
                url: targetURL,
                authHeader: environment.authHeader(for: source)
            )
            guard !Task.isCancelled, generation == loadGeneration, targetURL == activeFeedURL else { return }
            detectedVersion = version
            feed = loaded
            loadedFeedURL = targetURL
            extraNavigation = []
            extraGroups = []
            extraPublications = []
            nextPageURL = loaded.nextURL
            isLoadingMore = false
            statusBanner = nil
            if isRootBrowser && rootSectionTabs.isEmpty {
                rootSectionTabs = OPDSRootSectionTabs.buildTabs(
                    rootFeedURL: feedURL,
                    rootFeed: loaded
                )
            }
        } catch {
            guard !Task.isCancelled,
                  !AppEnvironment.isCancellationError(error),
                  generation == loadGeneration,
                  targetURL == activeFeedURL
            else { return }
            if feed != nil {
                statusBanner = "Refresh failed: \(error.localizedDescription)"
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func loadNextPage() async {
        guard let url = nextPageURL, !isLoadingMore else { return }
        let targetURL = activeFeedURL
        let generation = loadGeneration
        isLoadingMore = true
        defer {
            if generation == loadGeneration, targetURL == activeFeedURL {
                isLoadingMore = false
            }
        }

        do {
            let adapter = environment.makeOPDSAdapter()
            let (_, loaded) = try await adapter.detectAndFetchFeed(
                url: url,
                authHeader: environment.authHeader(for: source)
            )
            guard !Task.isCancelled, generation == loadGeneration, targetURL == activeFeedURL else { return }
            extraNavigation.append(contentsOf: loaded.navigation)
            extraGroups.append(contentsOf: loaded.groups)
            extraPublications.append(contentsOf: loaded.publications)
            nextPageURL = loaded.nextURL
        } catch {
            guard !Task.isCancelled,
                  !AppEnvironment.isCancellationError(error),
                  generation == loadGeneration,
                  targetURL == activeFeedURL
            else { return }
            statusBanner = "Failed to load next page: \(error.localizedDescription)"
        }
    }

    private func startOpeningPublication(_ publication: OPDSPublication) {
        opener.open(publication.id) {
            try await environment.openOPDSPublication(publication, source: source, in: seriesOfLoadedFeed)
        } onFailure: { error in
            statusBanner = error.localizedDescription
        }
    }

    private func downloadPublication(_ publication: OPDSPublication) {
        do {
            try environment.enqueueOPDSPublicationDownload(publication, source: source, in: seriesOfLoadedFeed)
            statusBanner = "Queued “\(publication.title)” for offline download."
        } catch {
            statusBanner = error.localizedDescription
        }
    }
}
#endif
