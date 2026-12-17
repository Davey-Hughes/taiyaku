#if canImport(UIKit)
import CoreModels
import DownloadEngine
import Storage
import SwiftUI
import TaiyakuDesign

/// Displays active/queued/paused/failed downloads with inline controls and completed offline
/// volumes grouped by Series with byte-size accounting and swipe-to-delete.
@MainActor
public struct DownloadsView: View {
    private struct VolumeMetadata {
        let series: Series?
        let volume: Volume
        let editionLabel: String
    }

    private struct DownloadedSeriesGroup: Identifiable {
        let id: String
        let seriesTitle: String
        let totalBytes: Int64
        let items: [(record: DownloadRecord, byteSize: Int64, metadata: VolumeMetadata?)]
    }

    private enum DeleteConfirmation {
        case selected([String])
        case series(DownloadedSeriesGroup)

        var title: String {
            switch self {
            case let .selected(ids):
                return "Delete \(ids.count) \(ids.count == 1 ? "Download" : "Downloads")?"
            case .series:
                return "Delete All Downloads?"
            }
        }

        var actionTitle: String {
            switch self {
            case .selected:
                return "Delete"
            case .series:
                return "Delete All"
            }
        }

        var message: String {
            switch self {
            case .selected:
                return "Offline files will be removed to free storage. Your reading progress will be kept."
            case let .series(group):
                return "Remove \(group.items.count) offline \(group.items.count == 1 ? "file" : "files") (\(TaiyakuFormatters.byteCount(group.totalBytes))) for \(group.seriesTitle)? Your reading progress will be kept."
            }
        }
    }

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var metadataByKey: [String: VolumeMetadata] = [:]
    @State private var isSelectingDownloads = false
    @State private var selectedDownloadIDs: Set<String> = []
    @State private var pendingDeleteConfirmation: DeleteConfirmation?
    @State private var deleteAlertModalID: UUID?

    public init() {}

    public var body: some View {
        Group {
            if activeRecords.isEmpty && downloadedGroups.isEmpty {
                emptyStateView
            } else {
                downloadsList
            }
        }
        .navigationTitle("Downloads")
        .toolbar {
            if !downloadedGroups.isEmpty {
                if isSelectingDownloads {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(allDownloadsSelected ? "Deselect All" : "Select All") {
                            if allDownloadsSelected {
                                selectedDownloadIDs.removeAll()
                            } else {
                                selectedDownloadIDs = Set(allCompletedDownloadIDs)
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isSelectingDownloads ? "Done" : "Select") {
                        if isSelectingDownloads {
                            isSelectingDownloads = false
                            selectedDownloadIDs.removeAll()
                        } else {
                            isSelectingDownloads = true
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isSelectingDownloads && !downloadedGroups.isEmpty {
                HStack {
                    Button(role: .destructive) {
                        let ids = Array(selectedDownloadIDs)
                        if !ids.isEmpty {
                            pendingDeleteConfirmation = .selected(ids)
                        }
                    } label: {
                        Label(
                            "Delete Selected (\(selectedDownloadIDs.count))",
                            systemImage: "trash"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                    }
                    .taiyakuGlassButtonStyle(prominent: true)
                    .buttonBorderShape(.capsule)
                    .tint(.red)
                    .controlSize(.large)
                    .disabled(selectedDownloadIDs.isEmpty)
                    .frame(maxWidth: horizontalSizeClass == .regular ? 420 : .infinity)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
                .padding(
                    .bottom,
                    TaiyakuChromeMetrics.bottomFloatMargin(
                        isRegularWidth: TaiyakuChromeMetrics.usesPadLayout(
                            isRegularWidth: horizontalSizeClass == .regular,
                            isRegularHeight: verticalSizeClass == .regular
                        )
                    )
                )
            }
        }
        .alert(
            pendingDeleteConfirmation?.title ?? "",
            isPresented: Binding(
                get: { pendingDeleteConfirmation != nil },
                set: { if !$0 { pendingDeleteConfirmation = nil } }
            ),
            presenting: pendingDeleteConfirmation
        ) { confirmation in
            Button(confirmation.actionTitle, role: .destructive) {
                switch confirmation {
                case let .selected(ids):
                    deleteDownloads(ids: ids)
                    selectedDownloadIDs.removeAll()
                    isSelectingDownloads = false
                case let .series(group):
                    deleteDownloads(ids: group.items.map(\.record.id))
                }
                pendingDeleteConfirmation = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteConfirmation = nil
            }
        } message: { confirmation in
            Text(confirmation.message)
        }
        .coordinatedChildModal(
            isPresented: Binding(
                get: { pendingDeleteConfirmation != nil },
                set: { if !$0 { pendingDeleteConfirmation = nil } }
            ),
            activeModalID: $deleteAlertModalID,
            environment: environment
        )
        .onChange(of: allCompletedDownloadIDs) { _, newIDs in
            let valid = Set(newIDs)
            selectedDownloadIDs.formIntersection(valid)
            if valid.isEmpty {
                isSelectingDownloads = false
            }
        }
        .task(id: environment.dataVersion) {
            rebuildMetadataIndex()
        }
    }

    // MARK: - Derived Collections

    private var activeRecords: [DownloadRecord] {
        environment.downloadManager.downloads.values
            .filter { record in
                switch record.state {
                case .queued, .downloading, .paused, .failed:
                    return true
                case .remote, .completed:
                    return false
                }
            }
            .sorted { lhs, rhs in
                let lhsRank = stateSortRank(lhs.state)
                let rhsRank = stateSortRank(rhs.state)
                if lhsRank != rhsRank {
                    return lhsRank < rhsRank
                }
                if lhsRank == 0 {
                    return lhs.id < rhs.id
                }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    private var downloadedGroups: [DownloadedSeriesGroup] {
        let completed: [(DownloadRecord, Int64)] = environment.downloadManager.downloads.values.compactMap { record in
            if case let .completed(_, byteSize) = record.state {
                return (record, byteSize)
            }
            return nil
        }

        var grouped: [String: (title: String, items: [(record: DownloadRecord, byteSize: Int64, metadata: VolumeMetadata?)])] = [:]
        for (record, byteSize) in completed {
            let meta = metadata(for: record)
            let groupID = meta?.series?.id ?? "ungrouped:\(record.sourceID)"
            let groupTitle = meta?.series?.title ?? "Other Downloads"
            var entry = grouped[groupID] ?? (title: groupTitle, items: [])
            entry.items.append((record: record, byteSize: byteSize, metadata: meta))
            grouped[groupID] = entry
        }

        return grouped.map { key, value in
            let sortedItems = value.items.sorted { lhs, rhs in
                let lNum = lhs.metadata?.volume.volumeNumber ?? Double.greatestFiniteMagnitude
                let rNum = rhs.metadata?.volume.volumeNumber ?? Double.greatestFiniteMagnitude
                if lNum != rNum {
                    return lNum < rNum
                }
                let lTitle = lhs.metadata?.volume.title ?? lhs.record.volumeID
                let rTitle = rhs.metadata?.volume.title ?? rhs.record.volumeID
                return lTitle.localizedStandardCompare(rTitle) == .orderedAscending
            }
            let total = sortedItems.reduce(Int64(0)) { $0 + $1.byteSize }
            return DownloadedSeriesGroup(
                id: key,
                seriesTitle: value.title,
                totalBytes: total,
                items: sortedItems
            )
        }
        .sorted { $0.seriesTitle.localizedStandardCompare($1.seriesTitle) == .orderedAscending }
    }

    private var totalOfflineBytes: Int64 {
        downloadedGroups.reduce(0) { $0 + $1.totalBytes }
    }

    private var allCompletedDownloadIDs: [String] {
        downloadedGroups.flatMap { $0.items.map(\.record.id) }
    }

    private var allDownloadsSelected: Bool {
        let allIDs = allCompletedDownloadIDs
        return !allIDs.isEmpty && selectedDownloadIDs.count == allIDs.count
    }

    // MARK: - List Content

    private var downloadsList: some View {
        List {
            if !activeRecords.isEmpty {
                Section {
                    ForEach(activeRecords) { record in
                        activeDownloadRow(record)
                    }
                } header: {
                    HStack {
                        Text("Active Queue")
                        Spacer()
                        Text("\(activeRecords.count)")
                            .monospacedDigit()
                    }
                }
            }

            if !downloadedGroups.isEmpty {
                Section {
                    HStack {
                        Label("Offline Storage", systemImage: "internaldrive")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(TaiyakuFormatters.byteCount(totalOfflineBytes))
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(downloadedGroups) { group in
                    Section {
                        ForEach(group.items, id: \.record.id) { item in
                            downloadedRow(record: item.record, byteSize: item.byteSize, metadata: item.metadata)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    if !isSelectingDownloads {
                                        Button(role: .destructive) {
                                            deleteDownload(item.record)
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                                }
                        }
                    } header: {
                        HStack(spacing: 8) {
                            Text(group.seriesTitle)
                                .lineLimit(1)
                            Spacer()
                            Text(TaiyakuFormatters.byteCount(group.totalBytes))
                                .monospacedDigit()
                                .fixedSize()
                            if !isSelectingDownloads {
                                Button(role: .destructive) {
                                    pendingDeleteConfirmation = .series(group)
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "trash")
                                            .accessibilityHidden(true)
                                        Text("Delete All")
                                    }
                                    .font(.caption.weight(.medium))
                                }
                                .textCase(nil)
                                .fixedSize()
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: - Active Row

    private func activeDownloadRow(_ record: DownloadRecord) -> some View {
        let meta = metadata(for: record)
        let title = meta?.volume.title ?? record.volumeID
        let editionLabel = meta?.editionLabel ?? record.editionKey
        let coverURL = environment.preferredCoverURL(
            for: record,
            fallback: meta?.volume.coverURL ?? meta?.series?.coverURL
        )

        // Between the cover and the buttons, words of this size break every few letters.
        let isStateBelow = dynamicTypeSize.isAccessibilitySize

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                AuthenticatedCoverImage(
                    url: coverURL,
                    authHeader: environment.authHeader(for: record.sourceID),
                    title: title,
                    author: meta?.volume.author,
                    cornerRadius: 5
                )
                .frame(width: 40)

                VStack(alignment: .leading, spacing: 4) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                            // A list starts the line at the lowest text, which can be the state below the cover.
                            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                        HStack(spacing: 6) {
                            if let seriesTitle = meta?.series?.title, seriesTitle != title {
                                Text(seriesTitle)
                                    .lineLimit(1)
                                Text("·")
                            }
                            Text(editionLabel)
                                .lineLimit(1)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    if !isStateBelow {
                        activeProgressView(for: record.state)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                activeControlButtons(for: record)
            }

            if isStateBelow {
                activeProgressView(for: record.state)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func activeProgressView(for state: DownloadState) -> some View {
        switch state {
        case .queued:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                Text("Waiting in queue…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case let .downloading(bytesReceived, totalBytes):
            VStack(alignment: .leading, spacing: 4) {
                if let totalBytes, totalBytes > 0 {
                    ProgressView(
                        value: min(max(Double(bytesReceived), 0), Double(totalBytes)),
                        total: Double(totalBytes)
                    )
                    .tint(TaiyakuTheme.accent)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(TaiyakuTheme.accent)
                }

                HStack(spacing: 4) {
                    if let totalBytes, totalBytes > 0 {
                        let ratio = min(max(Double(bytesReceived) / Double(totalBytes), 0), 1)
                        let percent = Int((ratio * 100).rounded())
                        Text("\(TaiyakuFormatters.byteCount(bytesReceived)) / \(TaiyakuFormatters.byteCount(totalBytes))")
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 4)
                        Text("\(percent)%")
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize()
                    } else {
                        Text("\(TaiyakuFormatters.byteCount(bytesReceived)) downloaded")
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .transaction { $0.animation = nil }
            }
            .transaction { $0.animation = nil }

        case .paused:
            HStack(spacing: 6) {
                Image(systemName: "pause.circle")
                    .accessibilityHidden(true)
                Text("Paused")
            }
            .font(.caption)
            .foregroundStyle(.orange)
            .accessibilityElement(children: .combine)

        case .failed(let reason):
            DownloadFailureLabel(reason: reason)

        case .remote, .completed:
            EmptyView()
        }
    }

    @ViewBuilder
    private func activeControlButtons(for record: DownloadRecord) -> some View {
        HStack(spacing: 10) {
            switch record.state {
            case .downloading, .queued:
                Button {
                    do {
                        try environment.downloadManager.pause(id: record.id)
                    } catch {
                        environment.lastErrorMessage = error.localizedDescription
                    }
                } label: {
                    Image(systemName: "pause.fill")
                        .font(.caption.weight(.semibold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .accessibilityLabel("Pause Download")

            case .paused:
                Button {
                    do {
                        try environment.resumeDownload(record: record)
                    } catch {
                        environment.lastErrorMessage = error.localizedDescription
                    }
                } label: {
                    Image(systemName: "play.fill")
                        .font(.caption.weight(.semibold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .accessibilityLabel("Resume Download")

            case .failed:
                Button {
                    do {
                        try environment.retryDownload(record: record)
                    } catch {
                        environment.lastErrorMessage = error.localizedDescription
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .accessibilityLabel("Retry Download")

            case .remote, .completed:
                EmptyView()
            }

            Button(role: .destructive) {
                do {
                    try environment.downloadManager.cancel(id: record.id)
                } catch {
                    environment.lastErrorMessage = error.localizedDescription
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .controlSize(.small)
            .accessibilityLabel("Cancel Download")
        }
    }

    // MARK: - Downloaded Row

    private func downloadedRow(
        record: DownloadRecord,
        byteSize: Int64,
        metadata: VolumeMetadata?
    ) -> some View {
        let isSelected = selectedDownloadIDs.contains(record.id)
        let coverURL = environment.preferredCoverURL(
            for: record,
            fallback: metadata?.volume.coverURL ?? metadata?.series?.coverURL
        )

        return Button {
            if isSelectingDownloads {
                if isSelected {
                    selectedDownloadIDs.remove(record.id)
                } else {
                    selectedDownloadIDs.insert(record.id)
                }
            } else {
                environment.openDownloadedRecord(record, catalogVolume: metadata?.volume)
            }
        } label: {
            HStack(spacing: 12) {
                if isSelectingDownloads {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? TaiyakuTheme.accent : .secondary)
                }

                AuthenticatedCoverImage(
                    url: coverURL,
                    authHeader: environment.authHeader(for: record.sourceID),
                    title: metadata?.volume.title ?? record.volumeID,
                    author: metadata?.volume.author,
                    cornerRadius: 5
                )
                .frame(width: 40)

                VStack(alignment: .leading, spacing: 3) {
                    Text(metadata?.volume.title ?? record.volumeID)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        Text(metadata?.editionLabel ?? record.editionKey)
                        Text("·")
                        Text(TaiyakuFormatters.byteCount(byteSize))
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if !isSelectingDownloads {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.green)

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isSelectingDownloads && !record.state.isCompleted)
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label("No Downloads", systemImage: "arrow.down.circle")
        } description: {
            Text("Download volumes from any series to read offline. Deleting a download frees storage while keeping your reading progress.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
    }

    // MARK: - Helpers

    private func deleteDownload(_ record: DownloadRecord) {
        do {
            try environment.deleteDownload(
                sourceID: record.sourceID,
                volumeID: record.volumeID,
                editionKey: record.editionKey
            )
        } catch {
            environment.lastErrorMessage = error.localizedDescription
        }
    }

    private func deleteDownloads(ids: [String]) {
        guard !ids.isEmpty else { return }
        do {
            try environment.deleteDownloads(ids: ids)
        } catch {
            environment.lastErrorMessage = error.localizedDescription
        }
    }

    private func metadata(for record: DownloadRecord) -> VolumeMetadata? {
        metadataByKey["\(record.sourceID)|\(record.volumeID)|\(record.editionKey)"]
            ?? metadataByKey["\(record.sourceID)|\(record.volumeID)"]
    }

    private func rebuildMetadataIndex() {
        var index: [String: VolumeMetadata] = [:]
        let allSeries = (try? environment.catalogStore.fetchSeries(sourceID: nil, includeEPUBOnly: true)) ?? []
        for series in allSeries {
            let volumes = (try? environment.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true)) ?? []
            for volume in volumes {
                let fallbackMeta = VolumeMetadata(
                    series: series,
                    volume: volume,
                    editionLabel: volume.editions.first?.label ?? "Default"
                )
                index["\(volume.sourceID)|\(volume.id)"] = fallbackMeta
                for edition in volume.editions {
                    index["\(volume.sourceID)|\(volume.id)|\(edition.key)"] = VolumeMetadata(
                        series: series,
                        volume: volume,
                        editionLabel: edition.label
                    )
                }
            }
        }
        metadataByKey = index
    }

    private func stateSortRank(_ state: DownloadState) -> Int {
        switch state {
        case .downloading: return 0
        case .queued: return 1
        case .paused: return 2
        case .failed: return 3
        case .completed: return 4
        case .remote: return 5
        }
    }
}

/// Why a download failed. A long reason ends with what to do about it, so none of it is cut off.
struct DownloadFailureLabel: View {
    let reason: String

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .accessibilityHidden(true)
            Text(reason)
        }
        .font(.caption)
        .foregroundStyle(.red)
        .accessibilityElement(children: .combine)
    }
}
#endif
