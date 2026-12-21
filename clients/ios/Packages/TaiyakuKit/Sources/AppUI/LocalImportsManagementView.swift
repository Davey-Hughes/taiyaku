#if canImport(UIKit)
import CoreModels
import SwiftUI
import TaiyakuDesign

/// Shared floating bottom capsule button for multi-select deletion across list and grid screens.
@MainActor
struct TaiyakuDeleteSelectedBar: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    let selectedCount: Int
    let isDisabled: Bool
    let onDelete: () -> Void

    var body: some View {
        HStack {
            Button(role: .destructive, action: onDelete) {
                Label(
                    "Delete Selected (\(selectedCount))",
                    systemImage: "trash"
                )
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
            }
            .taiyakuGlassButtonStyle(prominent: true)
            .buttonBorderShape(.capsule)
            .tint(.red)
            .controlSize(.large)
            .disabled(isDisabled)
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

/// Storage-oriented list pushed from Sources for inspecting and deleting local CBZ & EPUB imports.
@MainActor
public struct LocalImportsManagementView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    public let source: Source

    @State private var inventory = LocalImportInventory()
    @State private var hasLoadedInventory = false
    @State private var isSelecting = false
    @State private var selectedVolumeIDs: Set<String> = []
    @State private var pendingConfirmation: LocalImportDeleteConfirmation?
    @State private var deleteAlertModalID: UUID?
    @State private var hasDismissed = false

    public init(source: Source) {
        self.source = source
    }

    public var body: some View {
        let allVolumeIDs = inventory.allVolumeIDs
        let allSelected = !allVolumeIDs.isEmpty && selectedVolumeIDs.count == allVolumeIDs.count

        Group {
            if !hasLoadedInventory {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
            } else if inventory.isEmpty {
                emptyStateView
            } else {
                inventoryList
            }
        }
        .navigationTitle("Local Imports")
        .navigationBarBackButtonHidden(isSelecting)
        .toolbar {
            if !inventory.isEmpty {
                if isSelecting {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(allSelected ? "Deselect All" : "Select All") {
                            if allSelected {
                                selectedVolumeIDs.removeAll()
                            } else {
                                selectedVolumeIDs = Set(allVolumeIDs)
                            }
                        }
                        .disabled(environment.isImportingLocalArchives)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(isSelecting ? "Done" : "Select") {
                        if isSelecting {
                            isSelecting = false
                            selectedVolumeIDs.removeAll()
                        } else {
                            isSelecting = true
                        }
                    }
                    // Never disable Done while the back button is hidden.
                    .disabled(!isSelecting && environment.isImportingLocalArchives)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if isSelecting && !inventory.isEmpty {
                TaiyakuDeleteSelectedBar(
                    selectedCount: selectedVolumeIDs.count,
                    isDisabled: selectedVolumeIDs.isEmpty || environment.isImportingLocalArchives
                ) {
                    let ids = Array(selectedVolumeIDs)
                    if !ids.isEmpty {
                        pendingConfirmation = .selectedVolumes(ids: ids)
                    }
                }
            }
        }
        .alert(
            pendingConfirmation?.title ?? "",
            isPresented: Binding(
                get: { pendingConfirmation != nil },
                set: { if !$0 { pendingConfirmation = nil } }
            ),
            presenting: pendingConfirmation
        ) { confirmation in
            Button(confirmation.actionTitle, role: .destructive) {
                performDelete(confirmation)
                pendingConfirmation = nil
            }
            Button("Cancel", role: .cancel) {
                pendingConfirmation = nil
            }
        } message: { confirmation in
            Text(confirmation.message)
        }
        .coordinatedChildModal(
            isPresented: Binding(
                get: { pendingConfirmation != nil },
                set: { if !$0 { pendingConfirmation = nil } }
            ),
            activeModalID: $deleteAlertModalID,
            environment: environment
        )
        .task(id: environment.dataVersion) {
            let loaded = await environment.loadLocalImportInventory(forSourceID: source.id)
            guard !Task.isCancelled else { return }
            inventory = loaded
            hasLoadedInventory = true
            let validIDs = Set(loaded.allVolumeIDs)
            selectedVolumeIDs.formIntersection(validIDs)
            if validIDs.isEmpty {
                isSelecting = false
            }
        }
        .onChange(of: environment.isImportingLocalArchives) { _, isImporting in
            if isImporting {
                isSelecting = false
                selectedVolumeIDs.removeAll()
            }
        }
        .onChange(of: environment.sources) { _, _ in
            if environment.source(id: source.id) == nil {
                dismissOnce()
            }
        }
    }

    // MARK: - List Content

    private var inventoryList: some View {
        List {
            Section {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Local Storage")
                                .font(.subheadline.weight(.medium))
                            Text(Self.itemCountText(inventory.totalVolumeCount))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "internaldrive")
                    }
                    Spacer()
                    Text(TaiyakuFormatters.byteCount(inventory.totalBytes))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(inventory.seriesGroups) { group in
                Section {
                    ForEach(group.items) { item in
                        localImportRowWithActions(item)
                    }
                } header: {
                    HStack(spacing: 8) {
                        Text(group.series.title)
                            .lineLimit(1)
                        Spacer()
                        Text(TaiyakuFormatters.byteCount(group.totalBytes))
                            .monospacedDigit()
                            .fixedSize()
                        if !isSelecting {
                            Button(role: .destructive) {
                                pendingConfirmation = .series(
                                    id: group.id,
                                    title: group.series.title,
                                    fileCount: group.items.count
                                )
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
                            .disabled(environment.isImportingLocalArchives)
                            .accessibilityLabel("Delete all items in \(group.series.title)")
                        }
                    }
                }
            }

            if !inventory.standaloneItems.isEmpty {
                let standaloneBytes = inventory.standaloneItems.reduce(Int64(0)) { $0 + $1.byteSize }
                Section {
                    ForEach(inventory.standaloneItems) { item in
                        localImportRowWithActions(item)
                    }
                } header: {
                    HStack(spacing: 8) {
                        Text("Books & Comics")
                        Spacer()
                        Text(TaiyakuFormatters.byteCount(standaloneBytes))
                            .monospacedDigit()
                            .fixedSize()
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    // MARK: - Row

    @ViewBuilder
    private func localImportRowWithActions(_ item: LocalImportItem) -> some View {
        let row = localImportRow(item)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !isSelecting && !environment.isImportingLocalArchives {
                    Button(role: .destructive) {
                        pendingConfirmation = .volume(id: item.id, title: item.volume.title)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }

        // Omitting `.contextMenu` during Select mode prevents long-press preview lifts while selecting.
        if isSelecting {
            row
        } else {
            row.contextMenu {
                Button {
                    environment.openReader(volume: item.volume)
                } label: {
                    Label("Read", systemImage: "book")
                }

                Divider()

                Button(role: .destructive) {
                    pendingConfirmation = .volume(id: item.id, title: item.volume.title)
                } label: {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(environment.isImportingLocalArchives)
            }
        }
    }

    private func localImportRow(_ item: LocalImportItem) -> some View {
        let isSelected = selectedVolumeIDs.contains(item.id)
        let isEPUB = Self.isEPUB(item.volume)
        let detail = Self.detailText(for: item, isEPUB: isEPUB)

        return Button {
            if isSelecting {
                if isSelected {
                    selectedVolumeIDs.remove(item.id)
                } else {
                    selectedVolumeIDs.insert(item.id)
                }
            } else {
                environment.openReader(volume: item.volume)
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
                    url: item.volume.coverURL ?? item.series.coverURL,
                    sourceID: source.id,
                    title: item.volume.title,
                    author: item.volume.author ?? item.series.author,
                    cornerRadius: 5
                )
                .frame(width: 40)

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.volume.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        Text(isEPUB ? "EPUB" : "CBZ")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.14), in: Capsule())

                        if let detail {
                            Text(detail)
                                .lineLimit(1)
                            Text("·")
                        }

                        Text(TaiyakuFormatters.byteCount(item.byteSize))
                            .monospacedDigit()
                            .fixedSize()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if !isSelecting {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isSelecting ? (isSelected ? "Selected" : "Not selected") : "")
        .accessibilityHint(isSelecting ? "Toggles selection" : "Opens reader")
        .accessibilityAddTraits(isSelecting && isSelected ? .isSelected : [])
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label("No Local Imports", systemImage: "doc.on.doc")
        } description: {
            Text("Import .cbz, .zip, or .epub files from Sources to read them offline.")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
    }

    // MARK: - Actions & Helpers

    private func performDelete(_ confirmation: LocalImportDeleteConfirmation) {
        do {
            let result: LocalImportDeletionResult
            switch confirmation {
            case let .volume(id, _):
                result = try environment.deleteLocalImports(volumeIDs: [id])
                selectedVolumeIDs.remove(id)
            case let .series(id, _, _):
                result = try environment.deleteLocalImports(seriesIDs: [id])
            case let .selectedVolumes(ids):
                result = try environment.deleteLocalImports(volumeIDs: Set(ids))
                selectedVolumeIDs.removeAll()
                isSelecting = false
            case let .selectedSeries(ids, _):
                result = try environment.deleteLocalImports(seriesIDs: Set(ids))
                selectedVolumeIDs.removeAll()
                isSelecting = false
            }
            if result.deletedSourceID != nil || environment.source(id: source.id) == nil {
                dismissOnce()
            }
        } catch {
            environment.lastErrorMessage = error.localizedDescription
        }
    }

    private func dismissOnce() {
        // Guard against duplicate pops if `performDelete` and `onChange(of: environment.sources)` fire together.
        guard !hasDismissed else { return }
        hasDismissed = true
        dismiss()
    }

    private static func isEPUB(_ volume: Volume) -> Bool {
        if let edition = volume.editions.first(where: \.isDefault) ?? volume.editions.first {
            return edition.mediaKind == .epub
        }
        return volume.mediaKind == .epub
    }

    private static func detailText(for item: LocalImportItem, isEPUB: Bool) -> String? {
        if isEPUB {
            let author = (item.volume.author ?? item.series.author)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return author?.isEmpty == false ? author : nil
        }
        let edition = item.volume.editions.first(where: \.isDefault) ?? item.volume.editions.first
        if let pageCount = edition?.pageCount, pageCount > 0 {
            return "\(pageCount) \(pageCount == 1 ? "page" : "pages")"
        }
        return nil
    }

    private static func itemCountText(_ count: Int) -> String {
        "\(count) \(count == 1 ? "item" : "items")"
    }
}
#endif
