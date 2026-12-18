import CoreModels
import DownloadEngine
import Foundation
import Storage

/// Resolved catalog metadata for a download entry in the Downloads screen.
public struct DownloadItemMetadata: Sendable, Equatable {
    public let series: Series?
    public let volume: Volume
    public let editionLabel: String

    public init(series: Series?, volume: Volume, editionLabel: String) {
        self.series = series
        self.volume = volume
        self.editionLabel = editionLabel
    }
}

/// One completed download item inside a `DownloadedSeriesGroup`.
public struct DownloadedSeriesGroupItem: Sendable, Equatable, Identifiable {
    public var id: String { record.id }
    public let record: DownloadRecord
    public let byteSize: Int64
    public let metadata: DownloadItemMetadata?

    public init(record: DownloadRecord, byteSize: Int64, metadata: DownloadItemMetadata?) {
        self.record = record
        self.byteSize = byteSize
        self.metadata = metadata
    }
}

/// Completed downloads grouped under a parent series (or "Other Downloads" when unlinked).
public struct DownloadedSeriesGroup: Sendable, Equatable, Identifiable {
    public let id: String
    public let seriesTitle: String
    public let totalBytes: Int64
    public let items: [DownloadedSeriesGroupItem]

    public init(
        id: String,
        seriesTitle: String,
        totalBytes: Int64,
        items: [DownloadedSeriesGroupItem]
    ) {
        self.id = id
        self.seriesTitle = seriesTitle
        self.totalBytes = totalBytes
        self.items = items
    }
}

/// Builds the lookup table mapping download keys to catalog metadata from a targeted batch query.
public enum DownloadsMetadataIndexBuilder: Sendable {
    public static func build(
        from volumesByID: [String: CatalogStore.DownloadVolumeMetadata]
    ) -> [String: DownloadItemMetadata] {
        var index: [String: DownloadItemMetadata] = [:]
        index.reserveCapacity(volumesByID.count * 2)
        for entry in volumesByID.values {
            let volume = entry.volume
            let series = entry.series
            let fallbackMeta = DownloadItemMetadata(
                series: series,
                volume: volume,
                editionLabel: volume.editions.first?.label ?? "Default"
            )
            index["\(volume.sourceID)|\(volume.id)"] = fallbackMeta
            for edition in volume.editions {
                index["\(volume.sourceID)|\(volume.id)|\(edition.key)"] = DownloadItemMetadata(
                    series: series,
                    volume: volume,
                    editionLabel: edition.label
                )
            }
        }
        return index
    }

    public static func metadata(
        for record: DownloadRecord,
        in index: [String: DownloadItemMetadata]
    ) -> DownloadItemMetadata? {
        index["\(record.sourceID)|\(record.volumeID)|\(record.editionKey)"]
            ?? index["\(record.sourceID)|\(record.volumeID)"]
    }
}

/// Groups completed download records by series in display order.
public enum DownloadedSeriesGrouper: Sendable {
    public static func group(
        completedDownloads: [String: DownloadRecord],
        metadataByKey: [String: DownloadItemMetadata]
    ) -> [DownloadedSeriesGroup] {
        let completed: [(DownloadRecord, Int64)] = completedDownloads.values.compactMap { record in
            if case let .completed(_, byteSize) = record.state {
                return (record, byteSize)
            }
            return nil
        }

        var grouped: [String: (title: String, items: [DownloadedSeriesGroupItem])] = [:]
        for (record, byteSize) in completed {
            let meta = DownloadsMetadataIndexBuilder.metadata(for: record, in: metadataByKey)
            let groupID = meta?.series?.id ?? "ungrouped:\(record.sourceID)"
            let groupTitle = meta?.series?.title ?? "Other Downloads"
            var entry = grouped[groupID] ?? (title: groupTitle, items: [])
            entry.items.append(DownloadedSeriesGroupItem(record: record, byteSize: byteSize, metadata: meta))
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
                let titleOrder = lTitle.localizedStandardCompare(rTitle)
                if titleOrder != .orderedSame {
                    return titleOrder == .orderedAscending
                }
                return lhs.record.id < rhs.record.id
            }
            let total = sortedItems.reduce(Int64(0)) { $0 + $1.byteSize }
            return DownloadedSeriesGroup(
                id: key,
                seriesTitle: value.title,
                totalBytes: total,
                items: sortedItems
            )
        }
        .sorted { lhs, rhs in
            let titleOrder = lhs.seriesTitle.localizedStandardCompare(rhs.seriesTitle)
            if titleOrder != .orderedSame {
                return titleOrder == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }
}

/// Caches grouped completed downloads so progress updates on active transfers do not rebuild them.
@MainActor
public final class DownloadedGroupsCache {
    private var lastCompletedDownloads: [String: DownloadRecord]?
    private var lastMetadataVersion: Int?
    private var cachedGroups: [DownloadedSeriesGroup] = []
    public private(set) var rebuildCount: Int = 0

    public init() {}

    public func groups(
        for completedDownloads: [String: DownloadRecord],
        metadataByKey: [String: DownloadItemMetadata],
        metadataVersion: Int
    ) -> [DownloadedSeriesGroup] {
        if lastCompletedDownloads == completedDownloads,
           lastMetadataVersion == metadataVersion
        {
            return cachedGroups
        }
        let rebuilt = DownloadedSeriesGrouper.group(
            completedDownloads: completedDownloads,
            metadataByKey: metadataByKey
        )
        lastCompletedDownloads = completedDownloads
        lastMetadataVersion = metadataVersion
        cachedGroups = rebuilt
        rebuildCount += 1
        return rebuilt
    }
}

#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

/// Displays active/queued/paused/failed downloads with inline controls and completed offline
/// volumes grouped by Series with byte-size accounting and swipe-to-delete.
@MainActor
public struct DownloadsView: View {
    private struct MetadataLoadKey: Equatable {
        let dataVersion: Int
        let volumeIDs: [String]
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

    @State private var groupsCache = DownloadedGroupsCache()
    @State private var isSelectingDownloads = false
    @State private var selectedDownloadIDs: Set<String> = []
    @State private var pendingDeleteConfirmation: DeleteConfirmation?
    @State private var deleteAlertModalID: UUID?

    public init() {}

    public var body: some View {
        let activeRecords = environment.downloadManager.activeQueueRecords
        let completedDownloads = environment.downloadManager.completedDownloads
        let metadataByKey = environment.cachedDownloadMetadataByKey
        let downloadedGroups = groupsCache.groups(
            for: completedDownloads,
            metadataByKey: metadataByKey,
            metadataVersion: environment.cachedDownloadMetadataVersion
        )
        let allCompletedIDs = downloadedGroups.flatMap { $0.items.map(\.record.id) }
        let allSelected = !allCompletedIDs.isEmpty && selectedDownloadIDs.count == allCompletedIDs.count
        let totalOfflineBytes = downloadedGroups.reduce(Int64(0)) { $0 + $1.totalBytes }
        let metadataLoadKey = MetadataLoadKey(
            dataVersion: environment.dataVersion,
            volumeIDs: Array(Set(activeRecords.map(\.volumeID) + completedDownloads.values.map(\.volumeID))).sorted()
        )

        Group {
            if activeRecords.isEmpty && downloadedGroups.isEmpty {
                emptyStateView
            } else {
                downloadsList(
                    activeRecords: activeRecords,
                    downloadedGroups: downloadedGroups,
                    totalOfflineBytes: totalOfflineBytes,
                    metadataByKey: metadataByKey
                )
            }
        }
        .navigationTitle("Downloads")
        .toolbar {
            if !downloadedGroups.isEmpty {
                if isSelectingDownloads {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(allSelected ? "Deselect All" : "Select All") {
                            if allSelected {
                                selectedDownloadIDs.removeAll()
                            } else {
                                selectedDownloadIDs = Set(allCompletedIDs)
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
        .onChange(of: allCompletedIDs) { _, newIDs in
            let valid = Set(newIDs)
            selectedDownloadIDs.formIntersection(valid)
            if valid.isEmpty {
                isSelectingDownloads = false
            }
        }
        .task(id: metadataLoadKey) {
            await environment.loadDownloadMetadataIfNeeded(forVolumeIDs: metadataLoadKey.volumeIDs)
        }
    }

    // MARK: - List Content

    private func downloadsList(
        activeRecords: [DownloadRecord],
        downloadedGroups: [DownloadedSeriesGroup],
        totalOfflineBytes: Int64,
        metadataByKey: [String: DownloadItemMetadata]
    ) -> some View {
        List {
            if !activeRecords.isEmpty {
                Section {
                    ForEach(activeRecords) { record in
                        let meta = DownloadsMetadataIndexBuilder.metadata(for: record, in: metadataByKey)
                        let remoteFallback = meta?.volume.coverURL ?? meta?.series?.coverURL
                        ActiveDownloadRow(
                            record: record,
                            metadata: meta,
                            progress: environment.downloadManager.liveProgress(for: record.id),
                            coverURL: environment.preferredCoverURL(
                                for: record,
                                fallback: remoteFallback
                            ),
                            fallbackCoverURL: environment.fallbackCoverURL(
                                for: record,
                                remoteFallback: remoteFallback
                            ),
                            authHeader: environment.authHeader(for: record.sourceID),
                            onPause: {
                                do {
                                    try environment.downloadManager.pause(id: record.id)
                                } catch {
                                    environment.lastErrorMessage = error.localizedDescription
                                }
                            },
                            onResume: {
                                do {
                                    try environment.resumeDownload(record: record)
                                } catch {
                                    environment.lastErrorMessage = error.localizedDescription
                                }
                            },
                            onRetry: {
                                do {
                                    try environment.retryDownload(record: record)
                                } catch {
                                    environment.lastErrorMessage = error.localizedDescription
                                }
                            },
                            onCancel: {
                                do {
                                    try environment.downloadManager.cancel(id: record.id)
                                } catch {
                                    environment.lastErrorMessage = error.localizedDescription
                                }
                            }
                        )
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
                        ForEach(group.items) { item in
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

    // MARK: - Downloaded Row

    private func downloadedRow(
        record: DownloadRecord,
        byteSize: Int64,
        metadata: DownloadItemMetadata?
    ) -> some View {
        let isSelected = selectedDownloadIDs.contains(record.id)
        let remoteFallback = metadata?.volume.coverURL ?? metadata?.series?.coverURL
        let coverURL = environment.preferredCoverURL(
            for: record,
            fallback: remoteFallback
        )
        let fallbackCoverURL = environment.fallbackCoverURL(
            for: record,
            remoteFallback: remoteFallback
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
                    fallbackURL: fallbackCoverURL,
                    authHeader: environment.authHeader(for: record.sourceID),
                    sourceID: record.sourceID,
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
}

/// Active download row whose live transfer progress is isolated to a child view observing only
/// that download's `DownloadProgress` instance.
@MainActor
private struct ActiveDownloadRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let record: DownloadRecord
    let metadata: DownloadItemMetadata?
    let progress: DownloadProgress
    let coverURL: URL?
    let fallbackCoverURL: URL?
    let authHeader: SourceAuthorization?
    let onPause: () -> Void
    let onResume: () -> Void
    let onRetry: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let title = metadata?.volume.title ?? record.volumeID
        let editionLabel = metadata?.editionLabel ?? record.editionKey
        // Between the cover and the buttons, words of this size break every few letters.
        let isStateBelow = dynamicTypeSize.isAccessibilitySize

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                AuthenticatedCoverImage(
                    url: coverURL,
                    fallbackURL: fallbackCoverURL,
                    authHeader: authHeader,
                    sourceID: record.sourceID,
                    title: title,
                    author: metadata?.volume.author,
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
                            if let seriesTitle = metadata?.series?.title, seriesTitle != title {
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
                        ActiveDownloadProgressView(state: record.state, progress: progress)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                activeControlButtons
            }

            if isStateBelow {
                ActiveDownloadProgressView(state: record.state, progress: progress)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var activeControlButtons: some View {
        HStack(spacing: 10) {
            switch record.state {
            case .downloading, .queued:
                Button(action: onPause) {
                    Image(systemName: "pause.fill")
                        .font(.caption.weight(.semibold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .accessibilityLabel("Pause Download")

            case .paused:
                Button(action: onResume) {
                    Image(systemName: "play.fill")
                        .font(.caption.weight(.semibold))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.circle)
                .controlSize(.small)
                .accessibilityLabel("Resume Download")

            case .failed:
                Button(action: onRetry) {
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

            Button(role: .destructive, action: onCancel) {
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
}

/// Renders transfer progress for one active download, reading only its own `DownloadProgress`.
@MainActor
private struct ActiveDownloadProgressView: View {
    let state: DownloadState
    let progress: DownloadProgress

    var body: some View {
        switch state {
        case .queued:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                Text("Waiting in queue…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .downloading:
            let bytesReceived = progress.bytesReceived
            let totalBytes = progress.totalBytes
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
