import CoreModels
import Foundation
import Storage

/// Media-type filter chips displayed in `LibraryView` when the library holds both comics and books.
public enum LibraryMediaFilter: String, CaseIterable, Sendable, Hashable, Identifiable {
    case all
    case manga
    case books

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All"
        case .manga: return "Comics & Manga"
        case .books: return "Books"
        }
    }

    public var systemImage: String {
        switch self {
        case .all: return "books.vertical"
        case .manga: return "magazine"
        case .books: return "text.book.closed"
        }
    }

    public var headingTitle: String {
        switch self {
        case .all: return "All Series"
        case .manga: return "Comics & Manga"
        case .books: return "Books"
        }
    }
}

/// Pure-Swift classification helpers determining comic vs EPUB membership for series and volumes.
public enum LibraryMediaClassifier: Sendable {
    public static func mediaKinds(for volumes: [Volume]) -> Set<MediaKind> {
        var kinds: Set<MediaKind> = []
        for volume in volumes {
            if volume.editions.isEmpty {
                kinds.insert(volume.mediaKind)
            } else {
                for edition in volume.editions {
                    kinds.insert(edition.mediaKind)
                }
            }
        }
        return kinds
    }

    public static func loadMediaKindsBySeriesID(
        for series: [Series],
        catalogStore: CatalogStore
    ) -> [String: Set<MediaKind>] {
        guard !series.isEmpty else { return [:] }
        let allKinds = (try? catalogStore.fetchMediaKindsBySeriesID()) ?? [:]
        var result: [String: Set<MediaKind>] = [:]
        result.reserveCapacity(series.count)
        for item in series {
            result[item.id] = allKinds[item.id] ?? []
        }
        return result
    }

    public static func hasBothMediaKinds(
        for series: [Series],
        mediaKindsBySeriesID: [String: Set<MediaKind>]
    ) -> Bool {
        var union: Set<MediaKind> = []
        for item in series {
            if let kinds = mediaKindsBySeriesID[item.id] {
                union.formUnion(kinds)
            }
            if union.contains(.comic) && union.contains(.epub) {
                return true
            }
        }
        return false
    }

    /// Returns `true` only when every item in `series` has hydrated media-kind metadata
    /// and the scope contains both `.comic` and `.epub` items.
    public static func shouldShowMediaFilterChips(
        for series: [Series],
        mediaKindsBySeriesID: [String: Set<MediaKind>]
    ) -> Bool {
        guard !series.isEmpty else { return false }
        for item in series {
            guard let kinds = mediaKindsBySeriesID[item.id], !kinds.isEmpty else {
                return false
            }
        }
        return hasBothMediaKinds(for: series, mediaKindsBySeriesID: mediaKindsBySeriesID)
    }

    public static func matches(_ filter: LibraryMediaFilter, kinds: Set<MediaKind>) -> Bool {
        switch filter {
        case .all: return true
        case .manga: return kinds.contains(.comic)
        case .books: return kinds.contains(.epub)
        }
    }

    public static func effectiveMediaKind(for volume: Volume) -> MediaKind {
        if volume.mediaKind == .epub {
            return .epub
        }
        if let progress = volume.progress {
            if let edition = volume.editions.first(where: { $0.key == progress.editionKey }) {
                return edition.mediaKind
            }
            if progress.bookLocator != nil {
                return .epub
            }
        }
        if !volume.editions.contains(where: { $0.mediaKind == .comic })
            && volume.editions.contains(where: { $0.mediaKind == .epub })
        {
            return .epub
        }
        return volume.mediaKind
    }

    public static func matches(_ filter: LibraryMediaFilter, volume: Volume) -> Bool {
        switch filter {
        case .all: return true
        case .manga: return effectiveMediaKind(for: volume) == .comic
        case .books: return effectiveMediaKind(for: volume) == .epub
        }
    }

    public static func isBookVolume(_ volume: Volume, editions: [Edition]) -> Bool {
        volume.mediaKind == .epub
            || (!editions.isEmpty && editions.allSatisfy { $0.mediaKind == .epub })
    }

    public static func isBookProgress(
        volume: Volume,
        progress: ReadingProgress,
        editions: [Edition]
    ) -> Bool {
        if let matching = editions.first(where: { $0.key == progress.editionKey }) {
            return matching.mediaKind == .epub
        }
        if progress.bookLocator != nil {
            return true
        }
        return isBookVolume(volume, editions: editions)
    }
}

/// Shared progress fraction and caption formatters for comics and EPUBs across library and detail views.
public enum VolumeProgressFormatter: Sendable {
    /// The server's place, for a volume the server calls part-read and the device holds no position for. A position
    /// of the device's own always wins: its figures are the ones this app's reader shows.
    private static func serverPlace(for volume: Volume) -> ServerPlace? {
        volume.progress == nil && volume.serverReadState == .inProgress ? volume.serverPlace : nil
    }

    public static func progressFraction(for progress: ReadingProgress, isBook: Bool) -> Double {
        if progress.isCompleted {
            return 1.0
        }
        if isBook {
            if let bookProgress = progress.bookLocator?.bookProgress, bookProgress.isFinite {
                return min(max(bookProgress, 0.0), 1.0)
            }
            if progress.totalPages > 1 {
                return min(max(Double(max(0, progress.pageIndex)) / Double(progress.totalPages - 1), 0.0), 1.0)
            }
            if progress.totalPages == 1 {
                return progress.pageIndex > 0 ? 1.0 : 0.0
            }
            return 0.0
        }
        guard progress.totalPages > 0 else { return 0.0 }
        return min(max(Double(progress.pageIndex + 1) / Double(progress.totalPages), 0.0), 1.0)
    }

    public static func bookProgressPercentText(for progress: ReadingProgress) -> String? {
        bookProgressPercent(for: progress).map { "\($0)%" }
    }

    private static func bookProgressPercent(for progress: ReadingProgress) -> Int? {
        if progress.isCompleted {
            return 100
        }
        if let bookProgress = progress.bookLocator?.bookProgress, bookProgress.isFinite {
            return Int((min(max(bookProgress, 0.0), 1.0) * 100.0).rounded())
        }
        if progress.totalPages > 0 {
            return Int((progressFraction(for: progress, isBook: true) * 100.0).rounded())
        }
        return progress.pageIndex == 0 ? 0 : nil
    }

    /// How far along its cover's foot a volume's line reaches, or nil for a cover without one. Only a part-read
    /// volume carries a line, and only where the figure is known: unread and finished covers stay clean, and a line
    /// drawn for an unknown place would say the volume was just begun.
    public static func lineFraction(for volume: Volume, editions: [Edition]) -> Double? {
        guard volume.isInProgress else { return nil }
        guard let progress = volume.progress else {
            return serverPlace(for: volume).map { min(max(Double($0.percent) / 100.0, 0.0), 1.0) }
        }
        let isBook = LibraryMediaClassifier.isBookProgress(volume: volume, progress: progress, editions: editions)
        let isKnown = isBook ? bookProgressPercent(for: progress) != nil : progress.totalPages > 0
        return isKnown ? progressFraction(for: progress, isBook: isBook) : nil
    }

    /// The words both clients share for a reader's place (`docs/contracts/browse-terminology.json`):
    /// a book's percent, a comic's page, or "Up next" for a volume with no place of its own.
    public static func placeWords(page: Int?, percent: Int?, isBook: Bool, upNext: Bool) -> String? {
        if isBook, let percent {
            return "\(percent)%"
        }
        if !isBook, let page {
            return "page \(page)"
        }
        return upNext ? "Up next" : nil
    }

    /// A Continue card's caption: the volume, then the place words.
    public static func continueCaption(volume: Double?, end: Double?, words: String?) -> String {
        let volumeText = volume.map { TaiyakuFormatters.volumeNumberText($0, end: end) }
        return [volumeText, words].compactMap { $0 }.joined(separator: " · ")
    }

    private static func placeWords(for progress: ReadingProgress, isBook: Bool) -> String? {
        placeWords(
            page: progress.pageIndex + 1,
            percent: bookProgressPercent(for: progress),
            isBook: isBook,
            upNext: false
        )
    }

    /// The words for the server's place. The place is in the edition the server opens, stored as the default one, so
    /// that edition's kind decides: a volume with both kinds is stored as a comic, and its book's block number would
    /// read as a page.
    private static func serverPlaceWords(for volume: Volume, editions: [Edition]) -> String? {
        guard let place = serverPlace(for: volume) else { return nil }
        let isBook = editions.first(where: \.isDefault).map { $0.mediaKind == .epub }
            ?? LibraryMediaClassifier.isBookVolume(volume, editions: editions)
        return placeWords(page: place.page, percent: place.percent, isBook: isBook, upNext: false)
    }

    private static func continuePlaceWords(for volume: Volume) -> String? {
        guard let progress = volume.progress else {
            // A volume that is part-read or finished elsewhere, without a place to name, is not the next one.
            return serverPlaceWords(for: volume, editions: volume.editions)
                ?? placeWords(page: nil, percent: nil, isBook: false, upNext: !volume.isInProgress && !volume.isFinished)
        }
        let isBook = LibraryMediaClassifier.isBookProgress(volume: volume, progress: progress, editions: volume.editions)
        return placeWords(for: progress, isBook: isBook)
    }

    /// What a Continue card's one line may say, the whole caption first: the card shows the first that fits. The
    /// volume gives way to the place, as on the web, so that neither number is cut in the middle. An import's volume
    /// is not named: the app numbers imports in the order they came. Empty when there is nothing to say.
    public static func continueCaptions(for volume: Volume, sourceKind: SourceKind?, showPlace: Bool) -> [String] {
        let words = showPlace ? continuePlaceWords(for: volume) : nil
        let number = sourceKind == .local ? nil : volume.volumeNumber
        let whole = continueCaption(volume: number, end: volume.volumeEnd, words: words)
        guard let words, whole != words else {
            return whole.isEmpty ? [] : [whole]
        }
        return [whole, words]
    }

    /// Without `showProgress` the row says nothing about reading: a comic gives its page count.
    public static func seriesVolumeSubtitle(for volume: Volume, editions: [Edition], showProgress: Bool) -> String? {
        if showProgress, volume.isFinished {
            return "Completed"
        }
        if showProgress, let progress = volume.progress {
            let isBook = LibraryMediaClassifier.isBookProgress(volume: volume, progress: progress, editions: editions)
            return placeWords(for: progress, isBook: isBook)
        }
        if showProgress, let words = serverPlaceWords(for: volume, editions: editions) {
            return words
        }
        if !LibraryMediaClassifier.isBookVolume(volume, editions: editions),
           let pages = editions.first(where: \.isDefault)?.pageCount ?? editions.first?.pageCount,
           pages > 0
        {
            return "\(pages) pages"
        }
        return nil
    }
}

/// Pure selection helpers for unread volumes and next-to-read volume across series views.
public enum SeriesVolumeSelector: Sendable {
    public static func unreadVolumes(in volumes: [Volume]) -> [Volume] {
        volumes.filter { !$0.isFinished }
    }

    public static func nextReadableVolume(in volumes: [Volume]) -> Volume? {
        if let inProgress = volumes.first(where: { $0.isInProgress }) {
            return inProgress
        }
        return unreadVolumes(in: volumes).first ?? volumes.first
    }
}

/// Canonical browse labels shared between Taiyaku web and iOS (`docs/contracts/browse-terminology.json`).
public enum BrowseLabelFormatter: Sendable {
    public static let sidebarHeading = "Libraries"

    public static func tileSubtitle(for series: Series, showReadCount: Bool) -> String? {
        switch series.itemKind {
        case .book:
            return series.editionCount > 1 ? "\(series.editionCount) editions" : "Book"
        case .series:
            guard series.volumeCount > 0 else { return nil }
            let volumes = series.volumeCount == 1 ? "1 volume" : "\(series.volumeCount) volumes"
            let read = series.volumeCount - series.unreadCount
            return showReadCount && read > 0 ? "\(volumes) · \(read) read" : volumes
        }
    }

    public static func gridCountSummary(for items: [Series]) -> String {
        gridCountSummary(ofKinds: items.map(\.itemKind))
    }

    static func gridCountSummary(ofKinds kinds: [CatalogItemKind]) -> String {
        guard !kinds.isEmpty else { return "" }
        if kinds.allSatisfy({ $0 == .book }) {
            return kinds.count == 1 ? "1 book" : "\(kinds.count) books"
        }
        if kinds.allSatisfy({ $0 == .series }) {
            return "\(kinds.count) series"
        }
        return kinds.count == 1 ? "1 item" : "\(kinds.count) items"
    }

    public static func seriesDetailVolumeCountText(
        loadedCount: Int,
        fallbackCount: Int,
        isLoading: Bool
    ) -> String? {
        let resolved = (loadedCount == 0 && isLoading) ? fallbackCount : loadedCount
        guard resolved > 0 else { return nil }
        return resolved == 1 ? "1 volume" : "\(resolved) volumes"
    }
}

/// Pure empty-state model separating active search/status/media filters from an empty library or source.
public enum LibraryEmptyState: Equatable, Sendable {
    case searchNoMatches(query: String)
    case searchUnavailable(query: String)
    case searchNeedsRefresh
    case statusFilterNoMatches
    case mediaFilterNoMatches
    case emptyScope(isAllLibraries: Bool, canRefresh: Bool, isGroup: Bool = false)
    case readingSources(names: [String])
    /// Nothing is saved, and every server is browsed live. The source is there when it is the only one.
    case onlyLiveSources(Source?)

    public static func resolve(
        searchText: String,
        activeScope: LibraryScope,
        showMediaFilterChips: Bool,
        selectedMediaFilter: LibraryMediaFilter,
        selectedStatusFilter: LibraryStatusFilter = .all,
        canRefreshScope: Bool
    ) -> LibraryEmptyState {
        if !searchText.isEmpty {
            return .searchNoMatches(query: searchText)
        }
        if selectedStatusFilter != .all {
            return .statusFilterNoMatches
        }
        let hasActiveMediaFilter = showMediaFilterChips && selectedMediaFilter != .all
        if hasActiveMediaFilter {
            return .mediaFilterNoMatches
        }
        let isGroup = if case .taiyakuGroup = activeScope { true } else { false }
        return .emptyScope(isAllLibraries: activeScope == .all, canRefresh: canRefreshScope, isGroup: isGroup)
    }

    /// The state to show while the sources with these names are being read. A search or a filter that finds nothing stays,
    /// because the person can change that here.
    public func whileReading(_ names: [String]) -> LibraryEmptyState {
        guard case .emptyScope = self, !names.isEmpty else { return self }
        return .readingSources(names: names)
    }

    /// What VoiceOver says when this state takes the place of `previous`: the title when the screen starts or stops
    /// saying that sources are being read.
    func announcement(after previous: LibraryEmptyState) -> String? {
        isReading == previous.isReading ? nil : title
    }

    private var isReading: Bool {
        if case .readingSources = self { true } else { false }
    }

    public var showsClearFiltersAction: Bool {
        switch self {
        case .statusFilterNoMatches, .mediaFilterNoMatches:
            return true
        case .searchNoMatches, .searchUnavailable, .searchNeedsRefresh, .emptyScope, .readingSources, .onlyLiveSources:
            return false
        }
    }

    public var title: String {
        switch self {
        case .searchNoMatches, .mediaFilterNoMatches:
            return "No Matching Items"
        case .statusFilterNoMatches:
            return "No matching titles"
        case .searchUnavailable:
            return "No Available Matches"
        case .searchNeedsRefresh:
            return "Matches Need a Refresh"
        case .emptyScope, .onlyLiveSources:
            return "No Items Yet"
        case .readingSources(let names):
            return "Reading \(ListFormatter.localizedString(byJoining: names.map { "“\($0)”" }))"
        }
    }

    public var systemImage: String {
        switch self {
        case .searchNoMatches, .searchUnavailable, .searchNeedsRefresh, .mediaFilterNoMatches:
            return "magnifyingglass"
        case .statusFilterNoMatches:
            return "line.3.horizontal.decrease.circle"
        case .emptyScope, .readingSources, .onlyLiveSources:
            return "book.closed"
        }
    }

    /// It is `nil` while sources are being read, because their lines stand in its place.
    public var message: String? { message(searchingGroup: nil) }

    /// `group` is the one searched, where nothing else says so.
    func message(searchingGroup group: String?) -> String? {
        let place = group.map { " in the group “\($0)”" } ?? ""
        switch self {
        case .searchNoMatches(let query):
            return "No items\(place) match “\(query)”."
        case .searchUnavailable(let query):
            return "No available items\(place) match “\(query)”."
        case .searchNeedsRefresh:
            return "The server found matches\(place) that aren’t in the app’s library yet."
        case .statusFilterNoMatches:
            return "No titles match the selected filters."
        case .mediaFilterNoMatches:
            return "No items match the selected filters."
        case .emptyScope(let isAllLibraries, let canRefresh, let isGroup):
            if isAllLibraries {
                return "Pull down to refresh your sources or import local CBZ & EPUB volumes."
            }
            let message = "This \(isGroup ? "group" : "library") has no readable items yet."
            return canRefresh ? "\(message) Pull down to refresh." : message
        case .readingSources:
            return nil
        case .onlyLiveSources:
            return "Books you read or download from a source that is browsed live appear here."
        }
    }
}

/// Pure state model for the Library toolbar's universal Sort & Filter menu.
public struct LibraryBrowseControlsState: Sendable, Equatable {
    public let scope: LibraryScope
    public let storedSortOrder: LibrarySortOrder
    public let selectedStatusFilter: LibraryStatusFilter
    public let isSearching: Bool
    public let isSelecting: Bool

    public init(
        scope: LibraryScope,
        storedSortOrder: LibrarySortOrder,
        selectedStatusFilter: LibraryStatusFilter,
        isSearching: Bool,
        isSelecting: Bool = false
    ) {
        self.scope = scope
        self.storedSortOrder = storedSortOrder
        self.selectedStatusFilter = selectedStatusFilter
        self.isSearching = isSearching
        self.isSelecting = isSelecting
    }

    public var availableSortOptions: [LibrarySortOrder] {
        switch scope {
        case .taiyakuLibrary, .taiyakuGroup:
            return [.default, .titleAscending, .titleDescending, .recentlyUpdated, .mostUnread]
        case .opdsLibrary, .source, .all:
            return [.titleAscending, .titleDescending, .recentlyUpdated, .mostUnread]
        }
    }

    public var effectiveSortOrder: LibrarySortOrder {
        switch scope {
        case .taiyakuLibrary, .taiyakuGroup:
            return storedSortOrder
        case .opdsLibrary, .source, .all:
            return storedSortOrder == .default ? .titleAscending : storedSortOrder
        }
    }

    public func nextSortOrder(
        selecting option: LibrarySortOrder,
        current: LibrarySortOrder
    ) -> LibrarySortOrder {
        effectiveSortOrder == option ? current : option
    }

    public var showsSortAndFilterMenu: Bool {
        !isSearching && !isSelecting
    }

    public var hasActiveStatusFilter: Bool {
        selectedStatusFilter != .all
    }

    public var toolbarIconSystemImage: String {
        hasActiveStatusFilter
            ? "line.3.horizontal.decrease.circle.fill"
            : "line.3.horizontal.decrease.circle"
    }
}

extension AppEnvironment {
    /// Whether a refresh of this page of Library reads anything.
    func canRefresh(_ scope: LibraryScope) -> Bool {
        refreshableSources.contains { scope == .all || $0.id == scope.sourceID }
    }

    /// Whether this page of Library has the button for a refresh. It is left out where live sources are the reason that
    /// there is nothing to refresh, because it could never be used there.
    func hasRefreshButton(_ scope: LibraryScope) -> Bool {
        let here = sources.filter { scope == .all || $0.id == scope.sourceID }
        if scope != .all, here.contains(where: { $0.kind == .local }) { return false }
        return canRefresh(scope) || !here.contains(where: \.browsesLive)
    }
}

/// Pure snapshot model produced for `LibraryView` browse mode.
public struct LibraryBrowseSnapshot: Sendable, Equatable {
    public let showMediaFilterChips: Bool
    public let filteredContinueReading: [Volume]
    public let filteredSeries: [Series]
    public let emptyState: LibraryEmptyState?

    @MainActor
    public static func build(
        environment: AppEnvironment,
        scope: LibraryScope,
        sortOrder: LibrarySortOrder? = nil,
        statusFilter: LibraryStatusFilter,
        mediaFilter: LibraryMediaFilter,
        canRefreshScope: Bool
    ) -> LibraryBrowseSnapshot {
        let effectiveSortOrder = sortOrder ?? environment.librarySortOrder
        let scopedSeries = environment.scopedSeries(
            for: scope,
            sortOrder: effectiveSortOrder,
            statusFilter: statusFilter
        )
        let scopedContinueReading = environment.preferences.continueStrip == .off
            ? []
            : environment.scopedContinueReading(for: scope, statusFilter: statusFilter)
        let mediaKindsBySeriesID = environment.cachedMediaKindsBySeriesID
        let showMediaChips = LibraryMediaClassifier.shouldShowMediaFilterChips(
            for: scopedSeries,
            mediaKindsBySeriesID: mediaKindsBySeriesID
        )
        let effectiveMediaFilter = showMediaChips ? mediaFilter : .all

        let filteredContinueReading = scopedContinueReading.filter { volume in
            LibraryMediaClassifier.matches(effectiveMediaFilter, volume: volume)
        }

        let filteredSeries = scopedSeries.filter { item in
            LibraryMediaClassifier.matches(effectiveMediaFilter, kinds: mediaKindsBySeriesID[item.id] ?? [])
        }

        var emptyState: LibraryEmptyState? = filteredSeries.isEmpty
            ? LibraryEmptyState.resolve(
                searchText: "",
                activeScope: scope,
                showMediaFilterChips: showMediaChips,
                selectedMediaFilter: mediaFilter,
                selectedStatusFilter: statusFilter,
                canRefreshScope: canRefreshScope
            )
            : nil
        let liveSources = environment.sources.filter(\.browsesLive)
        if case .emptyScope(isAllLibraries: true, _, _) = emptyState, !liveSources.isEmpty,
           environment.refreshableSources.isEmpty
        {
            emptyState = .onlyLiveSources(liveSources.count == 1 ? liveSources[0] : nil)
        }

        return LibraryBrowseSnapshot(
            showMediaFilterChips: showMediaChips,
            filteredContinueReading: filteredContinueReading,
            filteredSeries: filteredSeries,
            emptyState: emptyState
        )
    }
}

enum LibrarySearchBarSync {
    static func targetText(
        query: String,
        displayedText: String?,
        isEditing: Bool,
        hasMarkedText: Bool = false,
        lastSyncedText: String?
    ) -> String? {
        let current = displayedText ?? ""
        if !query.isEmpty {
            guard !isEditing else { return nil }
            return current.isEmpty ? query : nil
        }
        if !hasMarkedText, let lastSyncedText, current == lastSyncedText {
            return ""
        }
        return nil
    }
}

/// Pure model for the compact iPhone scope chip strip. With two or more sources the first chip opens everything or one
/// of them, and each source has one chip after it, with its libraries in a menu. The row is the same on every page.
/// There is no sign of a library's group: groups beside sources and libraries are confusing, so only the sidebar opens
/// them.
public enum CompactScopeModel: Sendable {
    public struct MenuOption: Identifiable, Hashable, Sendable {
        public let id: String
        public let title: String
        public let scope: LibraryScope
        public let isChecked: Bool
    }

    public struct Chip: Identifiable, Hashable, Sendable {
        public let id: String
        public let name: String
        /// What follows the name in the title: the open library of a source, or nothing.
        public var rest = ""
        public let systemImage: String
        public let scope: LibraryScope
        /// Whether the chip stands for the open page.
        public let isLit: Bool
        /// Empty for a chip that opens its page itself.
        public var menuOptions: [MenuOption] = []
        /// What VoiceOver says for the title, where that alone does not tell what the chip is.
        var spokenTitle: String? = nil

        public var title: String { name + rest }

        /// The name of a library or a source can be of any length, and would leave the chip no room beside the others.
        /// The only source's All is not limited: in a search it is All Libraries, which a large text would cut.
        var titleWidthLimit: CGFloat? {
            scope == .all && menuOptions.isEmpty ? nil : 220
        }
    }

    /// Stands for a source wherever it is named as the place something is in. The books are a library's.
    public static func icon(for kind: SourceKind) -> String {
        switch kind {
        case .taiyaku: return "externaldrive.connected.to.line.below.fill"
        case .opds: return "globe"
        case .local: return "folder"
        }
    }

    /// Whether choosing `scope` widens a search of the `selected` page to everything and keeps that page, which the
    /// search's end shows again.
    static func widensSearch(choosing scope: LibraryScope, isSearching: Bool, selected: LibraryScope) -> Bool {
        isSearching && scope == .all && selected != .all
    }

    public static func build(
        sources: [Source],
        taiyakuLibrariesBySourceID: [String: [TaiyakuLibrary]],
        taiyakuGroupsBySourceID: [String: [TaiyakuLibraryGroup]],
        opdsLibrariesBySourceID: [String: [OPDSLibrary]],
        activeScope: LibraryScope
    ) -> [Chip] {
        func libraries(of source: Source) -> [MenuOption] {
            switch source.kind {
            case .taiyaku:
                taiyakuOptions(
                    libraries: taiyakuLibrariesBySourceID[source.id] ?? [],
                    groups: taiyakuGroupsBySourceID[source.id] ?? [],
                    activeScope: activeScope
                )
            case .opds:
                opdsOptions(
                    SidebarLayoutModel.listedLibraries(of: source, in: opdsLibrariesBySourceID),
                    activeScope: activeScope
                )
            case .local: []
            }
        }
        guard sources.count > 1 else {
            return onlySourceRow(
                sources.first, libraries: sources.first.map(libraries(of:)) ?? [], activeScope: activeScope
            )
        }
        return [allChip(sources, activeScope: activeScope)] + sources.map { source in
            sourceChip(source, libraries: libraries(of: source), activeScope: activeScope)
        }
    }

    /// The first chip beside those of several sources, a menu of everything and each of them.
    private static func allChip(_ sources: [Source], activeScope: LibraryScope) -> Chip {
        Chip(
            id: "scope:all",
            name: "All",
            systemImage: "square.grid.2x2",
            scope: .all,
            isLit: activeScope == .all,
            menuOptions: [
                MenuOption(id: "scope:all:all", title: "All Libraries", scope: .all, isChecked: activeScope == .all),
            ] + sources.map { source in
                MenuOption(
                    id: "scope:all:\(source.id)",
                    title: source.name,
                    scope: .source(sourceID: source.id),
                    isChecked: activeScope.sourceID == source.id
                )
            },
            spokenTitle: "All Libraries, source menu"
        )
    }

    /// The chip of a source, lit on all of its pages. One library needs no menu, as the source's page has its books.
    private static func sourceChip(_ source: Source, libraries: [MenuOption], activeScope: LibraryScope) -> Chip {
        let scope = LibraryScope.source(sourceID: source.id)
        var chip = Chip(
            id: "scope:source:\(source.id)",
            name: source.name,
            systemImage: icon(for: source.kind),
            scope: scope,
            isLit: activeScope.sourceID == source.id
        )
        guard libraries.count > 1 else {
            // Says that a server's chip opens all of it.
            chip.spokenTitle = source.kind == .taiyaku ? "\(source.name), all libraries" : nil
            return chip
        }
        let openLibrary = libraries.first(where: \.isChecked)?.title
        chip.rest = openLibrary.map { " · \($0)" } ?? ""
        chip.menuOptions = [
            MenuOption(
                id: "scope:source:\(source.id):all",
                title: "All in \(source.name)",
                scope: scope,
                isChecked: activeScope == scope
            ),
        ] + libraries
        chip.spokenTitle = [source.name, openLibrary, "library menu"].compactMap { $0 }.joined(separator: ", ")
        return chip
    }

    /// The row where there is no other source to choose: All, and a chip for each library. A source without libraries
    /// to list has its own chip.
    private static func onlySourceRow(
        _ source: Source?, libraries: [MenuOption], activeScope: LibraryScope
    ) -> [Chip] {
        let isSourcesPage = source.map { activeScope == .source(sourceID: $0.id) } ?? false
        let chips: [Chip]
        // The chip of an OPDS source with one library opens the same books.
        if let source, libraries.count <= (source.kind == .taiyaku ? 0 : 1) {
            chips = [sourceChip(source, libraries: libraries, activeScope: activeScope)]
        } else {
            chips = libraries.map { library in
                Chip(
                    id: library.id,
                    name: library.title,
                    systemImage: source?.kind == .opds ? "tray.full" : "books.vertical.fill",
                    scope: library.scope,
                    // The page of a server with one library is that library's.
                    isLit: library.isChecked || isSourcesPage && libraries.count == 1
                )
            }
        }
        // Not on a group's page: a search of the group would be under a lit All.
        let isAllLit = activeScope == .all || isSourcesPage && !chips.contains(where: \.isLit)
        return [
            Chip(id: "scope:all", name: "All", systemImage: "square.grid.2x2", scope: .all, isLit: isAllLit),
        ] + chips
    }

    /// A server's libraries in the order of its arrangement, those of a group at the group's place.
    private static func taiyakuOptions(
        libraries: [TaiyakuLibrary], groups: [TaiyakuLibraryGroup], activeScope: LibraryScope
    ) -> [MenuOption] {
        TaiyakuLibraryLayout.entries(libraries: libraries, groups: groups, keepingEmptyGroups: false)
            .flatMap { entry in
                switch entry {
                case .group(_, let libraries): libraries
                case .library(let library): [library]
                }
            }
            .map { library in
                let scope = LibraryScope.taiyakuLibrary(sourceID: library.sourceID, libraryID: library.id)
                return MenuOption(
                    id: "scope:taiyaku:\(library.sourceID):\(library.id)",
                    title: library.name,
                    scope: scope,
                    isChecked: activeScope == scope
                )
            }
    }

    private static func opdsOptions(_ libraries: [OPDSLibrary], activeScope: LibraryScope) -> [MenuOption] {
        libraries.map { library in
            let scope = LibraryScope.opdsLibrary(sourceID: library.sourceID, libraryID: library.id)
            return MenuOption(
                id: "scope:opds:\(library.sourceID):\(library.id)",
                title: library.name,
                scope: scope,
                isChecked: activeScope == scope
            )
        }
    }
}

#if canImport(UIKit)
import DownloadEngine
import OPDSClient
import SwiftUI
import TaiyakuDesign
import UIKit

/// Cover-first editorial library view featuring a Continue Reading shelf, library-scoped filter chips,
/// media-type chips, and an adaptive grid of series and standalone book tiles.
@MainActor
public struct LibraryView: View {
    private struct PickerRequest: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String?
        let options: [EditionPickerOption]
        let mode: EditionPickerSheet.Mode
        let volume: Volume
    }

    /// Where Go to Series leads. Not a bare `Series`, which the stack already has a destination for.
    private struct SeriesPage: Hashable {
        let series: Series
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(AppEnvironment.self) private var environment

    @State private var selectedMediaFilter: LibraryMediaFilter = .all
    @State private var selectedStatusFilter: LibraryStatusFilter = .all
    @State private var pickerRequest: PickerRequest?
    @State private var openedSeriesPage: SeriesPage?
    @State private var pickerModalID: UUID?
    @State private var isSelectingLocalImports = false
    @State private var selectedLocalSeriesIDs: Set<String> = []
    @State private var pendingLocalDeleteConfirmation: LocalImportDeleteConfirmation?
    @State private var localDeleteAlertModalID: UUID?
    /// Whether the list of the refresh button is open.
    @State private var isReadListOpen = false
    @State private var readListModalID: UUID?
    /// Opens the book of a hit, under the ID of the hit.
    @State private var opener = PublicationOpener()
    @State private var keptLiveCatalog = KeptLiveCatalog()
    /// Kept here, because a search takes the view away that needs them and brings it back under a small title.
    @State private var largestTitles: [TitledScreen: CGFloat] = [:]

    /// The source whose saved series this shows, on a page on top of its own. Nil for Library itself, which shows what
    /// is chosen.
    private let savedSourceID: String?

    private let gridColumns = [
        GridItem(.adaptive(minimum: 122, maximum: 172), spacing: 14, alignment: .top),
    ]

    public init() {
        savedSourceID = nil
    }

    init(savedSeriesOf sourceID: String) {
        savedSourceID = sourceID
    }

    private var usesPadLayout: Bool {
        TaiyakuChromeMetrics.usesPadLayout(
            isRegularWidth: horizontalSizeClass == .regular,
            isRegularHeight: verticalSizeClass == .regular
        )
    }

    private var savedScope: LibraryScope? {
        savedSourceID.map { .source(sourceID: $0) }
    }

    private var activeScope: LibraryScope {
        savedScope ?? environment.displayedLibraryScope
    }

    private var activeTaiyakuLibraryID: String? {
        if case .taiyakuLibrary(_, let libraryID) = activeScope {
            return libraryID
        }
        return nil
    }

    private var activeTaiyakuGroupID: String? {
        if case .taiyakuGroup(_, let groupID) = activeScope {
            return groupID
        }
        return nil
    }

    private var activeScopeTitle: String {
        switch savedScope ?? environment.selectedLibraryScope {
        case .all:
            return BrowseLabelFormatter.sidebarHeading
        case .taiyakuLibrary(_, let libraryID):
            return environment.taiyakuLibrary(id: libraryID)?.name ?? BrowseLabelFormatter.sidebarHeading
        case .taiyakuGroup(_, let groupID):
            return environment.taiyakuLibraryGroup(id: groupID)?.name ?? BrowseLabelFormatter.sidebarHeading
        case .opdsLibrary(let sourceID, let libraryID):
            return environment.opdsLibrary(id: libraryID)?.name
                ?? environment.source(id: sourceID)?.name
                ?? BrowseLabelFormatter.sidebarHeading
        case .source(let sourceID):
            return environment.source(id: sourceID)?.name ?? BrowseLabelFormatter.sidebarHeading
        }
    }

    private var navigationTitleText: String {
        if savedSourceID != nil { return "Saved in Library" }
        return usesPadLayout ? activeScopeTitle : "Library"
    }

    private var isViewingLocalScope: Bool {
        guard case .source(let id) = activeScope else { return false }
        return environment.source(id: id)?.kind == .local
    }

    private var canRefreshCurrentScope: Bool {
        environment.canRefresh(activeScope)
    }

    public var body: some View {
        @Bindable var environment = environment
        let chosenCatalog = savedSourceID == nil ? keptLiveCatalog.chosen(in: environment) : nil
        // Nil while a search of everything covers the page of the source.
        let liveCatalog = savedSourceID == nil ? keptLiveCatalog.onScreen(in: environment) : nil
        let search = environment.searchOfPage(savedSeriesOf: savedSourceID)
        let request = search.request
        let hasRefreshButton = environment.hasRefreshButton(activeScope)
        let snapshot = liveCatalog == nil && request.query.isEmpty ? buildSnapshot() : nil
        let visibleSeries = snapshot?.filteredSeries ?? []
        let visibleSeriesIDs = visibleSeries.map(\.id)
        let visibleSeriesIDSet = Set(visibleSeriesIDs)
        let canSelectLocalImports = isViewingLocalScope && snapshot != nil && !visibleSeries.isEmpty
        let isCurrentlySelecting = isSelectingLocalImports && canSelectLocalImports
        let allVisibleSelected = !visibleSeriesIDSet.isEmpty
            && visibleSeriesIDSet.isSubset(of: selectedLocalSeriesIDs)
        let controls = LibraryBrowseControlsState(
            scope: activeScope,
            storedSortOrder: environment.librarySortOrder,
            selectedStatusFilter: selectedStatusFilter,
            isSearching: !request.query.isEmpty,
            isSelecting: isCurrentlySelecting
        )

        // The blank page has an indicator of its own.
        let waitingQuery: String? = if let liveCatalog {
            liveCatalog.search.isSearching && !liveCatalog.search.isBlank ? search.liveQuery : nil
        } else {
            searchedQuery(of: request)
        }

        // A live source comes and goes at once, with or without a search. Its page and the others have chips of their
        // own, which would be pale while the pages fade into each other. Between two usual pages this stays the same,
        // and so does their animation. The pages are in a stack, because a Group would hand the transaction on to each
        // of them, where it does not reach their coming and going.
        let livePages = [chosenCatalog, liveCatalog].map { $0.map { ObjectIdentifier($0.root) } }
        ZStack {
            if let chosenCatalog {
                ZStack {
                    LiveCatalogPage(
                        catalog: chosenCatalog, query: liveCatalog == nil ? nil : search.liveQuery,
                        showsChips: !usesPadLayout
                    )
                    if liveCatalog == nil {
                        libraryScrollView(snapshot: snapshot, request: request, isSelecting: false)
                    }
                }
            } else if savedSourceID == nil, snapshot != nil,
                      environment.sources.isEmpty && environment.series.isEmpty {
                emptyNoSourcesView
            } else {
                libraryScrollView(
                    snapshot: snapshot,
                    request: request,
                    isSelecting: isCurrentlySelecting
                )
            }
        }
        .transaction(value: livePages) { $0.animation = nil }
        // Inside of the destinations, because a page on top must stay when the field comes or goes.
        .modifier(LibrarySearchField(
            isShown: search.hasField,
            prompt: "Search \(liveCatalog?.source.name ?? "library")",
            announcement: "Searching \(liveCatalog?.source.name ?? "Library")…",
            text: $environment.librarySearchText,
            searchedQuery: waitingQuery,
            isPageBlank: liveCatalog?.search.isBlank ?? environment.librarySearch.presentation(for: request).isBlank
        ))
        .navigationTitle(navigationTitleText)
        .modifier(LibraryDestinations(
            isFirstPage: savedSourceID == nil,
            taiyakuLibraryID: activeTaiyakuLibraryID,
            taiyakuGroupID: activeTaiyakuGroupID
        ))
        .navigationDestination(item: $openedSeriesPage) { page in
            SeriesDetailView(
                series: page.series,
                taiyakuLibraryID: activeTaiyakuLibraryID,
                taiyakuGroupID: activeTaiyakuGroupID
            )
        }
        .toolbar {
            if isViewingLocalScope {
                if isCurrentlySelecting {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(allVisibleSelected ? "Deselect All" : "Select All") {
                            if allVisibleSelected {
                                selectedLocalSeriesIDs.removeAll()
                            } else {
                                selectedLocalSeriesIDs = visibleSeriesIDSet
                            }
                        }
                        .disabled(environment.isImportingLocalArchives)
                    }
                }
                if controls.showsSortAndFilterMenu {
                    ToolbarItem(placement: .topBarTrailing) {
                        sortAndFilterMenu(controls: controls)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isCurrentlySelecting ? "Done" : "Select") {
                        if isCurrentlySelecting {
                            exitLocalSelectionMode()
                        } else {
                            isSelectingLocalImports = true
                        }
                    }
                    .disabled(
                        !isCurrentlySelecting
                            && (!canSelectLocalImports || environment.isImportingLocalArchives)
                    )
                }
            } else if liveCatalog == nil {
                if controls.showsSortAndFilterMenu {
                    ToolbarItem(placement: .topBarTrailing) {
                        sortAndFilterMenu(controls: controls)
                    }
                }
                if hasRefreshButton {
                    ToolbarItem(placement: .topBarTrailing) {
                        LibraryRefreshButton(canRefreshScope: canRefreshCurrentScope, isListOpen: $isReadListOpen)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isCurrentlySelecting {
                TaiyakuDeleteSelectedBar(
                    selectedCount: selectedLocalSeriesIDs.count,
                    isDisabled: selectedLocalSeriesIDs.isEmpty || environment.isImportingLocalArchives
                ) {
                    let selectedItems = visibleSeries.filter { selectedLocalSeriesIDs.contains($0.id) }
                    guard !selectedItems.isEmpty else { return }
                    let totalFiles = selectedItems.reduce(0) { $0 + max(1, $1.volumeCount) }
                    pendingLocalDeleteConfirmation = .selectedSeries(
                        ids: selectedItems.map(\.id),
                        fileCount: totalFiles
                    )
                }
            }
        }
        .alert(
            pendingLocalDeleteConfirmation?.title ?? "",
            isPresented: Binding(
                get: { pendingLocalDeleteConfirmation != nil },
                set: { if !$0 { pendingLocalDeleteConfirmation = nil } }
            ),
            presenting: pendingLocalDeleteConfirmation
        ) { confirmation in
            Button(confirmation.actionTitle, role: .destructive) {
                performLocalDelete(confirmation)
                pendingLocalDeleteConfirmation = nil
            }
            Button("Cancel", role: .cancel) {
                pendingLocalDeleteConfirmation = nil
            }
        } message: { confirmation in
            Text(confirmation.message)
        }
        .coordinatedChildModal(
            isPresented: Binding(
                get: { pendingLocalDeleteConfirmation != nil },
                set: { if !$0 { pendingLocalDeleteConfirmation = nil } }
            ),
            activeModalID: $localDeleteAlertModalID,
            environment: environment
        )
        // Here and not on the button. No alert is shown while a modal is registered, so one that a button leaves behind
        // as it goes from the toolbar would keep back every later alert.
        .coordinatedChildModal(
            isPresented: $isReadListOpen,
            activeModalID: $readListModalID,
            environment: environment
        )
        .coordinatedChildSheet(
            item: $pickerRequest,
            activeModalID: $pickerModalID,
            environment: environment
        ) { request in
            EditionPickerSheet(
                title: request.title,
                subtitle: request.subtitle,
                options: request.options,
                mode: request.mode,
                onConfirmDownload: { selectedKeys in
                    enqueueSelectedKeys(selectedKeys, for: request.volume)
                },
                onSelectForReader: { selectedKey in
                    environment.openReader(volume: request.volume, editionKey: selectedKey)
                }
            )
        }
        .onChange(of: environment.selectedLibraryScope) { _, _ in
            if selectedMediaFilter != .all {
                selectedMediaFilter = .all
            }
        }
        .onChange(of: activeScope) { _, _ in
            exitLocalSelectionMode()
            opener.cancel()
            // The sidebar empties the stack's path, and this page is not in the path. Without a sidebar, the
            // scope changes under a page only when what is open goes away, and the page stays, as the grid's do.
            if usesPadLayout {
                openedSeriesPage = nil
            }
        }
        .onChange(of: environment.libraryShowings) {
            openedSeriesPage = nil
        }
        .onChange(of: hasRefreshButton) { _, hasButton in
            // Nothing else would close the button's list on a page without it.
            if !hasButton { isReadListOpen = false }
        }
        .onChange(of: request.query) { _, newQuery in
            if !newQuery.isEmpty {
                exitLocalSelectionMode()
            }
        }
        .onChange(of: visibleSeriesIDs) { _, newIDs in
            let validIDs = Set(newIDs)
            if validIDs.isEmpty {
                exitLocalSelectionMode()
            } else if isSelectingLocalImports {
                selectedLocalSeriesIDs.formIntersection(validIDs)
            }
        }
        .onChange(of: environment.isImportingLocalArchives) { _, isImporting in
            if isImporting {
                exitLocalSelectionMode()
            }
        }
        .onChange(of: snapshot?.showMediaFilterChips) { _, shouldShow in
            if shouldShow == false && selectedMediaFilter != .all {
                selectedMediaFilter = .all
            }
        }
        .task(id: request) {
            guard search.runsLibrarySearch else { return }
            await environment.librarySearch.run(request, load: {
                [sources = environment.sources, libraries = environment.taiyakuLibraries,
                 groups = environment.taiyakuLibraryGroups,
                 opdsLibraries = environment.opdsLibraries,
                 catalog = environment.catalogStore] in
                try LibrarySearchLookup(
                    scope: request.scope,
                    sources: sources,
                    libraries: libraries,
                    groups: groups,
                    opdsLibraries: opdsLibraries,
                    catalog: catalog
                )
            }, fetch: { [environment] target, query in
                try await environment.searchLibrary(target: target, query: query)
            }, fetchOPDS: { [environment] sourceID, query in
                try await environment.searchOPDS(sourceID: sourceID, query: query)
            })
        }
        // A reader that opens later would cover what the person has gone to meanwhile.
        .onDisappear { opener.cancel() }
        .onChange(of: hasLostOpeningHit(request)) { _, isLost in
            guard isLost, let id = opener.openingID else { return }
            // The hit of a book that a refresh has just saved goes too, and whoever tapped it still waits for the book.
            let isSaved = (try? environment.catalogStore.hasVolume(listedAs: id)) ?? false
            if !isSaved { opener.cancel() }
        }
        .onChange(of: environment.activeReaderSession?.id) { _, session in
            // Nor does its failure matter any more to who reads another book.
            if session != nil { opener.cancel() }
        }
        .task(id: environment.dataVersion) {
            await environment.loadLibraryMetadataIfNeeded()
        }
    }

    // MARK: - Filtered Collections

    private func buildSnapshot() -> LibraryBrowseSnapshot {
        LibraryBrowseSnapshot.build(
            environment: environment,
            scope: activeScope,
            sortOrder: environment.librarySortOrder,
            statusFilter: selectedStatusFilter,
            mediaFilter: selectedMediaFilter,
            canRefreshScope: canRefreshCurrentScope
        )
    }

    private func sortAndFilterMenu(controls: LibraryBrowseControlsState) -> some View {
        Menu {
            Section("Sort By") {
                ForEach(controls.availableSortOptions) { option in
                    let isSelected = controls.effectiveSortOrder == option
                    Button {
                        environment.librarySortOrder = controls.nextSortOrder(
                            selecting: option,
                            current: environment.librarySortOrder
                        )
                    } label: {
                        if isSelected {
                            Label(option.displayName, systemImage: "checkmark")
                        } else {
                            Text(option.displayName)
                        }
                    }
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            Section("Filter") {
                ForEach(LibraryStatusFilter.allCases) { filter in
                    let isSelected = selectedStatusFilter == filter
                    Button {
                        selectedStatusFilter = filter
                    } label: {
                        if isSelected {
                            Label(filter.displayName, systemImage: "checkmark")
                        } else {
                            Text(filter.displayName)
                        }
                    }
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        } label: {
            Image(systemName: controls.toolbarIconSystemImage)
        }
        .accessibilityLabel("Sort and Filter")
        .accessibilityValue(
            controls.hasActiveStatusFilter
                ? "\(controls.effectiveSortOrder.displayName), \(selectedStatusFilter.displayName)"
                : controls.effectiveSortOrder.displayName
        )
    }

    // MARK: - Main Content

    private func libraryScrollView(
        snapshot: LibraryBrowseSnapshot?,
        request: LibrarySearch.Request,
        isSelecting: Bool
    ) -> some View {
        let showCompactScopeBar = !usesPadLayout && !environment.sources.isEmpty && savedSourceID == nil

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                ForEach(mainActor: environment.refreshNotices(for: activeScope)) { notice in
                    SourceRefreshNoticeRow(notice: notice) {
                        environment.closeRefreshNotice(sourceID: notice.id)
                    }
                    .padding(12)
                    .background(
                        TaiyakuTheme.surfaceSecondary,
                        in: RoundedRectangle(cornerRadius: TaiyakuTheme.heroCornerRadius)
                    )
                    .padding(.horizontal, 16)
                }

                // Hide Continue Reading during Select mode so selection applies unambiguously to the grid.
                if let snapshot, !snapshot.filteredContinueReading.isEmpty, !isSelecting {
                    continueReadingSection(volumes: snapshot.filteredContinueReading)
                }

                if usesPadLayout, snapshot == nil, environment.selectedLibraryScope != .all {
                    SearchScopePicker()
                } else if showCompactScopeBar || snapshot?.showMediaFilterChips == true {
                    VStack(alignment: .leading, spacing: 10) {
                        if showCompactScopeBar {
                            ScopeChipStrip(searching: snapshot == nil)
                        }
                        if snapshot?.showMediaFilterChips == true {
                            mediaFilterBar
                        }
                    }
                }

                if let snapshot {
                    if let emptyState = snapshot.emptyState {
                        emptyView(emptyState)
                    } else {
                        seriesGridSection(
                            items: snapshot.filteredSeries,
                            heading: sectionHeading(showMediaFilterChips: snapshot.showMediaFilterChips),
                            isSelecting: isSelecting
                        )
                    }
                } else {
                    searchResults(for: request)
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 28)
            .returnsToTopAfterPull()
            .onScrolledDownChange { isScrolledDown in
                environment.isLibraryScrolledDown = isScrolledDown
                environment.showSavedBatches()
            }
            .id(SearchedPageTop.contentID)
        }
        .modifier(SearchedPageTop(
            results: snapshot == nil
                ? .init(query: environment.librarySearch.presentation(for: request).query, scope: request.scope) : nil,
            isScrolledDown: { environment.isLibraryScrolledDown }
        ))
        .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
        .modifier(LibraryPull(isOffered: savedSourceID == nil))
        .onChange(of: environment.refreshNotices(for: activeScope)) { _, current in
            let notices = environment.takeNoticesToAnnounce(of: current)
            if !notices.isEmpty {
                // One for all, because VoiceOver breaks off an announcement when the next one comes.
                let text = notices.map { "\($0.title). \($0.message)" }.joined(separator: " ")
                AccessibilityNotification.Announcement(text).post()
            }
        }
    }

    /// The query that the search field tells of while it is searched. The blank page has an indicator of its own.
    private func searchedQuery(of request: LibrarySearch.Request) -> String? {
        let result = environment.librarySearch.presentation(for: request)
        return result.isSearching && !result.isBlank ? request.query : nil
    }

    @ViewBuilder
    private func searchResults(for request: LibrarySearch.Request) -> some View {
        let result = environment.librarySearch.presentation(for: request)
        let group = environment.searchedGroupName(in: request.scope, besidePicker: usesPadLayout)
        if result.isBlank {
            ProgressView("Searching Library…")
                .frame(maxWidth: .infinity)
                .containerRelativeFrame(.vertical) { height, _ in
                    max(height * 0.65, 220)
                }
        }
        if result.isIncomplete {
            Label("Some sources couldn’t be searched. Showing available matches.", systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
        }
        if result.showsInlineRefresh {
            VStack(alignment: .leading, spacing: 8) {
                Text("Refresh your library to see more matches from the server.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                refreshLibraryButton("Refresh Library")
            }
            .padding(.horizontal, 16)
        }
        if result.hasResults {
            if let rows = result.sourceRows(scope: request.scope, sources: environment.sources) {
                // No `id` of the query here: when it changes together with the rows, the old ones stay drawn.
                ForEach(mainActor: rows) { row in
                    SourceSearchRow(row: row, columns: gridColumns) { item in
                        libraryTile(item, source: nil)
                            .accessibilityHint("Source: \(row.source.name)")
                    } hitTile: { hit in
                        serverHitTile(hit)
                            .accessibilityHint("Source: \(row.source.name)")
                    }
                }
            } else {
                seriesGridSection(
                    items: result.items,
                    serverHits: result.serverHits,
                    heading: LibrarySearch.resultsHeading(inGroup: group),
                    isSelecting: false
                )
            }
        } else if let state = result.emptyState() {
            emptyView(state, searchedGroup: group)
        }
    }

    // MARK: - Continue Reading

    private func continueReadingSection(volumes: [Volume]) -> some View {
        // A long press enlarges a card where it lies until its menu opens, and the row cuts off what is outside it.
        let roomToGrow: CGFloat = 16
        // At most half the space between two cards.
        let liftMargin: CGFloat = 6
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Continue Reading")
                    .font(.title3.weight(.bold))
                Spacer()
                Text("\(volumes.count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(mainActor: volumes) { volume in
                        ContinueReadingCard(
                            volume: volume,
                            coverURL: environment.preferredCoverURL(for: volume),
                            fallbackCoverURL: environment.fallbackCoverURL(for: volume),
                            authHeader: environment.authHeader(for: volume.sourceID),
                            sourceKind: environment.source(id: volume.sourceID)?.kind,
                            isOffline: volume.editions.contains {
                                environment.isEditionAvailableOffline(volume: volume, edition: $0)
                            },
                            showsProgress: environment.preferences.continueStrip == .progress
                        ) {
                            environment.openReader(volume: volume)
                        }
                        // The system rounds the corners of what it lifts, and would cut into the caption's first letter.
                        // A `contentShape` for the preview brings a heavy shadow, which shows through a cover.
                        .padding(liftMargin)
                        .contextMenu {
                            continueReadingContextMenu(for: volume)
                        }
                        .padding(-liftMargin)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, roomToGrow)
            }
            .padding(.vertical, -roomToGrow)
        }
    }

    private func continueReadingContextMenu(for volume: Volume) -> some View {
        let editions = availableEditions(for: volume)
        let hasSeriesPage = environment.seriesPage(for: volume) != nil
        return VolumeMenu(
            volume: volume,
            editions: editions,
            canDownloadRemote: environment.source(id: volume.sourceID)?.kind != .local,
            onRead: { environment.openReader(volume: volume) },
            onChooseEdition: { presentEditionReaderPicker(for: volume, editions: editions) },
            onDownload: { requestDownload(of: volume, editions: editions) },
            // The scope's own tile can take a read of the whole scope from the store, so only a tap looks for it.
            onGoToSeries: hasSeriesPage ? {
                openedSeriesPage = environment.seriesPage(for: volume, in: activeScope).map(SeriesPage.init)
            } : nil
        )
    }

    // MARK: - Filter Chips

    private var mediaFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            TaiyakuGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(LibraryMediaFilter.allCases) { filter in
                        FilterChip(
                            title: filter.title,
                            systemImage: filter.systemImage,
                            isSelected: selectedMediaFilter == filter
                        ) {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                selectedMediaFilter = filter
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
    }

    // MARK: - Series Grid

    private func seriesGridSection(
        items: [Series],
        serverHits: [ServerHit] = [],
        heading: String,
        isSelecting: Bool
    ) -> some View {
        let countSummary = BrowseLabelFormatter.gridCountSummary(
            ofKinds: items.map(\.itemKind) + serverHits.map(\.itemKind)
        )

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(heading)
                    .font(.title3.weight(.bold))
                Spacer()
                if !countSummary.isEmpty {
                    Text(countSummary)
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)

            LazyVGrid(columns: gridColumns, spacing: 18) {
                ForEach(mainActor: items) { item in
                    libraryTile(item, source: environment.gridSource(for: item), isSelecting: isSelecting)
                }
                ForEach(mainActor: serverHits) { serverHitTile($0) }
            }
            .padding(.horizontal, 16)
        }
    }

    /// A series opens as its list of books on the server, and a book in the reader.
    @ViewBuilder
    private func serverHitTile(_ hit: ServerHit) -> some View {
        let isOpening = opener.openingID == hit.id
        let tile = SeriesGridTile(
            series: hit.shownAsSeries,
            coverURL: hit.coverURL,
            fallbackCoverURL: nil,
            authHeader: environment.authHeader(for: hit.sourceID),
            source: nil,
            standaloneVolume: nil,
            isOffline: false,
            showsProgress: false,
            seriesName: hit.seriesName,
            isOnServer: true,
            isOpening: isOpening
        )
        Group {
            switch hit.content {
            case .series:
                NavigationLink(value: hit) { tile }
            case .book(let publication):
                Button {
                    open(publication, of: hit)
                } label: {
                    tile
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOpening ? "Opening" : "On the server, not in your library")
    }

    /// Another book that is on its way gives its place to this one.
    private func open(_ publication: OPDSPublication, of hit: ServerHit) {
        guard opener.openingID != hit.id, let source = environment.source(id: hit.sourceID) else { return }
        opener.open(hit.id) {
            try await environment.openOPDSPublication(publication, source: source)
        } onFailure: { error in
            environment.tell(error.localizedDescription)
        }
    }

    /// Whether the results lack the hit whose book is on its way.
    private func hasLostOpeningHit(_ request: LibrarySearch.Request) -> Bool {
        guard let id = opener.openingID else { return false }
        let result = environment.librarySearch.presentation(for: request)
        // While the library is read again, there are no results of any query for a moment.
        guard request.query.isEmpty || !result.query.isEmpty else { return false }
        return !result.serverHits.contains { $0.id == id }
    }

    @ViewBuilder
    private func libraryTile(_ item: Series, source: Source?, isSelecting: Bool = false) -> some View {
        if isSelecting {
            let isSelected = selectedLocalSeriesIDs.contains(item.id)
            let standaloneVolume = item.itemKind == .book
                ? environment.cachedStandaloneVolumesBySeriesID[item.id]
                : nil
            let coverURL = item.itemKind == .book
                ? environment.standaloneBookTileCoverURL(for: item, volume: standaloneVolume, scope: activeScope)
                : item.coverURL
            let fallbackCoverURL = item.itemKind == .book
                ? environment.standaloneBookTileFallbackCoverURL(for: item, volume: standaloneVolume, scope: activeScope)
                : nil

            // Omitting `.contextMenu` during Select mode prevents long-press preview lifts while selecting.
            Button {
                if isSelected {
                    selectedLocalSeriesIDs.remove(item.id)
                } else {
                    selectedLocalSeriesIDs.insert(item.id)
                }
            } label: {
                SeriesGridTile(
                    series: item,
                    coverURL: coverURL,
                    fallbackCoverURL: fallbackCoverURL,
                    authHeader: environment.authHeader(for: item.sourceID),
                    source: source,
                    standaloneVolume: standaloneVolume,
                    isOffline: false,
                    showsProgress: environment.preferences.readingProgress,
                    isSelecting: true,
                    isSelected: isSelected
                )
            }
            .buttonStyle(.plain)
            .accessibilityValue(isSelected ? "Selected" : "Not selected")
            .accessibilityHint("Toggles selection")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        } else if item.itemKind == .book {
            let standaloneVolume = environment.cachedStandaloneVolumesBySeriesID[item.id]
            let bookCoverURL = environment.standaloneBookTileCoverURL(
                for: item, volume: standaloneVolume, scope: activeScope
            )
            let bookFallbackCoverURL = environment.standaloneBookTileFallbackCoverURL(
                for: item, volume: standaloneVolume, scope: activeScope
            )
            Button {
                environment.openStandaloneBook(series: item)
            } label: {
                SeriesGridTile(
                    series: item,
                    coverURL: bookCoverURL,
                    fallbackCoverURL: bookFallbackCoverURL,
                    authHeader: environment.authHeader(for: item.sourceID),
                    source: source,
                    standaloneVolume: standaloneVolume,
                    isOffline: isStandaloneBookOffline(standaloneVolume),
                    showsProgress: environment.preferences.readingProgress
                )
            }
            .buttonStyle(.plain)
            .contextMenu {
                standaloneBookContextMenu(for: item)
            }
        } else {
            let link = NavigationLink(value: item) {
                SeriesGridTile(
                    series: item,
                    coverURL: item.coverURL,
                    fallbackCoverURL: nil,
                    authHeader: environment.authHeader(for: item.sourceID),
                    source: source,
                    standaloneVolume: nil,
                    isOffline: false,
                    showsProgress: environment.preferences.readingProgress
                )
            }
            .buttonStyle(.plain)

            if environment.source(id: item.sourceID)?.kind == .local {
                link.contextMenu {
                    Button(role: .destructive) {
                        pendingLocalDeleteConfirmation = .series(
                            id: item.id,
                            title: item.title,
                            fileCount: max(1, item.volumeCount)
                        )
                    } label: {
                        Label("Delete Series", systemImage: "trash")
                    }
                    .disabled(environment.isImportingLocalArchives)
                }
            } else {
                link
            }
        }
    }

    private func sectionHeading(showMediaFilterChips: Bool) -> String {
        switch activeScope {
        case .all:
            if showMediaFilterChips && selectedMediaFilter != .all {
                return selectedMediaFilter.headingTitle
            }
            return "All Libraries"
        case .taiyakuLibrary, .taiyakuGroup, .opdsLibrary, .source:
            if showMediaFilterChips && selectedMediaFilter != .all {
                return "\(activeScopeTitle) · \(selectedMediaFilter.title)"
            }
            return activeScopeTitle
        }
    }

    // MARK: - Standalone Book Actions

    private func resolvedStandaloneVolume(for item: Series) -> Volume? {
        if let cached = environment.cachedStandaloneVolumesBySeriesID[item.id] {
            return cached
        }
        guard environment.loadedLibraryMetadataVersion != environment.dataVersion else {
            return nil
        }
        return loadStandaloneVolumeFromStore(for: item)
    }

    private func loadStandaloneVolumeFromStore(for item: Series) -> Volume? {
        if let volumeID = item.standaloneVolumeID,
           let direct = try? environment.catalogStore.fetchVolume(id: volumeID, includeEPUB: true)
        {
            return direct
        }
        return (try? environment.catalogStore.fetchVolumes(seriesID: item.id, includeEPUB: true))?.first
    }

    private func availableEditions(for volume: Volume) -> [Edition] {
        environment.effectiveEditions(for: volume).filter {
            $0.mediaKind == .comic || $0.mediaKind == .epub
        }
    }

    private func isStandaloneBookOffline(_ volume: Volume?) -> Bool {
        guard let volume else { return false }
        return availableEditions(for: volume).contains {
            environment.isEditionAvailableOffline(volume: volume, edition: $0)
        }
    }

    @ViewBuilder
    private func standaloneBookContextMenu(for item: Series) -> some View {
        let volume = resolvedStandaloneVolume(for: item)
        let editions = volume.map { availableEditions(for: $0) } ?? []
        let canDownloadRemote = environment.source(id: item.sourceID)?.kind != .local

        if let volume {
            VolumeMenu(
                volume: volume,
                editions: editions,
                canDownloadRemote: canDownloadRemote,
                onRead: { environment.openStandaloneBook(series: item) },
                onChooseEdition: { presentEditionReaderPicker(for: volume, editions: editions) },
                onDownload: { requestDownload(of: volume, editions: editions) }
            )
        } else {
            Button {
                environment.openStandaloneBook(series: item)
            } label: {
                Label("Read", systemImage: "book.fill")
            }
        }

        if environment.source(id: item.sourceID)?.kind == .local {
            Divider()

            Button(role: .destructive) {
                if let volume {
                    pendingLocalDeleteConfirmation = .volume(id: volume.id, title: item.title)
                } else {
                    pendingLocalDeleteConfirmation = .series(id: item.id, title: item.title, fileCount: 1)
                }
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(environment.isImportingLocalArchives)
        }
    }

    private func exitLocalSelectionMode() {
        isSelectingLocalImports = false
        selectedLocalSeriesIDs.removeAll()
    }

    private func performLocalDelete(_ confirmation: LocalImportDeleteConfirmation) {
        do {
            switch confirmation {
            case let .volume(id, _):
                try environment.deleteLocalImports(volumeIDs: [id])
            case let .series(id, _, _):
                try environment.deleteLocalImports(seriesIDs: [id])
                selectedLocalSeriesIDs.remove(id)
            case let .selectedVolumes(ids):
                try environment.deleteLocalImports(volumeIDs: Set(ids))
                exitLocalSelectionMode()
            case let .selectedSeries(ids, _):
                try environment.deleteLocalImports(seriesIDs: Set(ids))
                exitLocalSelectionMode()
            }
        } catch {
            environment.lastErrorMessage = error.localizedDescription
        }
    }

    private func presentEditionReaderPicker(for volume: Volume, editions: [Edition]) {
        let options = editions.map { edition in
            EditionPickerOption(
                key: edition.key,
                label: edition.label,
                subtitle: editionOptionSubtitle(for: edition),
                isDefault: edition.isDefault,
                isDownloaded: environment.isEditionAvailableOffline(volume: volume, edition: edition)
            )
        }
        pickerRequest = PickerRequest(
            title: volume.title,
            subtitle: "Choose an edition to read.",
            options: options,
            mode: .openReader(activeEditionKey: volume.progress?.editionKey),
            volume: volume
        )
    }

    private func requestDownload(of volume: Volume, editions: [Edition]) {
        let decision = EditionDownloadPlanner.resolveEditions(
            for: volume,
            editions: editions,
            activeEditionKey: volume.progress?.editionKey,
            policy: environment.preferences.multiEditionDownloadPolicy
        )
        switch decision {
        case .enqueue(let targets):
            do {
                try environment.enqueueDownload(volume: volume, editions: targets)
            } catch {
                environment.lastErrorMessage = error.localizedDescription
            }
        case .needsUserSelection(let choices):
            let options = choices.map { edition in
                EditionPickerOption(
                    key: edition.key,
                    label: edition.label,
                    subtitle: editionOptionSubtitle(for: edition),
                    isDefault: edition.isDefault,
                    isDownloaded: environment.isEditionAvailableOffline(volume: volume, edition: edition)
                )
            }
            pickerRequest = PickerRequest(
                title: volume.title,
                subtitle: "Choose which edition(s) to download for offline reading.",
                options: options,
                mode: .download,
                volume: volume
            )
        }
    }

    private func enqueueSelectedKeys(_ selectedKeys: [String], for volume: Volume) {
        let keySet = Set(selectedKeys)
        let editions = availableEditions(for: volume)
        let matching = editions.filter { keySet.contains($0.key) }
        do {
            if !matching.isEmpty {
                try environment.enqueueDownload(volume: volume, editions: matching)
            } else if editions.count == 1 {
                try environment.enqueueDownload(volume: volume, editions: editions)
            }
        } catch {
            environment.lastErrorMessage = error.localizedDescription
        }
    }

    private func editionOptionSubtitle(for edition: Edition) -> String? {
        if edition.mediaKind == .epub {
            return edition.label.caseInsensitiveCompare("EPUB") == .orderedSame ? nil : "EPUB"
        }
        return edition.pageCount > 0 ? "\(edition.pageCount) pages" : nil
    }

    // MARK: - Empty States

    private var emptyNoSourcesView: some View {
        CurrentReadingLockText(lock: environment.readingLock) { text in
            if text.introduction == nil {
                sourcesInvitation
            } else {
                // The introduction makes it higher than a phone in landscape or one with large text. Only there does
                // it scroll: on an iPad a scroll view would shrink the title of the screen from the start.
                ScrollsWhereTooHigh(largestTitles: $largestTitles) { introducedInvitation }
            }
        }
        .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
    }

    private var introducedInvitation: some View {
        // Far enough apart that the introduction does not look like a part of the message.
        VStack(spacing: 28) {
            ReadingLockIntroduction()
                .scenePadding(.horizontal)
            sourcesInvitation
        }
        .padding(.vertical, 12)
        // So that no text can give up lines to fit the height of the screen.
        .fixedSize(horizontal: false, vertical: true)
    }

    private var sourcesInvitation: some View {
        ContentUnavailableView {
            Label("Your Library is Empty", systemImage: "books.vertical")
        } description: {
            Text("Connect a Taiyaku server, Komga/Stump OPDS catalog, or import local CBZ & EPUB files to start reading.")
        } actions: {
            Button {
                environment.selectedTab = .sources
            } label: {
                Text("Add a Source")
                    .fontWeight(.semibold)
            }
            .taiyakuGlassButtonStyle(prominent: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyView(_ state: LibraryEmptyState, searchedGroup: String? = nil) -> some View {
        // Asked here and not for the snapshot, so that a library with series is not drawn again for each read.
        let sourcesBeingRead = environment.sourcesBeingRead(in: activeScope)
        let state = state.whileReading(sourcesBeingRead.map(\.name))
        return ContentUnavailableView {
            Label(state.title, systemImage: state.systemImage)
        } description: {
            if let message = state.message(searchingGroup: searchedGroup) {
                Text(message)
            } else {
                VStack(spacing: 4) {
                    ForEach(sourcesBeingRead) { source in
                        if let progress = environment.readProgress(of: source) {
                            SourceReadProgressLine(progress: progress, sourceName: source.name)
                        }
                    }
                }
            }
        } actions: {
            switch state {
            case .searchNoMatches, .searchUnavailable:
                Button("Clear Search") {
                    environment.librarySearchText = ""
                }
                .taiyakuGlassButtonStyle(prominent: false)
            case .searchNeedsRefresh:
                refreshLibraryButton("Refresh Library")
            case .mediaFilterNoMatches, .statusFilterNoMatches:
                Button("Clear Filters") {
                    selectedStatusFilter = .all
                    selectedMediaFilter = .all
                }
                .taiyakuGlassButtonStyle(prominent: false)
            case .emptyScope(_, let canRefresh, _):
                if canRefresh {
                    refreshLibraryButton("Refresh")
                }
            case .onlyLiveSources(let source):
                if let source {
                    Button("Browse \(source.name)") {
                        environment.showInLibrary(source)
                    }
                    .taiyakuGlassButtonStyle(prominent: false)
                }
            case .readingSources:
                EmptyView()
            }
        }
        .padding(.top, 36)
        .onChange(of: state) { previous, current in
            // The tab view of the iPhone keeps the Library while another tab is shown.
            guard environment.selectedTab == .library, let title = current.announcement(after: previous) else { return }
            var announcement = AttributedString(title)
            // VoiceOver also speaks when its focus leaves the Refresh button, which goes when a read begins, and for the
            // notice of a read that failed. This waits for both and cuts neither off.
            announcement.accessibilitySpeechAnnouncementPriority = .low
            AccessibilityNotification.Announcement(announcement).post()
        }
    }

    private func refreshLibraryButton(_ title: String) -> some View {
        Button(title) {
            Task {
                await environment.refreshCurrentScope()
            }
        }
        .taiyakuGlassButtonStyle(prominent: false)
        .disabled(environment.isRefreshing)
    }

    fileprivate static func icon(for kind: SourceKind) -> String {
        CompactScopeModel.icon(for: kind)
    }
}

// MARK: - Subviews

/// Library in a window without the sidebar, where a page stays open on top of it while another tab is shown.
struct LibraryTabStack: View {
    @Environment(AppEnvironment.self) private var environment
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            LibraryView()
        }
        .onChange(of: environment.libraryShowings) {
            path = NavigationPath()
        }
    }
}

/// The pages that open on top of Library, for the first page of its stack. A page on top opens its own by these.
private struct LibraryDestinations: ViewModifier {
    let isFirstPage: Bool
    let taiyakuLibraryID: String?
    let taiyakuGroupID: String?

    func body(content: Content) -> some View {
        if isFirstPage {
            content
                .navigationDestination(for: Series.self) { series in
                    SeriesDetailView(series: series, taiyakuLibraryID: taiyakuLibraryID, taiyakuGroupID: taiyakuGroupID)
                }
                .navigationDestination(for: ServerHit.self) { hit in
                    ServerSeriesPage(hit: hit)
                }
                .navigationDestination(for: SavedSeriesDestination.self) { saved in
                    SavedSeriesPage(sourceID: saved.sourceID)
                }
                .opensOPDSFeeds()
        } else {
            content
        }
    }
}

/// The pull to refresh, on a page that has something to refresh.
private struct LibraryPull: ViewModifier {
    let isOffered: Bool
    @Environment(AppEnvironment.self) private var environment

    func body(content: Content) -> some View {
        if isOffered {
            content.refreshable { await environment.refreshCurrentScopeForPull() }
        } else {
            content
        }
    }
}

/// The saved series of a source that is browsed live.
private struct SavedSeriesPage: View {
    let sourceID: String

    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        if environment.source(id: sourceID) == nil {
            // Library would say that nothing is saved yet.
            LostSourceView(title: "Saved in Library", isRemoved: true, isSeries: false)
        } else {
            LibraryView(savedSeriesOf: sourceID)
        }
    }
}

/// The books that a server has of a series among the results of a search.
private struct ServerSeriesPage: View {
    let hit: ServerHit

    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        let source = environment.source(id: hit.sourceID)
        if case .series(let link) = hit.content, let source {
            OPDSFeedView(
                page: OPDSFeedPage(
                    environment: environment, source: source, url: link.href, series: OPDSSeriesContext(link: link),
                    isRoot: true
                ),
                initialTitle: hit.title
            )
        } else {
            LostSourceView(title: hit.title, isRemoved: source == nil, isSeries: true)
        }
    }
}

private extension EnvironmentValues {
    /// Whether a `SeriesGridTile` is as tall with a short caption or none as with one of two lines. A lazy row takes
    /// its height from its first tile, and a taller one after it would shrink its cover to fit.
    @Entry var reservesCaptionLines = false
}

@MainActor
struct SourceSearchRow<Tile: View, HitTile: View>: View {
    let row: LibrarySearch.SourceRow
    let columns: [GridItem]
    @ViewBuilder let tile: (Series) -> Tile
    @ViewBuilder let hitTile: (ServerHit) -> HitTile

    @State private var isExpanded = false
    @State private var availableWidth: CGFloat = 0
    private let tileWidth: CGFloat = 132
    private let spacing: CGFloat = 14

    var body: some View {
        let overflows = CGFloat(row.count) * (tileWidth + spacing) > availableWidth + spacing
        let canExpand = availableWidth > 0 && row.count > 1 && overflows
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label(row.source.name, systemImage: LibraryView.icon(for: row.source.kind))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                ZStack(alignment: .leading) {
                    // A server's answer often takes the number from one digit to two.
                    Text(verbatim: "00").hidden()
                    Text("\(row.count)")
                }
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                // A server's answer can also make the row long enough for the button. If the button took its room only
                // then, a long name would wrap and push the tiles down.
                if canExpand || row.source.kind != .local {
                    ZStack(alignment: .trailing) {
                        Text("Show Grid").hidden()
                        if canExpand {
                            Button(isExpanded ? "Show Row" : "Show Grid") {
                                isExpanded.toggle()
                            }
                            .accessibilityLabel(
                                isExpanded ? "Show \(row.source.name) as a row" : "Show \(row.source.name) as a grid"
                            )
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .layoutPriority(1)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
            .padding(.horizontal, 16)

            if canExpand && isExpanded {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(mainActor: row.items) { tile($0) }
                    ForEach(mainActor: row.serverHits) { hitTile($0) }
                }
                .padding(.horizontal, 16)
            } else {
                ScrollViewReader { list in
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: spacing) {
                            ForEach(mainActor: row.items) { item in
                                tile(item).frame(width: tileWidth)
                            }
                            ForEach(mainActor: row.serverHits) { hit in
                                hitTile(hit).frame(width: tileWidth)
                            }
                        }
                        .environment(\.reservesCaptionLines, true)
                        .scrollTargetLayout()
                    }
                    .contentMargins(.horizontal, 16, for: .scrollContent)
                    .scrollTargetBehavior(.viewAligned)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .onChange(of: row.query) {
                        // The best hits of the new query are at the start.
                        if let first = row.items.first?.id ?? row.serverHits.first?.id {
                            list.scrollTo(first, anchor: .leading)
                        }
                    }
                }
            }
        }
    }
}

@MainActor
struct ContinueReadingCard: View {
    let volume: Volume
    let coverURL: URL?
    let fallbackCoverURL: URL?
    let authHeader: SourceAuthorization?
    let sourceKind: SourceKind?
    let isOffline: Bool
    /// Whether the card says how far the volume is read, with the line and the place in the caption.
    let showsProgress: Bool
    let onTap: () -> Void

    private var lineFraction: Double? {
        showsProgress ? VolumeProgressFormatter.lineFraction(for: volume, editions: volume.editions) : nil
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                AuthenticatedCoverImage(
                    url: coverURL,
                    fallbackURL: fallbackCoverURL,
                    authHeader: authHeader,
                    sourceID: volume.sourceID,
                    title: volume.title,
                    author: volume.author,
                    cornerRadius: TaiyakuTheme.cardCornerRadius
                )
                .overlay {
                    if let lineFraction {
                        ReadLine(
                            fraction: lineFraction,
                            spoken: false,
                            cornerRadius: TaiyakuTheme.cardCornerRadius
                        )
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if isOffline {
                        OfflineArrow()
                    }
                }
                .frame(width: 112)

                VStack(alignment: .leading, spacing: 2) {
                    Text(volume.title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .topLeading)

                    ContinueReadingCaption(
                        captions: VolumeProgressFormatter.continueCaptions(
                            for: volume,
                            sourceKind: sourceKind,
                            showPlace: showsProgress
                        )
                    )
                }
                .frame(width: 112, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
    }
}

/// The first of `captions` that fits, on one line that takes its height with or without words, so that every card
/// in the row is as tall. VoiceOver hears the whole caption whichever is shown.
@MainActor
private struct ContinueReadingCaption: View {
    let captions: [String]

    var body: some View {
        ZStack(alignment: .leading) {
            Text(verbatim: " ")
                .hidden()
            ViewThatFits(in: .horizontal) {
                ForEach(captions, id: \.self) { caption in
                    Text(caption)
                        .lineLimit(1)
                        // Only the last is ever shown where it does not fit. It may shrink from the largest text
                        // size to about the default one, at which a number has room.
                        .minimumScaleFactor(0.25)
                }
            }
            .accessibilityLabel(captions.first ?? "")
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

/// The words for a volume or a series beside its cover. What one line cannot hold takes a second, and then shrinks, so
/// a tile's caption is whole at every text size. In a series page's list, "Completed" beside the icons at the end of
/// its row can still be cut off at the largest sizes in a narrow window.
@MainActor
struct CoverCaption: View {
    let text: String

    var body: some View {
        // The space before a "·" does not break, so that no line starts with one. A single word stays on one line,
        // because on two it would be hyphenated.
        Text(text.replacingOccurrences(of: " ·", with: "\u{00A0}·"))
            .lineLimit(text.contains(" ") ? 2 : 1)
            .multilineTextAlignment(.leading)
            .minimumScaleFactor(0.25)
            // Only the width may shrink it. A grid offers each tile the height of the tallest in the row, and a
            // caption that shrank to that would leave its cover lower than its neighbours.
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Widens a search to All and back, beside the sidebar.
struct SearchScopePicker: View {
    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        @Bindable var environment = environment
        Picker("Search in", selection: $environment.searchAllLibraries) {
            Text(environment.selectedLibraryScope.narrowedSearchTitle).tag(false)
            Text("All Libraries").tag(true)
        }
        .pickerStyle(.segmented)
        .padding(.horizontal, 16)
    }
}

/// The chips of the library's pages, in a window without the sidebar.
@MainActor
struct ScopeChipStrip: View {
    let searching: Bool

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var choice = 0

    private var activeScope: LibraryScope {
        environment.displayedLibraryScope
    }

    private func widensSearch(choosing scope: LibraryScope) -> Bool {
        CompactScopeModel.widensSearch(
            choosing: scope, isSearching: searching, selected: environment.selectedLibraryScope
        )
    }

    var body: some View {
        let chips = CompactScopeModel.build(
            sources: environment.sources,
            taiyakuLibrariesBySourceID: Dictionary(grouping: environment.taiyakuLibraries, by: \.sourceID),
            taiyakuGroupsBySourceID: Dictionary(grouping: environment.taiyakuLibraryGroups, by: \.sourceID),
            opdsLibrariesBySourceID: environment.opdsLibrariesBySourceID,
            activeScope: activeScope
        )
        ChipStrip(
            chips: chips,
            litChipID: chips.first(where: \.isLit)?.id,
            page: activeScope,
            choice: choice,
            // The first chip keeps its title in a search where All Libraries is in its menu.
            namesAllLibraries: widensSearch(choosing: .all) && chips[0].menuOptions.isEmpty
        ) { chip in
            ScopeChip(chip: chip, widensSearch: widensSearch(choosing: chip.scope), open: open)
        }
    }

    private func open(_ scope: LibraryScope) {
        let searchingAll = widensSearch(choosing: scope)
        // The covers move up and down with the chips as Continue Reading goes and comes.
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
            choice += 1
            if searchingAll {
                environment.searchAllLibraries = true
            } else {
                environment.narrowSearch(to: scope)
            }
        }
    }
}

/// A chip of the strip: a menu if it has options, and a button for its page otherwise.
@MainActor
struct ScopeChip: View {
    let chip: CompactScopeModel.Chip
    /// Whether opening its page widens a search instead, for which the only source's All has a longer name.
    let widensSearch: Bool
    let open: (LibraryScope) -> Void

    var body: some View {
        if !chip.menuOptions.isEmpty {
            Menu {
                ForEach(chip.menuOptions) { option in
                    // The system marks the chosen one at every text size. A checkmark in a label is a picture, which it
                    // leaves out at the accessibility sizes. A picker would not tell of the chosen one's being chosen
                    // again, which opens the whole source from one of its libraries.
                    Toggle(option.title, isOn: Binding(
                        get: { option.isChecked },
                        set: { _ in open(option.scope) }
                    ))
                }
            } label: {
                FilterChipLabel(
                    title: chip.name,
                    rest: chip.rest,
                    systemImage: chip.systemImage,
                    isSelected: chip.isLit,
                    showsDisclosureChevron: true,
                    maxTitleWidth: chip.titleWidthLimit,
                    spokenTitle: chip.spokenTitle
                )
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(chip.isLit ? .isSelected : [])
        } else {
            FilterChip(
                title: widensSearch ? "All Libraries" : chip.title,
                systemImage: chip.systemImage,
                isSelected: chip.isLit,
                maxTitleWidth: chip.titleWidthLimit,
                spokenTitle: chip.spokenTitle
            ) {
                open(chip.scope)
            }
        }
    }
}

@MainActor
struct FilterChip: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    var maxTitleWidth: CGFloat?
    var spokenTitle: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            FilterChipLabel(
                title: title,
                systemImage: systemImage,
                isSelected: isSelected,
                maxTitleWidth: maxTitleWidth
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spokenTitle ?? title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

@MainActor
struct FilterChipLabel: View {
    let title: String
    /// What follows the title: the open library in the chip of its source.
    var rest = ""
    let systemImage: String
    let isSelected: Bool
    var showsDisclosureChevron = false
    var maxTitleWidth: CGFloat?
    var spokenTitle: String?

    var body: some View {
        let content = HStack(spacing: 5) {
            Label {
                ChipTitle(name: title, rest: rest, maxWidth: maxTitleWidth ?? .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(spokenTitle ?? title + rest)
                    // Voice Control takes what is seen.
                    .accessibilityInputLabels([title + rest])
            } icon: {
                Image(systemName: systemImage)
            }
            if showsDisclosureChevron {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
            }
        }
        .font(.subheadline.weight(isSelected ? .semibold : .medium))
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)

        if #available(iOS 26.0, *) {
            content
                .taiyakuGlassSurface(
                    in: Capsule(),
                    role: .regularChrome,
                    interactive: true,
                    tint: isSelected ? TaiyakuTheme.accent : nil
                )
        } else {
            content
                .background(
                    isSelected ? TaiyakuTheme.accent : TaiyakuTheme.surfaceSecondary,
                    in: Capsule()
                )
                .overlay {
                    if !isSelected {
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                    }
                }
        }
    }
}

/// A chip's title on one line. The name gives way first, as only the rest says which library is open. A rest that is
/// too long all the same loses its middle, as the names of libraries can differ at either end.
struct ChipTitle: View {
    let name: String
    let rest: String
    let maxWidth: CGFloat

    var body: some View {
        if rest.isEmpty {
            CappedWidth(limit: maxWidth) {
                Text(name)
                    .lineLimit(1)
            }
        } else {
            NameGivesWayFirst(limit: maxWidth) {
                Text(name)
                    .lineLimit(1)
                Text(rest)
                    .lineLimit(1)
                    .truncationMode(.middle)
                // Measured only: the least width that the name is offered, or half the limit if that is less.
                Text(name.prefix(3) + "…")
                    .lineLimit(1)
                    .hidden()
            }
        }
    }
}

/// Gives its one child at most `limit` points of width. The chips scroll sideways, where nothing proposes a width, and
/// a `frame(maxWidth:)` offered none lets a long line run past it instead of cutting it off.
struct CappedWidth: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(line(of: subviews, in: proposal))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: line(of: subviews, in: proposal))
    }

    private func line(of subviews: Subviews, in proposal: ProposedViewSize) -> ProposedViewSize {
        subviews[0].lineProposal(within: min(proposal.width ?? limit, limit))
    }
}

private extension LayoutSubview {
    /// What to propose to a line of text so that it takes at most `limit` points and is drawn as wide as it reports.
    ///
    /// A cut line is drawn within the width it reports. For some lines, most of all Japanese and Korean ones, that is
    /// less than the cut needs, and then one more character goes and leaves a gap. So the line is cut until the cut
    /// fits its own width.
    func lineProposal(within limit: CGFloat) -> ProposedViewSize {
        func reported(_ width: CGFloat) -> CGFloat {
            sizeThatFits(ProposedViewSize(width: width, height: nil)).width
        }
        // More than a rounding error, and too little to fail a cut that needs just the width it reported.
        let hair: CGFloat = 0.0001
        guard sizeThatFits(.unspecified).width > limit + hair else { return .unspecified }
        var width = reported(limit)
        // At exactly the width it reported, a line gives the same answer without trying the cut again. Each step
        // can cost a character, and a text layout that allows for no hair asks for one every time, down to the "…".
        // With a few steps at most, such a line keeps all but its last characters.
        for _ in 0..<3 {
            let next = reported(width - hair)
            guard next < width else { break }
            width = next
        }
        return ProposedViewSize(width: width, height: nil)
    }
}

/// Sets a name and what follows it on one line of at most `limit` points. The name gives way first, but is offered at
/// least the width of the third child, which is never seen, or half of `limit` if that is less. The rest is cut only
/// when it does not fit beside that width. A name cut to it can keep fewer characters than the third child has.
struct NameGivesWayFirst: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let parts = arranged(subviews)
        return CGSize(
            width: parts.name.size.width + parts.rest.size.width,
            height: parts.baseline + max(
                parts.name.size.height - parts.name.size[.firstTextBaseline],
                parts.rest.size.height - parts.rest.size[.firstTextBaseline]
            )
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let parts = arranged(subviews)
        var x = bounds.minX
        for (subview, part) in zip(subviews, [parts.name, parts.rest]) {
            subview.place(
                at: CGPoint(x: x, y: bounds.minY + parts.baseline - part.size[.firstTextBaseline]),
                proposal: part.proposal
            )
            x += part.size.width
        }
        subviews[2].place(at: bounds.origin, proposal: .unspecified)
    }

    func explicitAlignment(
        of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
        cache: inout ()
    ) -> CGFloat? {
        guide == .firstTextBaseline ? bounds.minY + arranged(subviews).baseline : nil
    }

    private typealias Part = (size: ViewDimensions, proposal: ProposedViewSize)

    private func arranged(_ subviews: Subviews) -> (name: Part, rest: Part, baseline: CGFloat) {
        func width(_ index: Int) -> CGFloat {
            subviews[index].sizeThatFits(.unspecified).width
        }
        func part(_ index: Int, within limit: CGFloat) -> Part {
            let proposal = subviews[index].lineProposal(within: limit)
            return (subviews[index].dimensions(in: proposal), proposal)
        }
        // A few characters of a large text size can be most of the line, and the rest says which library is open.
        let floor = min(width(0), width(2), limit / 2)
        let restWidth = min(width(1), limit - floor)
        let name = part(0, within: limit - restWidth)
        let rest = part(1, within: limit - name.size.width)
        return (name, rest, max(name.size[.firstTextBaseline], rest.size[.firstTextBaseline]))
    }
}

/// The mark in a cover's corner that says the library does not have it yet.
private struct ServerCloud: View {
    var body: some View {
        Image(systemName: "cloud")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(5)
            .background(.black.opacity(0.55), in: Circle())
            .padding(4)
            .accessibilityHidden(true)
    }
}

extension ServerHit {
    /// What its tile shows, so that it has the caption and the size of a saved one's.
    var shownAsSeries: Series {
        let bookCount = switch content {
        case .series(let link): link.numberOfItems ?? 0
        case .book: 1
        }
        return Series(
            id: id, sourceID: sourceID, title: title, coverURL: coverURL,
            volumeCount: bookCount, unreadCount: bookCount, itemKind: itemKind, author: author
        )
    }
}

/// The mark in a cover's corner that says the volume can be read offline.
private struct OfflineArrow: View {
    var body: some View {
        Image(systemName: "arrow.down.circle.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white, Color.green)
            .padding(6)
    }
}

@MainActor
struct SeriesGridTile: View {
    let series: Series
    let coverURL: URL?
    let fallbackCoverURL: URL?
    let authHeader: SourceAuthorization?
    let source: Source?
    /// A standalone book's own volume, whose line the cover carries; nil for a series, which has none.
    let standaloneVolume: Volume?
    let isOffline: Bool
    /// Whether the tile says how much is read: a book's line, a series' count.
    let showsProgress: Bool
    /// The series of a book, which the tile says in place of "Book".
    var seriesName: String? = nil
    var isSelecting: Bool = false
    var isSelected: Bool = false
    /// Whether only the server has it.
    var isOnServer: Bool = false
    /// Whether it is on its way from the server to the reader.
    var isOpening: Bool = false

    @Environment(\.reservesCaptionLines) private var reservesCaptionLines

    private var lineFraction: Double? {
        guard showsProgress, let standaloneVolume else { return nil }
        return VolumeProgressFormatter.lineFraction(for: standaloneVolume, editions: standaloneVolume.editions)
    }

    var body: some View {
        let subtitle = BrowseLabelFormatter.tileSubtitle(for: series, showReadCount: showsProgress)

        VStack(alignment: .leading, spacing: 7) {
            AuthenticatedCoverImage(
                url: coverURL ?? series.coverURL,
                fallbackURL: fallbackCoverURL,
                authHeader: authHeader,
                sourceID: series.sourceID,
                title: series.title,
                author: series.author,
                cornerRadius: TaiyakuTheme.cardCornerRadius
            )
            .overlay {
                if let lineFraction {
                    ReadLine(fraction: lineFraction, spoken: true, cornerRadius: TaiyakuTheme.cardCornerRadius)
                }
            }
            .overlay {
                if isSelecting && isSelected {
                    RoundedRectangle(cornerRadius: TaiyakuTheme.cardCornerRadius)
                        .strokeBorder(TaiyakuTheme.accent, lineWidth: 2.5)
                }
            }
            .overlay {
                if isOpening {
                    ProgressView()
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(
                            .black.opacity(0.35),
                            in: RoundedRectangle(cornerRadius: TaiyakuTheme.cardCornerRadius, style: .continuous)
                        )
                }
            }
            .overlay(alignment: .topTrailing) {
                if isSelecting {
                    selectionBadge
                        .padding(6)
                } else if isOnServer {
                    ServerCloud()
                } else if isOffline {
                    OfflineArrow()
                }
            }
            .shadow(color: .black.opacity(0.12), radius: 4, y: 2)

            VStack(alignment: .leading, spacing: 3) {
                Text(series.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2, reservesSpace: true)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .topLeading)

                if let source {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Image(systemName: LibraryView.icon(for: source.kind))
                        Text(source.name)
                            .lineLimit(nil)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption.weight(.medium))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Source: \(source.name)")
                }

                if reservesCaptionLines || subtitle != nil {
                    ZStack(alignment: .topLeading) {
                        if reservesCaptionLines {
                            Text(verbatim: " ")
                                .lineLimit(2, reservesSpace: true)
                                .hidden()
                        }
                        if let seriesName {
                            // Cut off like the title above, because a long name would shrink too far to be read.
                            Text(seriesName)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if let subtitle {
                            CoverCaption(text: subtitle)
                        }
                    }
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var selectionBadge: some View {
        if isSelected {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, TaiyakuTheme.accent)
                .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "circle")
                .font(.title3)
                .foregroundStyle(.white)
                .background(Color.black.opacity(0.28), in: Circle())
                .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                .accessibilityHidden(true)
        }
    }
}

/// Takes a page that is scrolled down back to its top when the results of another query or another library come, because
/// the best are there. Another answer to the same search leaves the page where it is.
private struct SearchedPageTop: ViewModifier {
    /// Marks the content of the scroll view.
    static let contentID = "library-page"

    struct Results: Equatable {
        /// The query that found them, and empty while there are none.
        let query: String
        let scope: LibraryScope
    }

    /// What the page shows, and nil while it shows no search.
    let results: Results?
    let isScrolledDown: () -> Bool

    func body(content: Content) -> some View {
        ScrollViewReader { page in
            content.onChange(of: results) {
                if let results, !results.query.isEmpty, isScrolledDown() {
                    page.scrollTo(Self.contentID, anchor: .top)
                }
            }
        }
    }
}

/// Library's search field, for a page that has one. Pages that have one share this branch, so that the field stays as
/// it is between them and does not flicker (O1026).
private struct LibrarySearchField: ViewModifier {
    let isShown: Bool
    let prompt: String
    /// As for `LibrarySearchBarLink`.
    let announcement: String
    @Binding var text: String
    /// As for `LibrarySearchBarLink`.
    let searchedQuery: String?
    let isPageBlank: Bool

    func body(content: Content) -> some View {
        if isShown {
            content
                .searchable(
                    text: $text,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: prompt
                )
                .background(LibrarySearchBarLink(
                    text: text, searchedQuery: searchedQuery, isPageBlank: isPageBlank, announcement: announcement
                ))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        } else {
            content
        }
    }
}

/// What Library does to its search field that `.searchable` cannot: it keeps the text, and tells that a search is slow.
struct LibrarySearchBarLink: View {
    /// How long a search lasts after its last letter, or after its first results on a blank page, before the field tells of
    /// it. Most end sooner.
    static let delay: Duration = .milliseconds(800)
    /// How long the field goes on telling after a search has ended, so that the next letter does not make it blink.
    static let linger: Duration = .seconds(1)

    let text: String
    /// The query that waits for an answer, and nil when none does.
    let searchedQuery: String?
    /// Whether the page is blank and so has an indicator of its own.
    let isPageBlank: Bool
    /// What is said when the search is slow.
    var announcement = "Searching Library…"
    @State private var isSlow = false

    var body: some View {
        LibrarySearchBarSyncer(text: text, showsIndicator: isSlow && !text.isEmpty && !isPageBlank)
            .onChange(of: text.isEmpty || isPageBlank) {
                // A search that is cleared ends the telling too, and so does a blank page. The next one waits its own time.
                isSlow = false
            }
            .onChange(of: isSlow) {
                // The spinner has no words of its own.
                if isSlow, !text.isEmpty {
                    AccessibilityNotification.Announcement(announcement).post()
                }
            }
            .task(id: searchedQuery) {
                let isSearching = searchedQuery != nil
                guard isSlow != isSearching else { return }
                try? await Task.sleep(for: isSearching ? Self.delay : Self.linger)
                if !Task.isCancelled {
                    isSlow = isSearching
                }
            }
    }
}

/// Restores a non-empty query into a freshly attached `UISearchBar` when SwiftUI mounts `.searchable` with an existing
/// binding value, and puts a loading indicator in place of the bar's magnifying glass.
private struct LibrarySearchBarSyncer: UIViewControllerRepresentable {
    let text: String
    let showsIndicator: Bool

    func makeUIViewController(context: Context) -> Controller {
        Controller(queryText: text)
    }

    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.queryText = text
        uiViewController.handleTextUpdate()
        uiViewController.showIndicator(showsIndicator)
    }

    /// Takes exactly the magnifying glass's room, so that the text beside it does not move.
    private final class Indicator: UIView {
        let glass: UIView?
        private let spinner = UIActivityIndicatorView(style: .medium)

        init(inPlaceOf glass: UIView?) {
            self.glass = glass
            super.init(frame: CGRect(origin: .zero, size: glass?.bounds.size ?? CGSize(width: 20, height: 20)))
            spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
            spinner.startAnimating()
            addSubview(spinner)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override var intrinsicContentSize: CGSize { bounds.size }
        override func sizeThatFits(_ size: CGSize) -> CGSize { bounds.size }
    }

    @MainActor
    final class Controller: UIViewController {
        var queryText: String
        private var lastSyncedText: String?
        private var pendingAppearanceSync = true
        private var showsIndicator = false

        init(queryText: String) {
            self.queryText = queryText
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func loadView() {
            let emptyView = UIView()
            emptyView.isUserInteractionEnabled = false
            emptyView.isHidden = true
            view = emptyView
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            pendingAppearanceSync = true
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            pendingAppearanceSync = true
            syncOnAppear()
            DispatchQueue.main.async { [weak self] in
                self?.syncOnAppear()
            }
        }

        func handleTextUpdate() {
            if !queryText.isEmpty, queryText != lastSyncedText {
                lastSyncedText = nil
            }
            if pendingAppearanceSync {
                syncOnAppear()
            } else if queryText.isEmpty {
                clearSyncedTextIfNeeded()
            }
        }

        func showIndicator(_ isShown: Bool) {
            showsIndicator = isShown
            guard let field = findSearchBar()?.searchTextField else { return }
            let indicator = field.leftView as? Indicator
            if isShown, indicator == nil {
                field.leftView = Indicator(inPlaceOf: field.leftView)
            } else if !isShown, let indicator {
                field.leftView = indicator.glass
            }
        }

        private func syncOnAppear() {
            guard view.window != nil, let searchBar = findSearchBar() else { return }
            pendingAppearanceSync = false
            showIndicator(showsIndicator)
            let isEditing = searchBar.isFirstResponder || searchBar.searchTextField.isFirstResponder
            let hasMarkedText = searchBar.searchTextField.markedTextRange != nil
            if let target = LibrarySearchBarSync.targetText(
                query: queryText,
                displayedText: searchBar.text,
                isEditing: isEditing,
                hasMarkedText: hasMarkedText,
                lastSyncedText: lastSyncedText
            ) {
                searchBar.text = target
                lastSyncedText = target.isEmpty ? nil : target
            }
        }

        private func clearSyncedTextIfNeeded() {
            guard let searchBar = findSearchBar() else { return }
            let isEditing = searchBar.isFirstResponder || searchBar.searchTextField.isFirstResponder
            let hasMarkedText = searchBar.searchTextField.markedTextRange != nil
            if let target = LibrarySearchBarSync.targetText(
                query: queryText,
                displayedText: searchBar.text,
                isEditing: isEditing,
                hasMarkedText: hasMarkedText,
                lastSyncedText: lastSyncedText
            ) {
                searchBar.text = target
                lastSyncedText = nil
            }
        }

        private func findSearchBar() -> UISearchBar? {
            var current: UIViewController? = self
            while let candidate = current {
                if let searchBar = candidate.navigationItem.searchController?.searchBar {
                    return searchBar
                }
                current = candidate.parent
            }
            if let top = navigationController?.topViewController,
               let searchBar = top.navigationItem.searchController?.searchBar {
                return searchBar
            }
            return navigationController?.viewControllers.first?.navigationItem.searchController?.searchBar
        }
    }
}

/// A size of the screen and of the text, for which the title of the screen has one height at its largest.
private struct TitledScreen: Hashable {
    let width: CGFloat
    let textSize: DynamicTypeSize
}

/// Puts its content into a scroll view where it does not fit under the title of the screen at its largest, and only there.
///
/// A pull or a search makes the title small, which gives the content more room for a while. If the scroll view went and came
/// with that, the content would jump under the finger, or stand too low with its end under the tab bar.
private struct ScrollsWhereTooHigh<Content: View>: View {
    @Binding var largestTitles: [TitledScreen: CGFloat]
    @ViewBuilder let content: Content
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        GeometryReader { geometry in
            let title = geometry.safeAreaInsets.top
            let screen = TitledScreen(width: geometry.size.width, textSize: textSize)
            let largest = max(title, largestTitles[screen] ?? 0)
            ViewThatFits(in: .vertical) {
                content.padding(.top, largest - title)
                ScrollView { content }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .onGeometryChange(for: [TitledScreen: CGFloat].self) { _ in [screen: largest] } action: {
                largestTitles.merge($0, uniquingKeysWith: max)
            }
        }
    }
}
#endif
