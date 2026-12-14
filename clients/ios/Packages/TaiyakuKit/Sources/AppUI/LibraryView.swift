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

#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

/// Cover-first editorial library view featuring a Continue Reading shelf, source and media filter chips,
/// and an adaptive grid of series tiles.
@MainActor
public struct LibraryView: View {
    @Environment(AppEnvironment.self) private var environment

    @State private var selectedSourceID: String?
    @State private var selectedMediaFilter: LibraryMediaFilter = .all
    @State private var mediaKindsBySeriesID: [String: Set<MediaKind>] = [:]
    @State private var searchText = ""

    private let gridColumns = [
        GridItem(.adaptive(minimum: 122, maximum: 172), spacing: 14, alignment: .top),
    ]

    public init() {}

    public var body: some View {
        Group {
            if environment.sources.isEmpty && environment.series.isEmpty {
                emptyNoSourcesView
            } else {
                libraryScrollView
            }
        }
        .navigationTitle("Library")
        .navigationDestination(for: Series.self) { series in
            SeriesDetailView(series: series)
        }
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search series")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task {
                        await environment.refreshAllSources()
                    }
                } label: {
                    if environment.isRefreshing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(environment.isRefreshing || environment.sources.allSatisfy { $0.kind == .local })
                .accessibilityLabel("Refresh Library")
            }
        }
        .onChange(of: environment.sources) { _, newSources in
            if let selectedSourceID, !newSources.contains(where: { $0.id == selectedSourceID }) {
                self.selectedSourceID = nil
            }
        }
        .task(id: environment.dataVersion) {
            refreshMediaKinds()
        }
    }

    // MARK: - Filtered Collections

    private var hasBothMediaKinds: Bool {
        LibraryMediaClassifier.hasBothMediaKinds(
            for: environment.series,
            mediaKindsBySeriesID: mediaKindsBySeriesID
        )
    }

    private var filteredContinueReading: [Volume] {
        environment.continueReading.filter { volume in
            if let selectedSourceID, volume.sourceID != selectedSourceID {
                return false
            }
            if hasBothMediaKinds && !LibraryMediaClassifier.matches(selectedMediaFilter, volume: volume) {
                return false
            }
            if !searchText.isEmpty {
                return volume.title.localizedCaseInsensitiveContains(searchText)
            }
            return true
        }
    }

    private var filteredSeries: [Series] {
        environment.series.filter { item in
            if let selectedSourceID, item.sourceID != selectedSourceID {
                return false
            }
            if hasBothMediaKinds && selectedMediaFilter != .all {
                let kinds = mediaKindsBySeriesID[item.id] ?? []
                if !LibraryMediaClassifier.matches(selectedMediaFilter, kinds: kinds) {
                    return false
                }
            }
            if !searchText.isEmpty {
                return item.title.localizedCaseInsensitiveContains(searchText)
            }
            return true
        }
    }

    // MARK: - Main Content

    private var libraryScrollView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if !filteredContinueReading.isEmpty && searchText.isEmpty {
                    continueReadingSection
                }

                if !environment.sources.isEmpty || hasBothMediaKinds {
                    VStack(alignment: .leading, spacing: 10) {
                        if !environment.sources.isEmpty {
                            sourceFilterBar
                        }
                        if hasBothMediaKinds {
                            mediaFilterBar
                        }
                    }
                }

                if filteredSeries.isEmpty {
                    filteredEmptyView
                } else {
                    seriesGridSection
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
        .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
        .refreshable {
            await environment.refreshAllSources()
        }
    }

    // MARK: - Continue Reading

    private var continueReadingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Continue Reading")
                    .font(.title3.weight(.bold))
                Spacer()
                Text("\(filteredContinueReading.count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(filteredContinueReading) { volume in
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

    private var sourceFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            TaiyakuGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    FilterChip(
                        title: "All",
                        systemImage: "square.grid.2x2",
                        isSelected: selectedSourceID == nil
                    ) {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            selectedSourceID = nil
                        }
                    }

                    ForEach(environment.sources) { source in
                        FilterChip(
                            title: source.name,
                            systemImage: Self.icon(for: source.kind),
                            isSelected: selectedSourceID == source.id
                        ) {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                selectedSourceID = source.id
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

    private var seriesGridSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(sectionHeading)
                    .font(.title3.weight(.bold))
                Spacer()
                Text("\(filteredSeries.count) series")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)

            LazyVGrid(columns: gridColumns, spacing: 18) {
                ForEach(filteredSeries) { item in
                    NavigationLink(value: item) {
                        SeriesGridTile(
                            series: item,
                            authHeader: environment.authHeader(for: item.sourceID),
                            sourceName: selectedSourceID == nil && environment.sources.count > 1
                                ? environment.source(id: item.sourceID)?.name
                                : nil
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var sectionHeading: String {
        if let selectedSourceID, let source = environment.source(id: selectedSourceID) {
            if hasBothMediaKinds && selectedMediaFilter != .all {
                return "\(source.name) · \(selectedMediaFilter.title)"
            }
            return source.name
        }
        if hasBothMediaKinds && selectedMediaFilter != .all {
            return selectedMediaFilter.headingTitle
        }
        return "All Series"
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

    private var filteredEmptyView: some View {
        let hasActiveFilters = selectedSourceID != nil || (hasBothMediaKinds && selectedMediaFilter != .all)

        return ContentUnavailableView {
            Label(
                searchText.isEmpty && !hasActiveFilters ? "No Series Yet" : "No Matching Series",
                systemImage: searchText.isEmpty && !hasActiveFilters ? "book.closed" : "magnifyingglass"
            )
        } description: {
            if !searchText.isEmpty {
                Text("No series match “\(searchText)”.")
            } else if hasActiveFilters {
                Text("No series match the selected filters.")
            } else {
                Text("Pull down to refresh your sources or import local CBZ & EPUB volumes.")
            }
        } actions: {
            if !searchText.isEmpty {
                Button("Clear Search") {
                    searchText = ""
                }
                .taiyakuGlassButtonStyle(prominent: false)
            } else if hasActiveFilters {
                Button("Clear Filters") {
                    selectedSourceID = nil
                    selectedMediaFilter = .all
                }
                .taiyakuGlassButtonStyle(prominent: false)
            } else {
                Button("Refresh Sources") {
                    Task {
                        await environment.refreshAllSources()
                    }
                }
                .taiyakuGlassButtonStyle(prominent: false)
            }
        }
        .padding(.top, 36)
    }

    private func refreshMediaKinds() {
        mediaKindsBySeriesID = LibraryMediaClassifier.loadMediaKindsBySeriesID(
            for: environment.series,
            catalogStore: environment.catalogStore
        )
        if !hasBothMediaKinds {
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
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    if !progressCaption.isEmpty {
                        Text(progressCaption)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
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
    let authHeader: String?
    let sourceName: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            AuthenticatedCoverImage(
                url: series.coverURL,
                authHeader: authHeader,
                title: series.title,
                cornerRadius: TaiyakuTheme.cardCornerRadius
            )
            .overlay(alignment: .topTrailing) {
                if series.unreadCount > 0 {
                    Text("\(series.unreadCount)")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .taiyakuCoverBadge(in: Capsule())
                        .padding(6)
                }
            }
            .shadow(color: .black.opacity(0.12), radius: 4, y: 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(series.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 4) {
                    Text(series.volumeCount == 1 ? "1 vol" : "\(series.volumeCount) vols")
                        .monospacedDigit()
                    if let sourceName {
                        Text("·")
                        Text(sourceName)
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
