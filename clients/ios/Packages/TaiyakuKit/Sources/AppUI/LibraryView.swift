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
        case .manga: return "Manga"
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
        case .manga: return "Manga"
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
    public static func progressFraction(for volume: Volume) -> Double {
        guard let progress = volume.progress else { return 0 }
        let isBook = LibraryMediaClassifier.effectiveMediaKind(for: volume) == .epub
        return progressFraction(for: progress, isBook: isBook)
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
        if progress.isCompleted {
            return "100%"
        }
        if let bookProgress = progress.bookLocator?.bookProgress, bookProgress.isFinite {
            let pct = Int((min(max(bookProgress, 0.0), 1.0) * 100.0).rounded())
            return "\(pct)%"
        }
        if progress.totalPages > 0 {
            let pct = Int((progressFraction(for: progress, isBook: true) * 100.0).rounded())
            return "\(pct)%"
        }
        return progress.pageIndex == 0 ? "0%" : nil
    }

    public static func continueReadingCaption(for volume: Volume) -> String {
        guard let progress = volume.progress else { return "" }
        if LibraryMediaClassifier.effectiveMediaKind(for: volume) == .epub {
            return bookProgressPercentText(for: progress) ?? ""
        }
        if progress.totalPages > 0 {
            return "p. \(progress.pageIndex + 1) / \(progress.totalPages)"
        }
        return "p. \(progress.pageIndex + 1)"
    }

    public static func seriesVolumeSubtitle(for volume: Volume, editions: [Edition]) -> String? {
        if let progress = volume.progress {
            if progress.isCompleted {
                return "Completed"
            }
            if LibraryMediaClassifier.isBookProgress(volume: volume, progress: progress, editions: editions) {
                return bookProgressPercentText(for: progress)
            }
            if progress.totalPages > 0 {
                return "p. \(progress.pageIndex + 1) / \(progress.totalPages)"
            }
            return "p. \(progress.pageIndex + 1)"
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

/// Canonical browse labels shared between Taiyaku web and iOS (`docs/contracts/browse-terminology.json`).
public enum BrowseLabelFormatter: Sendable {
    public static let sidebarHeading = "Libraries"

    public static func tileSubtitle(for series: Series) -> String? {
        switch series.itemKind {
        case .book:
            return series.editionCount > 1 ? "\(series.editionCount) editions" : "Book"
        case .series:
            guard series.volumeCount > 0 else { return nil }
            return series.volumeCount == 1 ? "1 volume" : "\(series.volumeCount) volumes"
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

/// Pure empty-state model separating active search/media filters from an empty library or source.
public enum LibraryEmptyState: Equatable, Sendable {
    case searchNoMatches(query: String)
    case mediaFilterNoMatches
    case emptyScope(isAllLibraries: Bool, canRefresh: Bool)

    public static func resolve(
        searchText: String,
        activeScope: LibraryScope,
        showMediaFilterChips: Bool,
        selectedMediaFilter: LibraryMediaFilter,
        canRefreshScope: Bool
    ) -> LibraryEmptyState {
        if !searchText.isEmpty {
            return .searchNoMatches(query: searchText)
        }
        let hasActiveMediaFilter = showMediaFilterChips && selectedMediaFilter != .all
        if hasActiveMediaFilter {
            return .mediaFilterNoMatches
        }
        return .emptyScope(isAllLibraries: activeScope == .all, canRefresh: canRefreshScope)
    }

    public var title: String {
        switch self {
        case .searchNoMatches, .mediaFilterNoMatches:
            return "No Matching Items"
        case .emptyScope:
            return "No Items Yet"
        }
    }

    public var systemImage: String {
        switch self {
        case .searchNoMatches, .mediaFilterNoMatches:
            return "magnifyingglass"
        case .emptyScope:
            return "book.closed"
        }
    }

    public var message: String {
        switch self {
        case .searchNoMatches(let query):
            return "No items match “\(query)”."
        case .mediaFilterNoMatches:
            return "No items match the selected filters."
        case .emptyScope(let isAllLibraries, let canRefresh):
            if isAllLibraries {
                return "Pull down to refresh your sources or import local CBZ & EPUB volumes."
            }
            if canRefresh {
                return "This library has no readable items yet. Pull down to refresh."
            }
            return "This library has no readable items yet."
        }
    }
}

#if canImport(UIKit)
import DownloadEngine
import SwiftUI
import TaiyakuDesign

/// Cover-first editorial library view featuring a Continue Reading shelf, library-scoped filter chips,
/// media-type chips, and an adaptive grid of series and standalone book tiles.
@MainActor
public struct LibraryView: View {
    private struct ScopeChipItem: Identifiable, Hashable {
        let id: String
        let title: String
        let systemImage: String
        let scope: LibraryScope
    }

    private struct BookPickerRequest: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String?
        let options: [EditionPickerOption]
        let mode: EditionPickerSheet.Mode
        let series: Series
        let volume: Volume
    }

    private struct BrowseSnapshot {
        let scopedSeries: [Series]
        let scopedContinueReading: [Volume]
        let showMediaFilterChips: Bool
        let filteredContinueReading: [Volume]
        let filteredSeries: [Series]
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(AppEnvironment.self) private var environment

    @State private var selectedMediaFilter: LibraryMediaFilter = .all
    @State private var mediaKindsBySeriesID: [String: Set<MediaKind>] = [:]
    @State private var standaloneVolumesBySeriesID: [String: Volume] = [:]
    @State private var searchText = ""
    @State private var bookPickerRequest: BookPickerRequest?
    @State private var activeBookModalID: UUID?

    private let gridColumns = [
        GridItem(.adaptive(minimum: 122, maximum: 172), spacing: 14, alignment: .top),
    ]

    public init() {}

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular
    }

    private var activeScope: LibraryScope {
        environment.selectedLibraryScope
    }

    private var activeTaiyakuLibraryID: String? {
        if case .taiyakuLibrary(_, let libraryID) = activeScope {
            return libraryID
        }
        return nil
    }

    private var activeScopeTitle: String {
        switch activeScope {
        case .all:
            return BrowseLabelFormatter.sidebarHeading
        case .taiyakuLibrary(_, let libraryID):
            return environment.taiyakuLibrary(id: libraryID)?.name ?? BrowseLabelFormatter.sidebarHeading
        case .source(let sourceID):
            return environment.source(id: sourceID)?.name ?? BrowseLabelFormatter.sidebarHeading
        }
    }

    private var navigationTitleText: String {
        isRegularWidth ? activeScopeTitle : "Library"
    }

    private var canRefreshCurrentScope: Bool {
        switch activeScope {
        case .all:
            return environment.sources.contains { $0.kind != .local }
        case .taiyakuLibrary(let sourceID, _), .source(let sourceID):
            guard let source = environment.source(id: sourceID) else { return false }
            return source.kind != .local
        }
    }

    public var body: some View {
        let snapshot = buildSnapshot()

        Group {
            if environment.sources.isEmpty && environment.series.isEmpty {
                emptyNoSourcesView
            } else {
                libraryScrollView(snapshot: snapshot)
            }
        }
        .navigationTitle(navigationTitleText)
        .navigationDestination(for: Series.self) { series in
            SeriesDetailView(series: series, taiyakuLibraryID: activeTaiyakuLibraryID)
        }
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "Search library"
        )
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task {
                        await environment.refreshCurrentScope()
                    }
                } label: {
                    if environment.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(environment.isRefreshing || !canRefreshCurrentScope)
                .accessibilityLabel("Refresh Library")
            }
        }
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
        .onChange(of: snapshot.showMediaFilterChips) { _, shouldShow in
            if !shouldShow && selectedMediaFilter != .all {
                selectedMediaFilter = .all
            }
        }
        .task(id: environment.dataVersion) {
            refreshCachedMetadata()
        }
    }

    // MARK: - Filtered Collections

    private func buildSnapshot() -> BrowseSnapshot {
        let scopedSeries = environment.scopedSeries(for: activeScope)
        let scopedContinueReading = environment.scopedContinueReading(for: activeScope)
        let showMediaChips = LibraryMediaClassifier.shouldShowMediaFilterChips(
            for: scopedSeries,
            mediaKindsBySeriesID: mediaKindsBySeriesID
        )
        let effectiveMediaFilter = showMediaChips ? selectedMediaFilter : .all

        let filteredContinueReading = scopedContinueReading.filter { volume in
            if showMediaChips && !LibraryMediaClassifier.matches(effectiveMediaFilter, volume: volume) {
                return false
            }
            if !searchText.isEmpty {
                return volume.title.localizedCaseInsensitiveContains(searchText)
            }
            return true
        }

        let filteredSeries = scopedSeries.filter { item in
            if showMediaChips && effectiveMediaFilter != .all {
                let kinds = mediaKindsBySeriesID[item.id] ?? []
                if !LibraryMediaClassifier.matches(effectiveMediaFilter, kinds: kinds) {
                    return false
                }
            }
            if !searchText.isEmpty {
                return item.title.localizedCaseInsensitiveContains(searchText)
            }
            return true
        }

        return BrowseSnapshot(
            scopedSeries: scopedSeries,
            scopedContinueReading: scopedContinueReading,
            showMediaFilterChips: showMediaChips,
            filteredContinueReading: filteredContinueReading,
            filteredSeries: filteredSeries
        )
    }

    private var compactScopeChips: [ScopeChipItem] {
        var sourceIDsByLibraryName: [String: Set<String>] = [:]
        for source in environment.sources where source.kind == .taiyaku {
            for library in environment.taiyakuLibraries(for: source.id) {
                sourceIDsByLibraryName[library.name.lowercased(), default: []].insert(source.id)
            }
        }

        var chips: [ScopeChipItem] = [
            ScopeChipItem(
                id: "scope:all",
                title: "All",
                systemImage: "square.grid.2x2",
                scope: .all
            ),
        ]

        for source in environment.sources {
            if source.kind == .taiyaku {
                let libraries = environment.taiyakuLibraries(for: source.id)
                if !libraries.isEmpty {
                    for library in libraries {
                        let isDuplicateAcrossSources =
                            (sourceIDsByLibraryName[library.name.lowercased()]?.count ?? 0) > 1
                        let chipTitle = isDuplicateAcrossSources
                            ? "\(library.name) (\(source.name))"
                            : library.name
                        chips.append(
                            ScopeChipItem(
                                id: "scope:taiyaku:\(source.id):\(library.id)",
                                title: chipTitle,
                                systemImage: "books.vertical.fill",
                                scope: .taiyakuLibrary(sourceID: source.id, libraryID: library.id)
                            )
                        )
                    }
                    continue
                }
            }
            chips.append(
                ScopeChipItem(
                    id: "scope:source:\(source.id)",
                    title: source.name,
                    systemImage: Self.icon(for: source.kind),
                    scope: .source(sourceID: source.id)
                )
            )
        }

        return chips
    }

    // MARK: - Main Content

    private func libraryScrollView(snapshot: BrowseSnapshot) -> some View {
        let showCompactScopeBar = !isRegularWidth && !environment.sources.isEmpty

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if !snapshot.filteredContinueReading.isEmpty && searchText.isEmpty {
                    continueReadingSection(volumes: snapshot.filteredContinueReading)
                }

                if showCompactScopeBar || snapshot.showMediaFilterChips {
                    VStack(alignment: .leading, spacing: 10) {
                        if showCompactScopeBar {
                            scopeFilterBar
                        }
                        if snapshot.showMediaFilterChips {
                            mediaFilterBar
                        }
                    }
                }

                if snapshot.filteredSeries.isEmpty {
                    filteredEmptyView(showMediaFilterChips: snapshot.showMediaFilterChips)
                } else {
                    seriesGridSection(
                        items: snapshot.filteredSeries,
                        showMediaFilterChips: snapshot.showMediaFilterChips
                    )
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
        .refreshable {
            await environment.refreshCurrentScope()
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
                            authHeader: environment.authHeader(for: volume.sourceID),
                            isOffline: volume.editions.contains {
                                environment.isEditionAvailableOffline(volume: volume, edition: $0)
                            }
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

    private var scopeFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            TaiyakuGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(compactScopeChips) { chip in
                        FilterChip(
                            title: chip.title,
                            systemImage: chip.systemImage,
                            isSelected: activeScope == chip.scope
                        ) {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                environment.selectedLibraryScope = chip.scope
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
    }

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

    private func seriesGridSection(items: [Series], showMediaFilterChips: Bool) -> some View {
        let countSummary = BrowseLabelFormatter.gridCountSummary(for: items)
        let showSourceSuffix = activeScope == .all && environment.sources.count > 1

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(sectionHeading(showMediaFilterChips: showMediaFilterChips))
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
                    let sourceName = showSourceSuffix
                        ? environment.source(id: item.sourceID)?.name
                        : nil

                    if item.itemKind == .book {
                        let standaloneVolume = resolvedStandaloneVolume(for: item)
                        let bookCoverURL = environment.standaloneBookTileCoverURL(
                            for: item, volume: standaloneVolume, scope: activeScope
                        )
                        Button {
                            environment.openStandaloneBook(series: item)
                        } label: {
                            SeriesGridTile(
                                series: item,
                                coverURL: bookCoverURL,
                                authHeader: environment.authHeader(for: item.sourceID),
                                sourceName: sourceName,
                                isOffline: isStandaloneBookOffline(standaloneVolume)
                            )
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            standaloneBookContextMenu(for: item)
                        }
                    } else {
                        NavigationLink(value: item) {
                            SeriesGridTile(
                                series: item,
                                coverURL: item.coverURL,
                                authHeader: environment.authHeader(for: item.sourceID),
                                sourceName: sourceName,
                                isOffline: false
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private func sectionHeading(showMediaFilterChips: Bool) -> String {
        switch activeScope {
        case .all:
            if showMediaFilterChips && selectedMediaFilter != .all {
                return selectedMediaFilter.headingTitle
            }
            return "All Libraries"
        case .taiyakuLibrary, .source:
            if showMediaFilterChips && selectedMediaFilter != .all {
                return "\(activeScopeTitle) · \(selectedMediaFilter.title)"
            }
            return activeScopeTitle
        }
    }

    // MARK: - Standalone Book Actions

    private func resolvedStandaloneVolume(for item: Series) -> Volume? {
        if let cached = standaloneVolumesBySeriesID[item.id] {
            return cached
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
            Label(volume?.progress != nil ? "Continue Reading" : "Read", systemImage: "book.fill")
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
                    refreshCachedMetadata()
                } label: {
                    Label("Remove Download", systemImage: "trash")
                }
            }

            Divider()

            if volume.progress?.isCompleted == true {
                Button {
                    environment.markVolume(volume, completed: false)
                    refreshCachedMetadata()
                } label: {
                    Label("Mark as Unread", systemImage: "circle")
                }
            } else {
                Button {
                    environment.markVolume(volume, completed: true)
                    refreshCachedMetadata()
                } label: {
                    Label("Mark as Read", systemImage: "checkmark.circle")
                }
            }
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

    private func filteredEmptyView(showMediaFilterChips: Bool) -> some View {
        let state = LibraryEmptyState.resolve(
            searchText: searchText,
            activeScope: activeScope,
            showMediaFilterChips: showMediaFilterChips,
            selectedMediaFilter: selectedMediaFilter,
            canRefreshScope: canRefreshCurrentScope
        )

        return ContentUnavailableView {
            Label(state.title, systemImage: state.systemImage)
        } description: {
            Text(state.message)
        } actions: {
            switch state {
            case .searchNoMatches:
                Button("Clear Search") {
                    searchText = ""
                }
                .taiyakuGlassButtonStyle(prominent: false)
            case .mediaFilterNoMatches:
                Button("Clear Filters") {
                    selectedMediaFilter = .all
                }
                .taiyakuGlassButtonStyle(prominent: false)
            case .emptyScope(_, let canRefresh):
                if canRefresh {
                    Button("Refresh") {
                        Task {
                            await environment.refreshCurrentScope()
                        }
                    }
                    .taiyakuGlassButtonStyle(prominent: false)
                    .disabled(environment.isRefreshing)
                }
            }
        }
        .padding(.top, 36)
    }

    private func refreshCachedMetadata() {
        mediaKindsBySeriesID = LibraryMediaClassifier.loadMediaKindsBySeriesID(
            for: environment.series,
            catalogStore: environment.catalogStore
        )
        var bookVolumes: [String: Volume] = [:]
        for item in environment.series where item.itemKind == .book {
            if let volume = loadStandaloneVolumeFromStore(for: item) {
                bookVolumes[item.id] = volume
            }
        }
        standaloneVolumesBySeriesID = bookVolumes

        let scoped = environment.scopedSeries(for: activeScope)
        if !LibraryMediaClassifier.shouldShowMediaFilterChips(
            for: scoped,
            mediaKindsBySeriesID: mediaKindsBySeriesID
        ) {
            selectedMediaFilter = .all
        }
    }

    private static func icon(for kind: SourceKind) -> String {
        switch kind {
        case .taiyaku: return "books.vertical.fill"
        case .opds: return "globe"
        case .local: return "folder"
        }
    }
}

// MARK: - Subviews

@MainActor
private struct ContinueReadingCard: View {
    let volume: Volume
    let coverURL: URL?
    let authHeader: String?
    let isOffline: Bool
    let onTap: () -> Void

    private var progressFraction: Double {
        VolumeProgressFormatter.progressFraction(for: volume)
    }

    private var progressCaption: String {
        VolumeProgressFormatter.continueReadingCaption(for: volume)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .bottom) {
                    AuthenticatedCoverImage(
                        url: coverURL,
                        authHeader: authHeader,
                        title: volume.title,
                        author: volume.author,
                        cornerRadius: TaiyakuTheme.cardCornerRadius
                    )

                    if progressFraction > 0 {
                        GeometryReader { proxy in
                            ZStack(alignment: .leading) {
                                Rectangle()
                                    .fill(Color.black.opacity(0.45))
                                Rectangle()
                                    .fill(TaiyakuTheme.accent)
                                    .frame(width: proxy.size.width * progressFraction)
                            }
                        }
                        .frame(height: 3.5)
                        .clipShape(
                            UnevenRoundedRectangle(
                                bottomLeadingRadius: TaiyakuTheme.cardCornerRadius,
                                bottomTrailingRadius: TaiyakuTheme.cardCornerRadius
                            )
                        )
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if isOffline {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white, Color.green)
                            .padding(6)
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

                    if !progressCaption.isEmpty {
                        Text(progressCaption)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(width: 112, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
    }
}

@MainActor
private struct FilterChip: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            chipLabel
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var chipLabel: some View {
        let base = Label(title, systemImage: systemImage)
            .font(.subheadline.weight(isSelected ? .semibold : .medium))
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)

        if #available(iOS 26.0, *) {
            base
                .taiyakuGlassSurface(
                    in: Capsule(),
                    role: .regularChrome,
                    interactive: true,
                    tint: isSelected ? TaiyakuTheme.accent : nil
                )
        } else {
            base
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

@MainActor
private struct SeriesGridTile: View {
    let series: Series
    let coverURL: URL?
    let authHeader: String?
    let sourceName: String?
    let isOffline: Bool

    var body: some View {
        let subtitle = BrowseLabelFormatter.tileSubtitle(for: series)

        VStack(alignment: .leading, spacing: 7) {
            AuthenticatedCoverImage(
                url: coverURL ?? series.coverURL,
                authHeader: authHeader,
                title: series.title,
                author: series.author,
                cornerRadius: TaiyakuTheme.cardCornerRadius
            )
            .overlay(alignment: .topTrailing) {
                if isOffline || series.unreadCount > 0 {
                    HStack(spacing: 4) {
                        if isOffline {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white, Color.green)
                        }
                        if series.unreadCount > 0 {
                            Text("\(series.unreadCount)")
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .taiyakuCoverBadge(in: Capsule())
                        }
                    }
                    .padding(6)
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

                HStack(spacing: 4) {
                    if let subtitle {
                        Text(subtitle)
                            .monospacedDigit()
                    }
                    if let sourceName {
                        if subtitle != nil {
                            Text("·")
                        }
                        Text(sourceName)
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
