#if canImport(UIKit)
import CoreModels
import OPDSClient
import SwiftUI

/// Raw OPDS 2.0 / OPDS 1.2 feed browser allowing direct drill-down into arbitrary Komga, Stump,
/// or standard OPDS hierarchies, with on-demand streaming and offline download triggers.
@MainActor
public struct OPDSCatalogBrowserView: View {
    private struct FeedDestination: Hashable {
        let url: URL
        let title: String
    }

    @Environment(AppEnvironment.self) private var environment

    private let source: Source
    private let feedURL: URL
    private let initialTitle: String

    @State private var feed: OPDSFeed?
    @State private var detectedVersion: OPDSVersion?
    @State private var extraNavigation: [OPDSLink] = []
    @State private var extraGroups: [OPDSGroup] = []
    @State private var extraPublications: [OPDSPublication] = []
    @State private var nextPageURL: URL?

    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var openingPublicationID: String?
    @State private var statusBanner: String?

    public init(source: Source, feedURL: URL, title: String? = nil) {
        self.source = source
        self.feedURL = feedURL
        self.initialTitle = title ?? source.name
    }

    public var body: some View {
        Group {
            if isLoading && feed == nil {
                ProgressView("Loading OPDS feed…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(TaiyakuTheme.surfaceGrouped)
            } else if let errorMessage, feed == nil {
                ContentUnavailableView {
                    Label("Unable to Load Feed", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Try Again") {
                        Task { await loadFeed() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(TaiyakuTheme.surfaceGrouped)
            } else {
                feedContentList
            }
        }
        .navigationTitle(feed?.title.isEmpty == false ? (feed?.title ?? initialTitle) : initialTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: FeedDestination.self) { dest in
            OPDSCatalogBrowserView(source: source, feedURL: dest.url, title: dest.title)
        }
        .toolbar {
            if let detectedVersion {
                ToolbarItem(placement: .topBarTrailing) {
                    Text(detectedVersion == .v2 ? "OPDS 2.0" : "OPDS 1.2")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(TaiyakuTheme.surfaceSecondary, in: Capsule())
                }
            }
        }
        .task {
            if feed == nil {
                await loadFeed()
            }
        }
    }

    // MARK: - Feed Content

    private var allNavigation: [OPDSLink] {
        (feed?.navigation ?? []) + extraNavigation
    }

    private var allGroups: [OPDSGroup] {
        (feed?.groups ?? []) + extraGroups
    }

    private var allPublications: [OPDSPublication] {
        (feed?.publications ?? []) + extraPublications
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
                if !group.navigation.isEmpty || !group.publications.isEmpty {
                    Section {
                        ForEach(Array(group.navigation.enumerated()), id: \.offset) { _, link in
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

            if allNavigation.isEmpty && allGroups.isEmpty && allPublications.isEmpty {
                Section {
                    Text("This OPDS feed contains no navigation links or publications.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            await loadFeed()
        }
    }

    @ViewBuilder
    private func navigationRow(_ link: OPDSLink) -> some View {
        let title = (link.title?.isEmpty == false ? link.title! : link.href.lastPathComponent)
        NavigationLink(value: FeedDestination(url: link.href, title: title)) {
            HStack(spacing: 12) {
                if let coverURL = link.coverURL {
                    AuthenticatedCoverImage(
                        url: coverURL,
                        authHeader: environment.authHeader(for: source),
                        title: title,
                        cornerRadius: 4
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
        let canStream = !isEPUB && (!publication.readingOrder.isEmpty || publication.pseStreamLink != nil || publication.manifestLink != nil)
        let canDownload = !isEPUB && publication.primaryAcquisitionLink != nil

        return HStack(alignment: .top, spacing: 12) {
            AuthenticatedCoverImage(
                url: publication.coverURL,
                authHeader: environment.authHeader(for: source),
                title: publication.title,
                cornerRadius: 6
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

                HStack(spacing: 8) {
                    if publication.effectivePageCount > 0 {
                        Text("\(publication.effectivePageCount) pages")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if isEPUB {
                        Text("EPUB (Phase 2)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }

                if !isEPUB {
                    HStack(spacing: 8) {
                        if canStream {
                            Button {
                                Task { await streamPublication(publication) }
                            } label: {
                                if openingPublicationID == publication.id {
                                    ProgressView()
                                        .controlSize(.mini)
                                } else {
                                    Label("Read", systemImage: "book.fill")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .disabled(openingPublicationID != nil)
                        }

                        if canDownload {
                            Button {
                                downloadPublication(publication)
                            } label: {
                                Label("Download", systemImage: "arrow.down.circle")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Actions

    private func loadFeed() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let adapter = OPDSAdapter()
            let (version, loaded) = try await adapter.detectAndFetchFeed(
                url: feedURL,
                authHeader: environment.authHeader(for: source)
            )
            detectedVersion = version
            feed = loaded
            extraNavigation = []
            extraGroups = []
            extraPublications = []
            nextPageURL = loaded.nextURL
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadNextPage() async {
        guard let url = nextPageURL, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }

        do {
            let adapter = OPDSAdapter()
            let (_, loaded) = try await adapter.detectAndFetchFeed(
                url: url,
                authHeader: environment.authHeader(for: source)
            )
            extraNavigation.append(contentsOf: loaded.navigation)
            extraGroups.append(contentsOf: loaded.groups)
            extraPublications.append(contentsOf: loaded.publications)
            nextPageURL = loaded.nextURL
        } catch {
            statusBanner = "Failed to load next page: \(error.localizedDescription)"
        }
    }

    private func streamPublication(_ publication: OPDSPublication) async {
        openingPublicationID = publication.id
        defer { openingPublicationID = nil }

        do {
            try await environment.openOPDSPublication(publication, source: source)
        } catch {
            statusBanner = error.localizedDescription
        }
    }

    private func downloadPublication(_ publication: OPDSPublication) {
        do {
            try environment.enqueueOPDSPublicationDownload(publication, source: source)
            statusBanner = "Queued “\(publication.title)” for offline download."
        } catch {
            statusBanner = error.localizedDescription
        }
    }
}
#endif
