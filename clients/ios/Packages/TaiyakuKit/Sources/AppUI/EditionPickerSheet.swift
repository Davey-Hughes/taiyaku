#if canImport(UIKit)
import CoreModels
import SwiftUI
import TaiyakuDesign

/// Represents a selectable edition choice inside `EditionPickerSheet`.
public struct EditionPickerOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let key: String
    public let label: String
    public let subtitle: String?
    public let isDefault: Bool
    public let isDownloaded: Bool

    public init(
        key: String,
        label: String,
        subtitle: String? = nil,
        isDefault: Bool = false,
        isDownloaded: Bool = false
    ) {
        self.id = key
        self.key = key
        self.label = label
        self.subtitle = subtitle
        self.isDefault = isDefault
        self.isDownloaded = isDownloaded
    }
}

/// Modal sheet for choosing edition(s) either for offline download (`MultiEditionDownloadPolicy.prompt`)
/// or for opening a specific edition in the manga reader.
@MainActor
public struct EditionPickerSheet: View {
    public enum Mode: Sendable {
        case download
        case openReader(activeEditionKey: String?)
    }

    @Environment(\.dismiss) private var dismiss

    private let title: String
    private let subtitle: String?
    private let options: [EditionPickerOption]
    private let mode: Mode
    private let onConfirmDownload: (([String]) -> Void)?
    private let onSelectForReader: ((String) -> Void)?

    @State private var selectedKeys: Set<String>

    public init(
        title: String,
        subtitle: String? = nil,
        options: [EditionPickerOption],
        mode: Mode = .download,
        onConfirmDownload: (([String]) -> Void)? = nil,
        onSelectForReader: ((String) -> Void)? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.options = options
        self.mode = mode
        self.onConfirmDownload = onConfirmDownload
        self.onSelectForReader = onSelectForReader

        let initialSelection: Set<String>
        if let defaultOption = options.first(where: \.isDefault) {
            initialSelection = [defaultOption.key]
        } else if let first = options.first {
            initialSelection = [first.key]
        } else {
            initialSelection = []
        }
        _selectedKeys = State(initialValue: initialSelection)
    }

    /// Convenience initializer for a single volume's readable editions.
    public init(
        volume: Volume,
        editions: [Edition],
        mode: Mode,
        onConfirmDownload: (([String]) -> Void)? = nil,
        onSelectForReader: ((String) -> Void)? = nil
    ) {
        let readableEditions = editions.filter { $0.mediaKind == .comic || $0.mediaKind == .epub }
        let mapped = readableEditions.map { edition in
            let subtitle: String?
            if edition.mediaKind == .epub {
                subtitle = edition.label.caseInsensitiveCompare("EPUB") == .orderedSame ? nil : "EPUB"
            } else {
                subtitle = edition.pageCount > 0 ? "\(edition.pageCount) pages" : nil
            }
            return EditionPickerOption(
                key: edition.key,
                label: edition.label,
                subtitle: subtitle,
                isDefault: edition.isDefault,
                isDownloaded: edition.downloadState.isCompleted
            )
        }
        self.init(
            title: volume.title,
            subtitle: mode.headerPrompt,
            options: mapped,
            mode: mode,
            onConfirmDownload: onConfirmDownload,
            onSelectForReader: onSelectForReader
        )
    }

    public var body: some View {
        NavigationStack {
            List {
                if let subtitle, !subtitle.isEmpty {
                    Section {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    ForEach(options) { option in
                        optionRow(option)
                    }
                } header: {
                    Text("Available Editions")
                }

                if case .download = mode, options.count > 1 {
                    Section {
                        HStack(spacing: 12) {
                            Button("Default Only") {
                                if let def = options.first(where: \.isDefault) ?? options.first {
                                    selectedKeys = [def.key]
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button("Select All") {
                                selectedKeys = Set(options.map(\.key))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Spacer()
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                if case .download = mode {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(downloadButtonTitle) {
                            let ordered = options
                                .map(\.key)
                                .filter { selectedKeys.contains($0) }
                            onConfirmDownload?(ordered)
                            dismiss()
                        }
                        .fontWeight(.semibold)
                        .disabled(selectedKeys.isEmpty)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var downloadButtonTitle: String {
        selectedKeys.count <= 1 ? "Download" : "Download (\(selectedKeys.count))"
    }

    @ViewBuilder
    private func optionRow(_ option: EditionPickerOption) -> some View {
        Button {
            switch mode {
            case .download:
                if selectedKeys.contains(option.key) {
                    selectedKeys.remove(option.key)
                } else {
                    selectedKeys.insert(option.key)
                }
            case .openReader:
                onSelectForReader?(option.key)
                dismiss()
            }
        } label: {
            HStack(spacing: 12) {
                if case .download = mode {
                    Image(systemName: selectedKeys.contains(option.key) ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selectedKeys.contains(option.key) ? TaiyakuTheme.accent : .secondary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(option.label)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if option.isDefault {
                            Text("Default")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(TaiyakuTheme.accent)
                                .fixedSize()
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(TaiyakuTheme.accent.opacity(0.14), in: Capsule())
                        }
                    }

                    if let subtitle = option.subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                Spacer()

                trailingAccessory(for: option)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func trailingAccessory(for option: EditionPickerOption) -> some View {
        switch mode {
        case .download:
            if option.isDownloaded {
                Label("Offline", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                    .labelStyle(.titleAndIcon)
            } else {
                Image(systemName: "icloud.and.arrow.down")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        case .openReader(let activeKey):
            HStack(spacing: 8) {
                Image(systemName: option.isDownloaded ? "arrow.down.circle.fill" : "icloud")
                    .font(.subheadline)
                    .foregroundStyle(option.isDownloaded ? .green : .secondary)
                if option.key == activeKey {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(TaiyakuTheme.accent)
                }
            }
        }
    }
}

private extension EditionPickerSheet.Mode {
    var headerPrompt: String {
        switch self {
        case .download:
            return "Choose which edition(s) to download for offline reading."
        case .openReader:
            return "Choose an edition to open in the reader."
        }
    }
}
#endif
