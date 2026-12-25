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
            return serverPlaceWords(for: volume, editions: volume.editions)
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
        guard !items.isEmpty else { return "" }
        if items.allSatisfy({ $0.itemKind == .book }) {
            return items.count == 1 ? "1 book" : "\(items.count) books"
        }
        if items.allSatisfy({ $0.itemKind == .series }) {
            return "\(items.count) series"
        }
        return items.count == 1 ? "1 item" : "\(items.count) items"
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
        case .searchNoMatches, .searchUnavailable, .searchNeedsRefresh, .emptyScope, .readingSources:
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
        case .emptyScope:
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
        case .emptyScope, .readingSources:
            return "book.closed"
        }
    }

    /// It is `nil` while sources are being read, because their lines stand in its place.
    public var message: String? {
        switch self {
        case .searchNoMatches(let query):
            return "No items match “\(query)”."
        case .searchUnavailable(let query):
            return "No available items match “\(query)”."
        case .searchNeedsRefresh:
            return "The server found matches that aren’t in the app’s library yet."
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

        let emptyState: LibraryEmptyState? = filteredSeries.isEmpty
            ? LibraryEmptyState.resolve(
                searchText: "",
                activeScope: scope,
                showMediaFilterChips: showMediaChips,
                selectedMediaFilter: mediaFilter,
                selectedStatusFilter: statusFilter,
                canRefreshScope: canRefreshScope
            )
            : nil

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

/// Pure model for the compact iPhone scope chip strip, collapsing multi-library OPDS sources
/// into a single source chip backed by a native `Menu`.
public enum CompactScopeModel: Sendable {
    public struct MenuOption: Identifiable, Hashable, Sendable {
        public let id: String
        public let title: String
        public let scope: LibraryScope
    }

    public enum ScopeMatch: Hashable, Sendable {
        case exact(LibraryScope)
        case sourceOrLibrary(sourceID: String)
        case group(sourceID: String, groupID: String, libraryIDs: Set<String>)
    }

    /// A group chip's title in the two parts that give way differently in a narrow chip.
    public struct GroupTitle: Hashable, Sendable {
        public let name: String
        /// What follows the name, empty when nothing does: the open library, the server, or both.
        public let rest: String
    }

    public struct Chip: Identifiable, Hashable, Sendable {
        public let id: String
        public let title: String
        public let systemImage: String
        public let scope: LibraryScope
        public let menuOptions: [MenuOption]
        public let matchesActiveScope: ScopeMatch
        public var groupTitle: GroupTitle? = nil
        /// What VoiceOver says for the title, where that alone does not tell the chip from another.
        var spokenTitle: String? = nil
        /// A page without a chip of its own that shows what this chip's page does.
        var samePage: LibraryScope? = nil

        /// A group's name can run to a hundred characters, which would leave its chip no room beside the others.
        var titleWidthLimit: CGFloat? {
            if case .group = matchesActiveScope { 220 } else { nil }
        }

        public func isSelected(for activeScope: LibraryScope) -> Bool {
            if activeScope == samePage { return true }
            switch matchesActiveScope {
            case .exact(let scope):
                return activeScope == scope
            case .sourceOrLibrary(let sourceID):
                switch activeScope {
                case .source(let id), .opdsLibrary(let id, _):
                    return id == sourceID
                case .all, .taiyakuLibrary, .taiyakuGroup:
                    return false
                }
            case .group(let sourceID, let groupID, let libraryIDs):
                switch activeScope {
                case .taiyakuGroup(let id, let group):
                    return id == sourceID && group == groupID
                case .taiyakuLibrary(let id, let library):
                    return id == sourceID && libraryIDs.contains(library)
                case .all, .opdsLibrary, .source:
                    return false
                }
            }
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

    public static func build(
        sources: [Source],
        taiyakuLibrariesBySourceID: [String: [TaiyakuLibrary]],
        taiyakuGroupsBySourceID: [String: [TaiyakuLibraryGroup]],
        opdsLibrariesBySourceID: [String: [OPDSLibrary]],
        activeScope: LibraryScope
    ) -> [Chip] {
        var entriesBySourceID: [String: [TaiyakuLibraryEntry]] = [:]
        var sourceIDsByChipName: [String: Set<String>] = [:]
        for source in sources where source.kind == .taiyaku {
            let entries = TaiyakuLibraryLayout.entries(
                libraries: taiyakuLibrariesBySourceID[source.id] ?? [],
                groups: taiyakuGroupsBySourceID[source.id] ?? [],
                keepingEmptyGroups: false
            )
            entriesBySourceID[source.id] = entries
            for entry in entries {
                let name = switch entry {
                case .group(let group, _): group.name
                case .library(let library): library.name
                }
                sourceIDsByChipName[name.lowercased(), default: []].insert(source.id)
            }
        }
        // Two servers can give their chips one name, and nothing else on a chip tells them apart.
        func serverSuffix(_ name: String, of source: Source) -> String {
            (sourceIDsByChipName[name.lowercased()]?.count ?? 0) > 1 ? " (\(source.name))" : ""
        }

        var chips: [Chip] = [
            Chip(
                id: "scope:all",
                title: "All",
                systemImage: "square.grid.2x2",
                scope: .all,
                menuOptions: [],
                matchesActiveScope: .exact(.all)
            ),
        ]

        for source in sources {
            if source.kind == .taiyaku {
                let entries = entriesBySourceID[source.id] ?? []
                if !entries.isEmpty {
                    // The page of a server with one library is that library's, and the only source's is All.
                    let hasOneLibrary = taiyakuLibrariesBySourceID[source.id]?.count == 1
                    if !hasOneLibrary, sources.count > 1 {
                        chips.append(sourceChip(source))
                    }
                    let samePage = hasOneLibrary ? LibraryScope.source(sourceID: source.id) : nil
                    for entry in entries {
                        switch entry {
                        case .library(let library):
                            let scope = LibraryScope.taiyakuLibrary(sourceID: source.id, libraryID: library.id)
                            chips.append(
                                Chip(
                                    id: "scope:taiyaku:\(source.id):\(library.id)",
                                    title: library.name + serverSuffix(library.name, of: source),
                                    systemImage: "books.vertical.fill",
                                    scope: scope,
                                    menuOptions: [],
                                    matchesActiveScope: .exact(scope),
                                    samePage: samePage
                                )
                            )
                        case .group(let group, let libraries):
                            chips.append(
                                groupChip(
                                    group,
                                    libraries: libraries,
                                    activeScope: activeScope,
                                    serverSuffix: serverSuffix(group.name, of: source),
                                    samePage: samePage
                                )
                            )
                        }
                    }
                    continue
                }
            } else if source.kind == .opds {
                let libraries = opdsLibrariesBySourceID[source.id] ?? []
                if libraries.count >= 2 {
                    let selectedLibraryName: String?
                    if case .opdsLibrary(let activeSourceID, let activeLibraryID) = activeScope,
                       activeSourceID == source.id
                    {
                        selectedLibraryName = libraries.first { $0.id == activeLibraryID }?.name
                    } else {
                        selectedLibraryName = nil
                    }
                    let chipTitle = selectedLibraryName.map { "\(source.name) · \($0)" } ?? source.name
                    let options = [
                        MenuOption(
                            id: "scope:opds:\(source.id):all",
                            title: "All in \(source.name)",
                            scope: .source(sourceID: source.id)
                        ),
                    ] + libraries.map { library in
                        MenuOption(
                            id: "scope:opds:\(source.id):\(library.id)",
                            title: library.name,
                            scope: .opdsLibrary(sourceID: source.id, libraryID: library.id)
                        )
                    }
                    chips.append(
                        Chip(
                            id: "scope:opds:\(source.id)",
                            title: chipTitle,
                            systemImage: icon(for: .opds),
                            scope: .source(sourceID: source.id),
                            menuOptions: options,
                            matchesActiveScope: .sourceOrLibrary(sourceID: source.id)
                        )
                    )
                    continue
                }
            }
            var chip = sourceChip(source)
            // Of the libraries of an OPDS source one can be left, and its page still open.
            chip.samePage = opdsLibrariesBySourceID[source.id]?.first.map {
                .opdsLibrary(sourceID: source.id, libraryID: $0.id)
            }
            chips.append(chip)
        }

        return chips
    }

    private static func sourceChip(_ source: Source) -> Chip {
        let scope = LibraryScope.source(sourceID: source.id)
        // A server and one of its libraries can have one name, and their chips stand side by side.
        let isServer = source.kind == .taiyaku
        return Chip(
            id: "scope:source:\(source.id)",
            title: source.name,
            systemImage: icon(for: source.kind),
            scope: scope,
            menuOptions: [],
            matchesActiveScope: .exact(scope),
            spokenTitle: isServer ? "\(source.name), all libraries" : nil
        )
    }

    private static func groupChip(
        _ group: TaiyakuLibraryGroup,
        libraries: [TaiyakuLibrary],
        activeScope: LibraryScope,
        serverSuffix: String,
        samePage: LibraryScope?
    ) -> Chip {
        var rest = ""
        if case .taiyakuLibrary(let sourceID, let libraryID) = activeScope, sourceID == group.sourceID,
           let open = libraries.first(where: { $0.id == libraryID })
        {
            rest = " · \(open.name)"
        }
        rest += serverSuffix
        let scope = LibraryScope.taiyakuGroup(sourceID: group.sourceID, groupID: group.id)
        let options = [MenuOption(id: "scope:taiyaku-group:\(group.id):all", title: "All in \(group.name)", scope: scope)]
            + libraries.map { library in
                MenuOption(
                    id: "scope:taiyaku-group:\(group.id):\(library.id)",
                    title: library.name,
                    scope: .taiyakuLibrary(sourceID: library.sourceID, libraryID: library.id)
                )
            }
        return Chip(
            id: "scope:taiyaku-group:\(group.id)",
            title: group.name + rest,
            systemImage: "rectangle.stack.fill",
            scope: scope,
            menuOptions: options,
            matchesActiveScope: .group(
                sourceID: group.sourceID, groupID: group.id, libraryIDs: Set(libraries.map(\.id))
            ),
            groupTitle: GroupTitle(name: group.name, rest: rest),
            samePage: samePage
        )
    }
}

#if canImport(UIKit)
import DownloadEngine
import SwiftUI
import TaiyakuDesign
import UIKit

/// Cover-first editorial library view featuring a Continue Reading shelf, library-scoped filter chips,
/// media-type chips, and an adaptive grid of series and standalone book tiles.
@MainActor
public struct LibraryView: View {
    private struct BookPickerRequest: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String?
        let options: [EditionPickerOption]
        let mode: EditionPickerSheet.Mode
        let series: Series
        let volume: Volume
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(AppEnvironment.self) private var environment

    @State private var selectedMediaFilter: LibraryMediaFilter = .all
    @State private var selectedStatusFilter: LibraryStatusFilter = .all
    @State private var bookPickerRequest: BookPickerRequest?
    @State private var activeBookModalID: UUID?
    @State private var isSelectingLocalImports = false
    @State private var selectedLocalSeriesIDs: Set<String> = []
    @State private var pendingLocalDeleteConfirmation: LocalImportDeleteConfirmation?
    @State private var localDeleteAlertModalID: UUID?
    /// Whether the list of the refresh button is open.
    @State private var isReadListOpen = false
    @State private var readListModalID: UUID?

    private let gridColumns = [
        GridItem(.adaptive(minimum: 122, maximum: 172), spacing: 14, alignment: .top),
    ]

    public init() {}

    private var usesPadLayout: Bool {
        TaiyakuChromeMetrics.usesPadLayout(
            isRegularWidth: horizontalSizeClass == .regular,
            isRegularHeight: verticalSizeClass == .regular
        )
    }

    private var activeScope: LibraryScope {
        environment.displayedLibraryScope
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
        switch environment.selectedLibraryScope {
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
        usesPadLayout ? activeScopeTitle : "Library"
    }

    private var isViewingLocalScope: Bool {
        guard case .source(let id) = activeScope else { return false }
        return environment.source(id: id)?.kind == .local
    }

    private var canRefreshCurrentScope: Bool {
        switch activeScope {
        case .all:
            return environment.sources.contains { $0.kind != .local }
        case .taiyakuLibrary(let sourceID, _), .taiyakuGroup(let sourceID, _), .opdsLibrary(let sourceID, _),
             .source(let sourceID):
            guard let source = environment.source(id: sourceID) else { return false }
            return source.kind != .local
        }
    }

    public var body: some View {
        @Bindable var environment = environment
        let request = environment.librarySearchRequest
        let snapshot = request.query.isEmpty ? buildSnapshot() : nil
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

        Group {
            if snapshot != nil && environment.sources.isEmpty && environment.series.isEmpty {
                emptyNoSourcesView
            } else {
                libraryScrollView(
                    snapshot: snapshot,
                    request: request,
                    isSelecting: isCurrentlySelecting
                )
            }
        }
        .navigationTitle(navigationTitleText)
        .navigationDestination(for: Series.self) { series in
            SeriesDetailView(
                series: series,
                taiyakuLibraryID: activeTaiyakuLibraryID,
                taiyakuGroupID: activeTaiyakuGroupID
            )
        }
        .searchable(
            text: $environment.librarySearchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search library"
        )
        .background(LibrarySearchBarTextSync(text: environment.librarySearchText))
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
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
            } else {
                if controls.showsSortAndFilterMenu {
                    ToolbarItem(placement: .topBarTrailing) {
                        sortAndFilterMenu(controls: controls)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    LibraryRefreshButton(canRefreshScope: canRefreshCurrentScope, isListOpen: $isReadListOpen)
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
            item: $bookPickerRequest,
            activeModalID: $activeBookModalID,
            environment: environment
        ) { request in
            EditionPickerSheet(
                title: request.title,
                subtitle: request.subtitle,
                options: request.options,
                mode: request.mode,
                onConfirmDownload: { selectedKeys in
                    enqueueSelectedBookKeys(selectedKeys, for: request.volume)
                },
                onSelectForReader: { selectedKey in
                    environment.openStandaloneBook(series: request.series, editionKey: selectedKey)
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
        }
        .onChange(of: isViewingLocalScope) { _, isLocal in
            // Local Imports has no refresh button, so nothing else would close its list.
            if isLocal { isReadListOpen = false }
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
            })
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
        @Bindable var environment = environment
        let showCompactScopeBar = !usesPadLayout && !environment.sources.isEmpty

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                ForEach(environment.refreshNotices(for: activeScope)) { notice in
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
                    Picker("Search in", selection: $environment.searchAllLibraries) {
                        Text(environment.selectedLibraryScope.narrowedSearchTitle).tag(false)
                        Text("All Libraries").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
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
        }
        .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
        .refreshable {
            await environment.refreshCurrentScopeForPull()
        }
        .onChange(of: environment.refreshNotices(for: activeScope)) { _, current in
            let notices = environment.takeNoticesToAnnounce(of: current)
            if !notices.isEmpty {
                // One for all, because VoiceOver breaks off an announcement when the next one comes.
                let text = notices.map { "\($0.title). \($0.message)" }.joined(separator: " ")
                AccessibilityNotification.Announcement(text).post()
            }
        }
    }

    @ViewBuilder
    private func searchResults(for request: LibrarySearch.Request) -> some View {
        let result = environment.librarySearch.presentation(for: request)
        if result.isSearching {
            if result.items.isEmpty {
                ProgressView("Searching Library…")
                    .frame(maxWidth: .infinity)
                    .containerRelativeFrame(.vertical) { height, _ in
                        max(height * 0.65, 220)
                    }
            } else {
                ProgressView("Searching Library…")
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            }
        }
        if !result.isSearching && result.isIncomplete {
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
        if !result.items.isEmpty {
            if let rows = result.sourceRows(scope: request.scope, sources: environment.sources) {
                ForEach(rows) { row in
                    SourceSearchRow(row: row, columns: gridColumns) { item in
                        libraryTile(item, source: nil)
                            .accessibilityHint("Source: \(row.source.name)")
                    }
                }
                .id(request.query)
            } else {
                seriesGridSection(items: result.items, heading: "Search Results", isSelecting: false)
            }
        } else if let state = result.emptyState(query: request.query) {
            emptyView(state)
        }
    }

    // MARK: - Continue Reading

    private func continueReadingSection(volumes: [Volume]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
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
                    ForEach(volumes) { volume in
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
                    }
                }
                .padding(.horizontal, 16)
            }
        }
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

    private func seriesGridSection(items: [Series], heading: String, isSelecting: Bool) -> some View {
        let countSummary = BrowseLabelFormatter.gridCountSummary(for: items)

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
                ForEach(items) { item in
                    libraryTile(item, source: environment.gridSource(for: item), isSelecting: isSelecting)
                }
            }
            .padding(.horizontal, 16)
        }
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

        Button {
            environment.openStandaloneBook(series: item)
        } label: {
            Label(volume?.isInProgress == true ? "Continue Reading" : "Read", systemImage: "book.fill")
        }

        if let volume {
            if editions.count > 1 {
                Button {
                    presentBookEditionReaderPicker(for: item, volume: volume, editions: editions)
                } label: {
                    Label("Choose Edition", systemImage: "books.vertical")
                }
            }

            let downloadable = editions.filter {
                !environment.isEditionAvailableOffline(volume: volume, edition: $0)
            }
            if canDownloadRemote && !downloadable.isEmpty {
                Button {
                    requestStandaloneBookDownload(series: item, volume: volume, editions: editions)
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                }
            }

            let downloaded = editions.filter { $0.downloadState.isCompleted }
            if !downloaded.isEmpty {
                Button(role: .destructive) {
                    for edition in downloaded {
                        try? environment.deleteDownload(
                            sourceID: volume.sourceID,
                            volumeID: volume.id,
                            editionKey: edition.key
                        )
                    }
                } label: {
                    Label("Remove Download", systemImage: "trash")
                }
            }

            Divider()

            if !volume.isFinished {
                Button {
                    environment.markVolume(volume, completed: true)
                } label: {
                    Label("Mark as Read", systemImage: "checkmark.circle")
                }
            }
            if volume.canMarkUnread {
                Button {
                    environment.markVolume(volume, completed: false)
                } label: {
                    Label("Mark as Unread", systemImage: "circle")
                }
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

    private func presentBookEditionReaderPicker(for item: Series, volume: Volume, editions: [Edition]) {
        let options = editions.map { edition in
            EditionPickerOption(
                key: edition.key,
                label: edition.label,
                subtitle: editionOptionSubtitle(for: edition),
                isDefault: edition.isDefault,
                isDownloaded: environment.isEditionAvailableOffline(volume: volume, edition: edition)
            )
        }
        bookPickerRequest = BookPickerRequest(
            title: item.title,
            subtitle: "Choose an edition to read.",
            options: options,
            mode: .openReader(activeEditionKey: volume.progress?.editionKey),
            series: item,
            volume: volume
        )
    }

    private func requestStandaloneBookDownload(series: Series, volume: Volume, editions: [Edition]) {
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
            bookPickerRequest = BookPickerRequest(
                title: series.title,
                subtitle: "Choose which edition(s) to download for offline reading.",
                options: options,
                mode: .download,
                series: series,
                volume: volume
            )
        }
    }

    private func enqueueSelectedBookKeys(_ selectedKeys: [String], for volume: Volume) {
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
        .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
    }

    private func emptyView(_ state: LibraryEmptyState) -> some View {
        // Asked here and not for the snapshot, so that a library with series is not drawn again for each read.
        let sourcesBeingRead = environment.sourcesBeingRead(in: activeScope)
        let state = state.whileReading(sourcesBeingRead.map(\.name))
        return ContentUnavailableView {
            Label(state.title, systemImage: state.systemImage)
        } description: {
            if let message = state.message {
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

private extension EnvironmentValues {
    /// Whether a `SeriesGridTile` is as tall with a short caption or none as with one of two lines. A lazy row takes
    /// its height from its first tile, and a taller one after it would shrink its cover to fit.
    @Entry var reservesCaptionLines = false
}

@MainActor
struct SourceSearchRow<Tile: View>: View {
    let row: LibrarySearch.SourceRow
    let columns: [GridItem]
    @ViewBuilder let tile: (Series) -> Tile

    @State private var isExpanded = false
    @State private var availableWidth: CGFloat = 0
    private let tileWidth: CGFloat = 132
    private let spacing: CGFloat = 14

    var body: some View {
        let overflows = CGFloat(row.items.count) * (tileWidth + spacing) > availableWidth + spacing
        let canExpand = availableWidth > 0 && row.items.count > 1 && overflows
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label(row.source.name, systemImage: LibraryView.icon(for: row.source.kind))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text("\(row.items.count)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if canExpand {
                    Button(isExpanded ? "Show Row" : "Show Grid") {
                        isExpanded.toggle()
                    }
                    .font(.subheadline.weight(.medium))
                    .layoutPriority(1)
                    .accessibilityLabel(isExpanded ? "Show \(row.source.name) as a row" : "Show \(row.source.name) as a grid")
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
            .padding(.horizontal, 16)

            if canExpand && isExpanded {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(row.items) { tile($0) }
                }
                .padding(.horizontal, 16)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: spacing) {
                        ForEach(row.items) { item in
                            tile(item).frame(width: tileWidth)
                        }
                    }
                    .environment(\.reservesCaptionLines, true)
                    .scrollTargetLayout()
                }
                .contentMargins(.horizontal, 16, for: .scrollContent)
                .scrollTargetBehavior(.viewAligned)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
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

/// The chips of the library's pages, in a window without the sidebar.
@MainActor
private struct ScopeChipStrip: View {
    let searching: Bool

    @Environment(AppEnvironment.self) private var environment
    @State private var choice = 0

    private var activeScope: LibraryScope {
        environment.displayedLibraryScope
    }

    /// Whether All widens a search of the open page instead of leaving it.
    private var expandsSearch: Bool {
        searching && environment.selectedLibraryScope != .all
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
            litChipID: chips.first { $0.isSelected(for: activeScope) }?.id,
            page: activeScope,
            choice: choice,
            namesAllLibraries: expandsSearch
        ) { chip in
            chipButton(chip)
        }
    }

    private func open(_ scope: LibraryScope, searchingAll: Bool = false) {
        withAnimation(.easeInOut(duration: 0.15)) {
            choice += 1
            environment.searchAllLibraries = searchingAll
            if !searchingAll {
                environment.selectedLibraryScope = scope
            }
        }
    }

    @ViewBuilder
    private func chipButton(_ chip: CompactScopeModel.Chip) -> some View {
        let isSelected = chip.isSelected(for: activeScope)
        if !chip.menuOptions.isEmpty {
            Menu {
                ForEach(chip.menuOptions) { option in
                    Button {
                        open(option.scope)
                    } label: {
                        if activeScope == option.scope {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
            } label: {
                FilterChipLabel(
                    title: chip.title,
                    systemImage: chip.systemImage,
                    isSelected: isSelected,
                    showsDisclosureChevron: true,
                    maxTitleWidth: chip.titleWidthLimit,
                    groupTitle: chip.groupTitle
                )
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        } else {
            let expandsSearch = expandsSearch && chip.scope == .all
            FilterChip(
                title: expandsSearch ? "All Libraries" : chip.title,
                systemImage: chip.systemImage,
                isSelected: isSelected,
                spokenTitle: chip.spokenTitle
            ) {
                open(chip.scope, searchingAll: expandsSearch)
            }
        }
    }
}

@MainActor
private struct FilterChip: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    var spokenTitle: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            FilterChipLabel(
                title: title,
                systemImage: systemImage,
                isSelected: isSelected
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(spokenTitle ?? title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

@MainActor
private struct FilterChipLabel: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    var showsDisclosureChevron = false
    var maxTitleWidth: CGFloat?
    var groupTitle: CompactScopeModel.GroupTitle?

    var body: some View {
        let content = HStack(spacing: 5) {
            Label {
                if let groupTitle, let maxTitleWidth, !groupTitle.rest.isEmpty {
                    NameGivesWayFirst(limit: maxTitleWidth) {
                        Text(groupTitle.name)
                            .lineLimit(1)
                        Text(groupTitle.rest)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        // Measured only: the least width that the name is offered, or half the limit if that is less.
                        Text(groupTitle.name.prefix(3) + "…")
                            .lineLimit(1)
                            .hidden()
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(title)
                } else {
                    CappedWidth(limit: maxTitleWidth ?? .infinity) {
                        Text(title)
                            .lineLimit(1)
                    }
                }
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
        // A few characters of a large text size can be most of the line, and the rest is what tells chips apart.
        let floor = min(width(0), width(2), limit / 2)
        let restWidth = min(width(1), limit - floor)
        let name = part(0, within: limit - restWidth)
        let rest = part(1, within: limit - name.size.width)
        return (name, rest, max(name.size[.firstTextBaseline], rest.size[.firstTextBaseline]))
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
    var isSelecting: Bool = false
    var isSelected: Bool = false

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
            .overlay(alignment: .topTrailing) {
                if isSelecting {
                    selectionBadge
                        .padding(6)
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
                        if let subtitle {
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

/// Restores a non-empty query into a freshly attached `UISearchBar` when SwiftUI mounts `.searchable` with an existing binding value.
private struct LibrarySearchBarTextSync: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> Controller {
        Controller(queryText: text)
    }

    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.queryText = text
        uiViewController.handleTextUpdate()
    }

    @MainActor
    final class Controller: UIViewController {
        var queryText: String
        private var lastSyncedText: String?
        private var pendingAppearanceSync = true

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

        private func syncOnAppear() {
            guard view.window != nil, let searchBar = findSearchBar() else { return }
            pendingAppearanceSync = false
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
#endif
