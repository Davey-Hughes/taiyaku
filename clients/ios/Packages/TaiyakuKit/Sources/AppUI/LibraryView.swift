#if canImport(UIKit)
import CoreModels
import SwiftUI
import TaiyakuDesign

/// Cover-first editorial library view featuring a Continue Reading shelf, source filter chips,
/// and an adaptive grid of series tiles.
@MainActor
public struct LibraryView: View {
    @Environment(AppEnvironment.self) private var environment

    @State private var selectedSourceID: String?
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
    }

    // MARK: - Filtered Collections

    private var filteredContinueReading: [Volume] {
        environment.continueReading.filter { volume in
            if let selectedSourceID, volume.sourceID != selectedSourceID {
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

                if !environment.sources.isEmpty {
                    sourceFilterBar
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

    // MARK: - Source Filter Chips

    private var sourceFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            TaiyakuGlassGroup(spacing: 8) {
                HStack(spacing: 8) {
                    SourceFilterChip(
                        title: "All",
                        systemImage: "square.grid.2x2",
                        isSelected: selectedSourceID == nil
                    ) {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            selectedSourceID = nil
                        }
                    }

                    ForEach(environment.sources) { source in
                        SourceFilterChip(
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
            return source.name
        }
        return "All Series"
    }

    // MARK: - Empty States

    private var emptyNoSourcesView: some View {
        ContentUnavailableView {
            Label("Your Library is Empty", systemImage: "books.vertical")
        } description: {
            Text("Connect a Taiyaku server, Komga/Stump OPDS catalog, or import local CBZ archives to start reading.")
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
        ContentUnavailableView {
            Label(
                searchText.isEmpty ? "No Series Yet" : "No Matching Series",
                systemImage: searchText.isEmpty ? "book.closed" : "magnifyingglass"
            )
        } description: {
            if searchText.isEmpty {
                Text("Pull down to refresh your sources or import local CBZ volumes.")
            } else {
                Text("No series match “\(searchText)”.")
            }
        } actions: {
            if searchText.isEmpty {
                Button("Refresh Sources") {
                    Task {
                        await environment.refreshAllSources()
                    }
                }
                .taiyakuGlassButtonStyle(prominent: false)
            } else {
                Button("Clear Search") {
                    searchText = ""
                }
                .taiyakuGlassButtonStyle(prominent: false)
            }
        }
        .padding(.top, 36)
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
        guard let progress = volume.progress, progress.totalPages > 0 else { return 0 }
        return min(max(Double(progress.pageIndex + 1) / Double(progress.totalPages), 0), 1)
    }

    private var progressCaption: String {
        guard let progress = volume.progress else { return "" }
        if progress.totalPages > 0 {
            return "p. \(progress.pageIndex + 1) / \(progress.totalPages)"
        }
        return "p. \(progress.pageIndex + 1)"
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
private struct SourceFilterChip: View {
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
