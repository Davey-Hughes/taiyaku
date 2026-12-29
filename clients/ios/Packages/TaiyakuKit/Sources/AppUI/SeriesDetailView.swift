#if canImport(UIKit)
import CoreModels
import DownloadEngine
import SwiftUI
import TaiyakuDesign

/// Editorial series detail view with cover header, batch download actions honoring
/// `MultiEditionDownloadPolicy`, and a volume grid/list with progress, offline badges,
/// edition counts, and context menus.
@MainActor
public struct SeriesDetailView: View {
    private enum DisplayStyle: String, CaseIterable {
        case grid
        case list
    }

    private struct PickerRequest: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String?
        let options: [EditionPickerOption]
        let mode: EditionPickerSheet.Mode
        let targetVolumes: [Volume]
    }

    private struct SeriesDirectionMenuState {
        let source: Source
        let target: DirectionTarget
        let choice: DirectionChoice
        let scopeLabel: String
    }

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private let series: Series
    private let taiyakuLibraryID: String?
    private let taiyakuGroupID: String?

    @State private var hydratedSeries: Series?
    @State private var volumes: [Volume] = []
    @State private var cachedSeriesMediaKinds: Set<MediaKind>?
    @State private var cachedDirectionContext: DirectionContext?
    /// A count, because a pull after an absence can begin one while the one from before it still runs.
    @State private var hydrationsUnderWay = 0
    @State private var hasLoadedLocalVolumes = false
    @State private var hasCompletedInitialHydration = false
    @State private var displayStyle: DisplayStyle = .grid
    @State private var pickerRequest: PickerRequest?
    @State private var activeModalID: UUID?
    @State private var isSelectingLocalVolumes = false
    @State private var selectedLocalVolumeIDs: Set<String> = []
    @State private var pendingLocalDeleteConfirmation: LocalImportDeleteConfirmation?
    @State private var localDeleteAlertModalID: UUID?
    @State private var hasDismissed = false
    @State private var wasLocalSource = false

    private let gridColumns = [
        GridItem(.adaptive(minimum: 112, maximum: 156), spacing: 14, alignment: .top),
    ]

    public init(series: Series, taiyakuLibraryID: String? = nil, taiyakuGroupID: String? = nil) {
        self.series = series
        self.taiyakuLibraryID = taiyakuLibraryID
        self.taiyakuGroupID = taiyakuGroupID
    }

    /// `nil` once the group is gone, so that a page left open lists the whole series, not nothing.
    private var openGroupID: String? {
        environment.usableTaiyakuGroup(id: taiyakuGroupID, sourceID: series.sourceID)?.id
    }

    /// What the page is narrowed to.
    private var openScope: LibraryScope {
        if let taiyakuLibraryID {
            return .taiyakuLibrary(sourceID: series.sourceID, libraryID: taiyakuLibraryID)
        }
        if let openGroupID {
            return .taiyakuGroup(sourceID: series.sourceID, groupID: openGroupID)
        }
        return .all
    }

    private var liveSeries: Series {
        if let hydratedSeries {
            return hydratedSeries
        }
        if !openScope.hasOwnTiles,
           let global = environment.series.first(where: { $0.id == series.id })
        {
            return global
        }
        return series
    }

    private var isTaiyakuSource: Bool {
        environment.source(id: series.sourceID)?.kind == .taiyaku
    }

    private var isLocalSource: Bool {
        environment.source(id: series.sourceID)?.kind == .local
    }

    private var isLoadingVolumes: Bool {
        if hydrationsUnderWay > 0 || !hasLoadedLocalVolumes {
            return true
        }
        if !hasCompletedInitialHydration && isTaiyakuSource {
            return true
        }
        return false
    }

    private var hydrationTaskID: String {
        environment.seriesPageLoadID(seriesID: series.id, libraryID: taiyakuLibraryID, groupID: openGroupID)
    }

    public var body: some View {
        let allVolumeIDs = Set(volumes.map(\.id))
        let isCurrentlySelecting = isLocalSource && isSelectingLocalVolumes && !volumes.isEmpty
        let allVolumesSelected = !allVolumeIDs.isEmpty && allVolumeIDs.isSubset(of: selectedLocalVolumeIDs)

        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerSection
                if !isCurrentlySelecting {
                    actionButtonsSection
                }
                volumesSection(isSelecting: isCurrentlySelecting)
            }
            .padding(.bottom, 28)
        }
        .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
        .refreshable {
            // SwiftUI cancels the refresh task when hydrationsUnderWay updates the view body.
            let work = Task { @MainActor in
                await refreshRemoteIfNeeded(userInitiated: true)
                if !isTaiyakuSource {
                    environment.bumpCoverRefreshToken()
                }
                loadVolumes()
            }
            await environment.waitForPull(work)
        }
        .navigationTitle(liveSeries.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isCurrentlySelecting)
        .toolbar {
            if isCurrentlySelecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(allVolumesSelected ? "Deselect All" : "Select All") {
                        if allVolumesSelected {
                            selectedLocalVolumeIDs.removeAll()
                        } else {
                            selectedLocalVolumeIDs = allVolumeIDs
                        }
                    }
                    .disabled(environment.isImportingLocalArchives)
                }
            }
            if isLocalSource && !volumes.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isCurrentlySelecting ? "Done" : "Select") {
                        if isCurrentlySelecting {
                            exitLocalSelectionMode()
                        } else {
                            isSelectingLocalVolumes = true
                        }
                    }
                    // Never disable Done while the back button is hidden.
                    .disabled(!isCurrentlySelecting && environment.isImportingLocalArchives)
                }
            }
            if !isCurrentlySelecting, let directionState = seriesDirectionMenuState {
                ToolbarItem(placement: .topBarTrailing) {
                    seriesDirectionMenu(state: directionState)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isCurrentlySelecting {
                TaiyakuDeleteSelectedBar(
                    selectedCount: selectedLocalVolumeIDs.count,
                    isDisabled: selectedLocalVolumeIDs.isEmpty || environment.isImportingLocalArchives
                ) {
                    let ids = volumes.map(\.id).filter { selectedLocalVolumeIDs.contains($0) }
                    if !ids.isEmpty {
                        pendingLocalDeleteConfirmation = .selectedVolumes(ids: ids)
                    }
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
        .coordinatedChildSheet(
            item: $pickerRequest,
            activeModalID: $activeModalID,
            environment: environment
        ) { request in
            EditionPickerSheet(
                title: request.title,
                subtitle: request.subtitle,
                options: request.options,
                mode: request.mode,
                onConfirmDownload: { selectedKeys in
                    enqueueSelectedKeys(selectedKeys, for: request.targetVolumes)
                },
                onSelectForReader: { selectedKey in
                    if let volume = request.targetVolumes.first {
                        environment.openReader(volume: volume, editionKey: selectedKey)
                    }
                }
            )
        }
        .onChange(of: environment.isImportingLocalArchives) { _, isImporting in
            if isImporting {
                exitLocalSelectionMode()
            }
        }
        .onChange(of: environment.sources) { _, _ in
            if wasLocalSource && environment.source(id: series.sourceID) == nil {
                dismissOnce()
            }
        }
        .task(id: "\(environment.dataVersion):\(hydrationTaskID)") {
            loadVolumes()
        }
        .task(id: hydrationTaskID) {
            await hydrateRemoteOnAppear()
        }
    }

    // MARK: - Reading Direction Menu

    private var seriesDirectionMenuState: SeriesDirectionMenuState? {
        guard let source = environment.source(id: liveSeries.sourceID),
              let context = cachedDirectionContext,
              let target = context.target
        else {
            return nil
        }
        let volumesWithEditions = volumes.map { volume -> Volume in
            var copy = volume
            copy.editions = availableEditions(for: volume)
            return copy
        }
        guard DirectionPresentation.shouldShowSeriesDirectionControl(
            volumes: volumesWithEditions,
            catalogMediaKinds: cachedSeriesMediaKinds,
            directionContext: context
        ) else {
            return nil
        }
        let choice = environment.directionCoordinator.choice(for: context, source: source)
        return SeriesDirectionMenuState(
            source: source,
            target: target,
            choice: choice,
            scopeLabel: DirectionPresentation.scopeLabel(for: context)
        )
    }

    private func seriesDirectionMenu(state: SeriesDirectionMenuState) -> some View {
        let isRTL = state.choice.effective == .rtl
        let isPinned = state.choice.override != nil
        let symbolName: String
        switch (isRTL, isPinned) {
        case (true, true):
            symbolName = "arrow.left.circle.fill"
        case (true, false):
            symbolName = "arrow.left.circle"
        case (false, true):
            symbolName = "arrow.right.circle.fill"
        case (false, false):
            symbolName = "arrow.right.circle"
        }

        return Menu {
            Section(state.scopeLabel) {
                Button {
                    setSeriesDirection(nil, state: state)
                } label: {
                    directionMenuOptionLabel(
                        DirectionPresentation.automaticLabel(inherited: state.choice.inherited),
                        isSelected: state.choice.override == nil
                    )
                }
                Button {
                    setSeriesDirection(.rtl, state: state)
                } label: {
                    directionMenuOptionLabel(
                        DirectionPresentation.fullLabel(.rtl),
                        isSelected: state.choice.override == .rtl
                    )
                }
                Button {
                    setSeriesDirection(.ltr, state: state)
                } label: {
                    directionMenuOptionLabel(
                        DirectionPresentation.fullLabel(.ltr),
                        isSelected: state.choice.override == .ltr
                    )
                }
            }
        } label: {
            Image(systemName: symbolName)
        }
        .accessibilityLabel("Reading Direction")
        .accessibilityValue(
            state.choice.override == nil
                ? DirectionPresentation.automaticLabel(inherited: state.choice.inherited)
                : DirectionPresentation.fullLabel(state.choice.effective)
        )
    }

    @ViewBuilder
    private func directionMenuOptionLabel(_ title: String, isSelected: Bool) -> some View {
        if isSelected {
            Label(title, systemImage: "checkmark")
        } else {
            Text(title)
        }
    }

    private func setSeriesDirection(
        _ direction: ReadingDirection?,
        state: SeriesDirectionMenuState
    ) {
        guard state.choice.override != direction else { return }
        environment.applySeriesDirection(
            direction,
            target: state.target,
            source: state.source,
            knownVolumes: volumes
        )
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .top, spacing: 16) {
            AuthenticatedCoverImage(
                url: environment.seriesDetailHeaderCoverURL(
                    for: liveSeries,
                    firstVolume: volumes.first,
                    scope: openScope
                ),
                fallbackURL: environment.seriesDetailHeaderFallbackCoverURL(
                    for: liveSeries,
                    firstVolume: volumes.first,
                    scope: openScope
                ),
                authHeader: environment.authHeader(for: series.sourceID),
                sourceID: series.sourceID,
                title: liveSeries.title,
                author: liveSeries.author ?? volumes.compactMap(\.author).first,
                cornerRadius: TaiyakuTheme.heroCornerRadius
            )
            .frame(width: 112)
            .shadow(color: .black.opacity(0.18), radius: 8, y: 4)

            VStack(alignment: .leading, spacing: 8) {
                Text(liveSeries.title)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if let source = environment.source(id: series.sourceID) {
                    Label(source.name, systemImage: CompactScopeModel.icon(for: source.kind))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    if let volumeCountText = BrowseLabelFormatter.seriesDetailVolumeCountText(
                        loadedCount: volumes.count,
                        fallbackCount: liveSeries.volumeCount,
                        isLoading: isLoadingVolumes
                    ) {
                        statRow(
                            icon: "books.vertical",
                            text: volumeCountText
                        )
                    }
                    if unreadVolumes.count > 0 {
                        statRow(
                            icon: "circle.inset.filled",
                            text: "\(unreadVolumes.count) unread"
                        )
                    }
                    if downloadedVolumeCount > 0 {
                        statRow(
                            icon: "arrow.down.circle.fill",
                            text: "\(downloadedVolumeCount) offline",
                            tint: .green
                        )
                    }
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private func statRow(icon: String, text: String, tint: Color = .secondary) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
                .frame(width: 14)
            Text(text)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Batch Download Actions

    private var actionButtonsSection: some View {
        Group {
            if horizontalSizeClass == .regular {
                ViewThatFits(in: .horizontal) {
                    TaiyakuGlassGroup(spacing: 10) {
                        HStack(spacing: 10) {
                            if let nextToRead = nextReadableVolume {
                                readPrimaryButton(for: nextToRead, expanded: false)
                            }
                            if canDownloadRemote {
                                downloadAllButton(expanded: false)
                                downloadUnreadButton(expanded: false)
                            }
                        }
                    }

                    stackedActionButtons
                }
            } else {
                stackedActionButtons
            }
        }
        .padding(.horizontal, 16)
    }

    private var stackedActionButtons: some View {
        TaiyakuGlassGroup(spacing: 10) {
            VStack(spacing: 10) {
                if let nextToRead = nextReadableVolume {
                    readPrimaryButton(for: nextToRead, expanded: true)
                }
                if canDownloadRemote {
                    HStack(spacing: 10) {
                        downloadAllButton(expanded: true)
                        downloadUnreadButton(expanded: true)
                    }
                }
            }
        }
    }

    private func readPrimaryButton(for volume: Volume, expanded: Bool) -> some View {
        Button {
            environment.openReader(volume: volume)
        } label: {
            Label(volume.isInProgress ? "Continue" : "Read", systemImage: "book.fill")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .fixedSize(horizontal: !expanded, vertical: false)
                .padding(.horizontal, expanded ? 0 : 12)
                .frame(minWidth: expanded ? nil : 132, maxWidth: expanded ? .infinity : nil)
        }
        .taiyakuGlassButtonStyle(prominent: true)
        .controlSize(.regular)
    }

    private func downloadAllButton(expanded: Bool) -> some View {
        Button {
            requestBatchDownload(for: volumes, label: "Download All")
        } label: {
            Label("Download All", systemImage: "arrow.down.circle")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: !expanded, vertical: false)
                .padding(.horizontal, expanded ? 0 : 8)
                .frame(maxWidth: expanded ? .infinity : nil)
        }
        .taiyakuGlassButtonStyle(prominent: false)
        .controlSize(.regular)
        .disabled(!hasDownloadableEditions(in: volumes))
    }

    private func downloadUnreadButton(expanded: Bool) -> some View {
        Button {
            requestBatchDownload(for: unreadVolumes, label: "Download Unread")
        } label: {
            Label("Unread", systemImage: "arrow.down.to.line")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .fixedSize(horizontal: !expanded, vertical: false)
                .padding(.horizontal, expanded ? 0 : 8)
                .frame(maxWidth: expanded ? .infinity : nil)
        }
        .taiyakuGlassButtonStyle(prominent: false)
        .controlSize(.regular)
        .disabled(!hasDownloadableEditions(in: unreadVolumes))
    }

    // MARK: - Volumes Section

    private func volumesSection(isSelecting: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text("Volumes")
                    .font(.headline)
                if !volumes.isEmpty {
                    Text("\(volumes.count)")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !volumes.isEmpty {
                    Picker("Switch Volume Layout", selection: $displayStyle) {
                        Image(systemName: "square.grid.2x2")
                            .accessibilityLabel("Grid")
                            .tag(DisplayStyle.grid)
                        Image(systemName: "list.bullet")
                            .accessibilityLabel("List")
                            .tag(DisplayStyle.list)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)

            if volumes.isEmpty {
                if isLoadingVolumes {
                    ProgressView("Loading volumes…")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                } else {
                    ContentUnavailableView(
                        "No Volumes",
                        systemImage: "book.closed",
                        description: Text("This series currently has no readable volumes.")
                    )
                    .padding(.top, 20)
                }
            } else if displayStyle == .grid {
                LazyVGrid(columns: gridColumns, spacing: 16) {
                    ForEach(mainActor: volumes) { volume in
                        volumeGridItem(volume, isSelecting: isSelecting)
                    }
                }
                .padding(.horizontal, 16)
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(mainActor: volumes) { volume in
                        volumeListRow(volume, isSelecting: isSelecting)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    @ViewBuilder
    private func volumeGridItem(_ volume: Volume, isSelecting: Bool) -> some View {
        let editions = availableEditions(for: volume)
        let isBook = LibraryMediaClassifier.isBookVolume(volume, editions: editions)
        let isOffline = editions.contains { environment.isEditionAvailableOffline(volume: volume, edition: $0) }
        let isDownloading = editions.contains { isActivelyDownloading($0.downloadState) }
        let isSelected = isSelecting && selectedLocalVolumeIDs.contains(volume.id)

        let button = Button {
            if isSelecting {
                toggleVolumeSelection(volume.id)
            } else {
                environment.openReader(volume: volume)
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                AuthenticatedCoverImage(
                    url: environment.preferredCoverURL(for: volume) ?? liveSeries.coverURL,
                    fallbackURL: environment.fallbackCoverURL(for: volume),
                    authHeader: environment.authHeader(for: volume.sourceID),
                    sourceID: volume.sourceID,
                    title: volume.title,
                    author: volume.author,
                    cornerRadius: TaiyakuTheme.cardCornerRadius
                )
                .overlay {
                    readLine(for: volume, editions: editions, cornerRadius: TaiyakuTheme.cardCornerRadius)
                }
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: TaiyakuTheme.cardCornerRadius)
                            .strokeBorder(TaiyakuTheme.accent, lineWidth: 2.5)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if isSelecting {
                        gridSelectionBadge(isSelected: isSelected)
                            .padding(6)
                    } else {
                        coverDownloadBadge(isOffline: isOffline, isDownloading: isDownloading)
                            .padding(6)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if isBook || editions.count > 1 {
                        HStack(spacing: 4) {
                            if isBook {
                                Text("EPUB")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2.5)
                                    .taiyakuCoverBadge(in: Capsule())
                            }
                            if editions.count > 1 {
                                Text("\(editions.count) ed.")
                                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2.5)
                                    .taiyakuCoverBadge(in: Capsule())
                            }
                        }
                        .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if environment.preferences.readingProgress, volume.isFinished {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white, TaiyakuTheme.accent)
                            .padding(6)
                    }
                }
                .shadow(color: .black.opacity(0.10), radius: 3, y: 1.5)

                VStack(alignment: .leading, spacing: 2) {
                    Text(volumeTitle(volume))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(volume.isFinished ? .secondary : .primary)
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .topLeading)

                    if let subtitle = volumeSubtitle(volume, editions: editions) {
                        CoverCaption(text: subtitle)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityValue(isSelecting ? (isSelected ? "Selected" : "Not selected") : "")
        .accessibilityHint(isSelecting ? "Toggles selection" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])

        // Omitting `.contextMenu` during Select mode prevents long-press preview lifts while selecting.
        if isSelecting {
            button
        } else {
            button.contextMenu {
                volumeContextMenu(volume: volume, editions: editions)
            }
        }
    }

    @ViewBuilder
    private func volumeListRow(_ volume: Volume, isSelecting: Bool) -> some View {
        let editions = availableEditions(for: volume)
        let isBook = LibraryMediaClassifier.isBookVolume(volume, editions: editions)
        let isOffline = editions.contains { environment.isEditionAvailableOffline(volume: volume, edition: $0) }
        let isDownloading = editions.contains { isActivelyDownloading($0.downloadState) }
        let isSelected = isSelecting && selectedLocalVolumeIDs.contains(volume.id)
        let listCoverRadius: CGFloat = 6

        let button = Button {
            if isSelecting {
                toggleVolumeSelection(volume.id)
            } else {
                environment.openReader(volume: volume)
            }
        } label: {
            HStack(spacing: 12) {
                if isSelecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? TaiyakuTheme.accent : .secondary)
                        .accessibilityHidden(true)
                }

                AuthenticatedCoverImage(
                    url: environment.preferredCoverURL(for: volume) ?? liveSeries.coverURL,
                    fallbackURL: environment.fallbackCoverURL(for: volume),
                    authHeader: environment.authHeader(for: volume.sourceID),
                    sourceID: volume.sourceID,
                    title: volume.title,
                    author: volume.author,
                    cornerRadius: listCoverRadius
                )
                .overlay {
                    readLine(for: volume, editions: editions, cornerRadius: listCoverRadius)
                }
                .frame(width: 54)

                VStack(alignment: .leading, spacing: 4) {
                    Text(volume.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(volume.isFinished ? .secondary : .primary)
                        .lineLimit(2)

                    // The labels keep their width, and at the largest text sizes leave no room for words beside them.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            volumeListDetails(volume, editions: editions, isBook: isBook)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            volumeListDetails(volume, editions: editions, isBook: isBook)
                        }
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    if environment.preferences.readingProgress, volume.isFinished {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(TaiyakuTheme.accent)
                            .font(.subheadline)
                    }
                    inlineDownloadBadge(isOffline: isOffline, isDownloading: isDownloading)
                }
            }
            .padding(10)
            .background(TaiyakuTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(TaiyakuTheme.accent, lineWidth: 2)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(isSelecting ? (isSelected ? "Selected" : "Not selected") : "")
        .accessibilityHint(isSelecting ? "Toggles selection" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])

        // Omitting `.contextMenu` during Select mode prevents long-press preview lifts while selecting.
        if isSelecting {
            button
        } else {
            button.contextMenu {
                volumeContextMenu(volume: volume, editions: editions)
            }
        }
    }

    /// How far the volume is read or how long it is, and the labels beside it in the list.
    @ViewBuilder
    private func volumeListDetails(_ volume: Volume, editions: [Edition], isBook: Bool) -> some View {
        if let subtitle = volumeSubtitle(volume, editions: editions) {
            CoverCaption(text: subtitle)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        if isBook {
            Text("EPUB")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize()
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.14), in: Capsule())
        }
        if editions.count > 1 {
            Text("\(editions.count) editions")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(TaiyakuTheme.accent)
                .fixedSize()
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(TaiyakuTheme.accent.opacity(0.12), in: Capsule())
        }
    }

    @ViewBuilder
    private func gridSelectionBadge(isSelected: Bool) -> some View {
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

    @ViewBuilder
    private func readLine(for volume: Volume, editions: [Edition], cornerRadius: CGFloat) -> some View {
        if environment.preferences.readingProgress,
           let fraction = VolumeProgressFormatter.lineFraction(for: volume, editions: editions)
        {
            ReadLine(fraction: fraction, spoken: true, cornerRadius: cornerRadius)
        }
    }

    @ViewBuilder
    private func coverDownloadBadge(isOffline: Bool, isDownloading: Bool) -> some View {
        if isDownloading {
            ProgressView()
                .controlSize(.mini)
                .tint(.white)
                .padding(5)
                .taiyakuCoverBadge(in: Circle())
        } else if isOffline {
            Image(systemName: "arrow.down.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white, Color.green)
        }
    }

    @ViewBuilder
    private func inlineDownloadBadge(isOffline: Bool, isDownloading: Bool) -> some View {
        if isDownloading {
            ProgressView()
                .controlSize(.small)
        } else if isOffline {
            Image(systemName: "arrow.down.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white, Color.green)
        }
    }

    @ViewBuilder
    private func volumeContextMenu(volume: Volume, editions: [Edition]) -> some View {
        Button {
            environment.openReader(volume: volume)
        } label: {
            Label(volume.isInProgress ? "Continue Reading" : "Read", systemImage: "book.fill")
        }

        if editions.count > 1 {
            Button {
                presentEditionReaderPicker(for: volume, editions: editions)
            } label: {
                Label("Choose Edition", systemImage: "books.vertical")
            }
        }

        let downloadable = editions.filter { !environment.isEditionAvailableOffline(volume: volume, edition: $0) }
        if canDownloadRemote && !downloadable.isEmpty {
            Button {
                requestSingleVolumeDownload(volume: volume, editions: editions)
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
                loadVolumes()
            } label: {
                Label("Remove Download", systemImage: "trash")
            }
        }

        Divider()

        if !volume.isFinished {
            Button {
                environment.markVolume(volume, completed: true)
                loadVolumes()
            } label: {
                Label("Mark as Read", systemImage: "checkmark.circle")
            }
        }
        if volume.canMarkUnread {
            Button {
                environment.markVolume(volume, completed: false)
                loadVolumes()
            } label: {
                Label("Mark as Unread", systemImage: "circle")
            }
        }

        if isLocalSource {
            Divider()

            Button(role: .destructive) {
                pendingLocalDeleteConfirmation = .volume(id: volume.id, title: volume.title)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(environment.isImportingLocalArchives)
        }
    }

    private func toggleVolumeSelection(_ volumeID: String) {
        if selectedLocalVolumeIDs.contains(volumeID) {
            selectedLocalVolumeIDs.remove(volumeID)
        } else {
            selectedLocalVolumeIDs.insert(volumeID)
        }
    }

    private func exitLocalSelectionMode() {
        isSelectingLocalVolumes = false
        selectedLocalVolumeIDs.removeAll()
    }

    private func performLocalDelete(_ confirmation: LocalImportDeleteConfirmation) {
        let resolvedSeriesID = environment.currentSeriesID(for: liveSeries, knownVolumes: volumes)
        do {
            let result: LocalImportDeletionResult
            switch confirmation {
            case let .volume(id, _):
                result = try environment.deleteLocalImports(volumeIDs: [id])
                selectedLocalVolumeIDs.remove(id)
            case let .series(id, _, _):
                result = try environment.deleteLocalImports(seriesIDs: [id])
            case let .selectedVolumes(ids):
                result = try environment.deleteLocalImports(volumeIDs: Set(ids))
                exitLocalSelectionMode()
            case let .selectedSeries(ids, _):
                result = try environment.deleteLocalImports(seriesIDs: Set(ids))
                exitLocalSelectionMode()
            }
            if result.deletedSeriesIDs.contains(series.id)
                || result.deletedSeriesIDs.contains(resolvedSeriesID)
                || result.deletedSourceID == series.sourceID
                || environment.source(id: series.sourceID) == nil
            {
                dismissOnce()
            } else {
                loadVolumes()
            }
        } catch {
            environment.lastErrorMessage = error.localizedDescription
        }
    }

    private func dismissOnce() {
        // Guard against duplicate pops if `performLocalDelete` fires alongside another dismissal trigger.
        guard !hasDismissed else { return }
        hasDismissed = true
        dismiss()
    }

    // MARK: - Download Planning & Policy Handling

    private func requestSingleVolumeDownload(volume: Volume, editions: [Edition]) {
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
                targetVolumes: [volume]
            )
        }
    }

    private func requestBatchDownload(for targetVolumes: [Volume], label: String) {
        let policy = environment.preferences.multiEditionDownloadPolicy
        var promptEditionsByKey: [String: (label: String, count: Int, isDefault: Bool)] = [:]
        var orderedKeys: [String] = []
        var directEnqueues: [(volume: Volume, editions: [Edition])] = []
        var needsPrompt = false

        for volume in targetVolumes {
            let editions = availableEditions(for: volume)
            let decision = EditionDownloadPlanner.resolveEditions(
                for: volume,
                editions: editions,
                activeEditionKey: volume.progress?.editionKey,
                policy: policy
            )
            switch decision {
            case .enqueue(let resolved):
                directEnqueues.append((volume: volume, editions: resolved))
            case .needsUserSelection(let choices):
                needsPrompt = true
                for edition in choices {
                    if let existing = promptEditionsByKey[edition.key] {
                        promptEditionsByKey[edition.key] = (
                            label: existing.label,
                            count: existing.count + 1,
                            isDefault: existing.isDefault || edition.isDefault
                        )
                    } else {
                        orderedKeys.append(edition.key)
                        promptEditionsByKey[edition.key] = (
                            label: edition.label,
                            count: 1,
                            isDefault: edition.isDefault
                        )
                    }
                }
            }
        }

        if needsPrompt && !orderedKeys.isEmpty {
            let options = orderedKeys.compactMap { key -> EditionPickerOption? in
                guard let info = promptEditionsByKey[key] else { return nil }
                return EditionPickerOption(
                    key: key,
                    label: info.label,
                    subtitle: "Available in \(info.count) \(info.count == 1 ? "volume" : "volumes")",
                    isDefault: info.isDefault,
                    isDownloaded: false
                )
            }
            pickerRequest = PickerRequest(
                title: label,
                subtitle: "Multiple editions exist in \(liveSeries.title). Choose which edition(s) to queue.",
                options: options,
                mode: .download,
                targetVolumes: targetVolumes
            )
        } else {
            do {
                for entry in directEnqueues {
                    try environment.enqueueDownload(volume: entry.volume, editions: entry.editions)
                }
            } catch {
                environment.lastErrorMessage = error.localizedDescription
            }
        }
    }

    private func enqueueSelectedKeys(_ selectedKeys: [String], for targetVolumes: [Volume]) {
        let keySet = Set(selectedKeys)
        do {
            for volume in targetVolumes {
                let editions = availableEditions(for: volume)
                let matching = editions.filter { keySet.contains($0.key) }
                if !matching.isEmpty {
                    try environment.enqueueDownload(volume: volume, editions: matching)
                } else if editions.count == 1 {
                    try environment.enqueueDownload(volume: volume, editions: editions)
                }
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
            targetVolumes: [volume]
        )
    }

    // MARK: - Helpers

    private func loadVolumes() {
        guard !hasDismissed else { return }
        if isLocalSource {
            wasLocalSource = true
        }
        do {
            let openGroupID = openGroupID
            let openScope = openScope
            let resolvedSeriesID = environment.currentSeriesID(for: liveSeries, knownVolumes: volumes)
            let loadedVolumes = try environment.catalogStore.fetchVolumes(
                seriesID: resolvedSeriesID,
                taiyakuLibraryID: taiyakuLibraryID,
                taiyakuGroupID: openGroupID,
                includeEPUB: true
            )
            if wasLocalSource,
               environment.source(id: series.sourceID) == nil
                || (loadedVolumes.isEmpty && !environment.series.contains(where: { $0.id == resolvedSeriesID }))
            {
                dismissOnce()
                return
            }
            volumes = loadedVolumes
            let validVolumeIDs = Set(loadedVolumes.map(\.id))
            selectedLocalVolumeIDs.formIntersection(validVolumeIDs)
            if validVolumeIDs.isEmpty {
                isSelectingLocalVolumes = false
            }
            if openScope.hasOwnTiles,
               let scoped = try? environment.catalogStore.fetchSeries(
                   sourceID: series.sourceID,
                   taiyakuLibraryID: taiyakuLibraryID,
                   taiyakuGroupID: openGroupID,
                   includeEPUBOnly: true
               ).first(where: { $0.id == resolvedSeriesID })
            {
                hydratedSeries = scoped
            } else if let global = environment.series.first(where: { $0.id == resolvedSeriesID }) {
                hydratedSeries = global
            }
            let volumesWithEditions = loadedVolumes.map { volume -> Volume in
                var copy = volume
                copy.editions = availableEditions(for: volume)
                return copy
            }
            cachedSeriesMediaKinds = DirectionPresentation.singleSeriesMediaKinds(
                seriesID: resolvedSeriesID,
                loadedVolumes: volumesWithEditions,
                scope: openScope,
                catalogStore: environment.catalogStore
            )
            if let source = environment.source(id: liveSeries.sourceID) {
                cachedDirectionContext = DirectionIdentity(catalogStore: environment.catalogStore).context(
                    for: liveSeries,
                    source: source
                )
            } else {
                cachedDirectionContext = nil
            }
            hasLoadedLocalVolumes = true
        } catch {
            hasLoadedLocalVolumes = true
            environment.lastErrorMessage = error.localizedDescription
        }
    }

    private func hydrateRemoteOnAppear() async {
        defer { hasCompletedInitialHydration = true }
        await refreshRemoteIfNeeded()
        loadVolumes()
    }

    private func refreshRemoteIfNeeded(userInitiated: Bool = false) async {
        guard isTaiyakuSource else { return }
        hydrationsUnderWay += 1
        defer { hydrationsUnderWay -= 1 }
        await environment.refreshSeriesDetail(
            series: liveSeries,
            taiyakuLibraryID: taiyakuLibraryID,
            taiyakuGroupID: openGroupID,
            userInitiated: userInitiated
        )
    }

    private func availableEditions(for volume: Volume) -> [Edition] {
        environment.effectiveEditions(for: volume).filter {
            $0.mediaKind == .comic || $0.mediaKind == .epub
        }
    }

    private var unreadVolumes: [Volume] {
        SeriesVolumeSelector.unreadVolumes(in: volumes)
    }

    private var downloadedVolumeCount: Int {
        volumes.filter { volume in
            availableEditions(for: volume).contains {
                environment.isEditionAvailableOffline(volume: volume, edition: $0)
            }
        }.count
    }

    private var nextReadableVolume: Volume? {
        SeriesVolumeSelector.nextReadableVolume(in: volumes)
    }

    private var canDownloadRemote: Bool {
        environment.source(id: series.sourceID)?.kind != .local
    }

    private func hasDownloadableEditions(in list: [Volume]) -> Bool {
        list.contains { volume in
            availableEditions(for: volume).contains { edition in
                !environment.isEditionAvailableOffline(volume: volume, edition: edition)
                    && !isActivelyDownloading(edition.downloadState)
            }
        }
    }

    private func isActivelyDownloading(_ state: DownloadState) -> Bool {
        switch state {
        case .queued, .downloading:
            return true
        default:
            return false
        }
    }

    private func volumeTitle(_ volume: Volume) -> String {
        if let num = volume.volumeNumber {
            let prefix = TaiyakuFormatters.volumeNumberText(num)
            if volume.title.localizedCaseInsensitiveContains(prefix) {
                return volume.title
            }
            return "\(prefix) · \(volume.title)"
        }
        return volume.title
    }

    private func volumeSubtitle(_ volume: Volume, editions: [Edition]) -> String? {
        VolumeProgressFormatter.seriesVolumeSubtitle(
            for: volume,
            editions: editions,
            showProgress: environment.preferences.readingProgress
        )
    }

    private func editionOptionSubtitle(for edition: Edition) -> String? {
        if edition.mediaKind == .epub {
            return edition.label.caseInsensitiveCompare("EPUB") == .orderedSame ? nil : "EPUB"
        }
        return edition.pageCount > 0 ? "\(edition.pageCount) pages" : nil
    }
}
#endif
