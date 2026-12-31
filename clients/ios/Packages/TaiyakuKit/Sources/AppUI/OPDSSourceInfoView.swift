#if canImport(UIKit)
import CoreModels
import SwiftUI
import UIKit

/// Shows what the app found out about the server of an OPDS source.
struct OPDSSourceInfoView: View {
    let source: Source

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// When the text was last copied, for as long as the button says so.
    @State private var copiedAt: Date?

    var body: some View {
        // Made here, so that a refresh that ends while the sheet is open changes the rows in place.
        let info = environment.opdsSourceInfo(of: source)
        NavigationStack {
            List {
                ForEach(info.sections) { section in
                    Section {
                        ForEach(section.rows) { OPDSSourceInfoRow(row: $0) }
                    } header: {
                        // Only the first section has no title of its own.
                        if let title = section.title { Text(title) } else { sourceName }
                    } footer: {
                        // A source with a note has this one section.
                        if let note = info.note { Text(note) }
                    }
                }
                if info.offersReadEverything { refreshSection }
                if AppBuildInfo.main.isTryApp {
                    Section { copyButton(for: info) }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private var sourceName: some View {
        Text(source.name)
            .font(.title3.weight(.semibold))
            // A header turns `.primary` into its own gray.
            .foregroundStyle(Color.primary)
            .textCase(nil)
    }

    private var refreshSection: some View {
        let isReadingEverything = environment.isReadingEverything(of: source)
        return Section {
            HStack(spacing: 0) {
                Button {
                    // Not a task of the view, so that the read goes on when the sheet is closed.
                    Task { await environment.refreshForRow(of: source, everything: true) }
                } label: {
                    Label("Read Everything", systemImage: "arrow.triangle.2.circlepath")
                        // A list draws the label of a disabled button in black with a tinted symbol.
                        .foregroundStyle(isReadingEverything ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.tint))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding([.leading, .vertical], Self.reachOfTaps)
                        .contentShape(.rect)
                }
                // With the style of the list, a tap anywhere in the row would press both buttons.
                .buttonStyle(.borderless)
                .disabled(isReadingEverything)
                .padding([.leading, .vertical], -Self.reachOfTaps)

                cancelButton
            }
        } footer: {
            if let progress = environment.readProgress(of: source) {
                SourceReadProgressLine(progress: progress, sourceName: source.name)
            } else if let state = environment.lastRefreshState(of: source) {
                VStack(alignment: .leading, spacing: 4) {
                    SourceRefreshLines(state: state, remarkReplacesTime: true)
                }
            }
        }
    }

    /// How far the area to tap of a button reaches into the padding of its row, which gets no higher by it.
    private static let reachOfTaps: CGFloat = 11

    /// Keeps its place when there is nothing to cancel. If Read Everything had it then, the second tap of two, or one
    /// that comes just after the read has ended, would ask for a full read.
    private var cancelButton: some View {
        let symbol = Image(systemName: "stop.circle")
            .font(.title2)
            // In the label, because only what the label covers takes a tap.
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(.rect)
        return Group {
            if environment.canCancelRefresh(of: source) {
                Button {
                    environment.cancelRefreshAndAnnounce(of: source)
                } label: {
                    symbol
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel Refresh")
            } else {
                // Not a button that is only transparent, because VoiceOver would still find that.
                symbol.hidden()
            }
        }
        .padding(.vertical, -Self.reachOfTaps)
        // The symbol then ends where the values above do. At the accessibility sizes it fills the area to tap.
        .padding(.trailing, dynamicTypeSize.isAccessibilitySize ? 0 : -Self.reachOfTaps)
    }

    private func copyButton(for info: OPDSSourceInfo) -> some View {
        let isCopied = copiedAt != nil
        return Button {
            let device = UIDevice.current
            UIPasteboard.general.string = info.text(
                app: AppBuildInfo.main.versionDisplay, system: "\(device.systemName) \(device.systemVersion)"
            )
            copiedAt = .now
            announce("Copied")
        } label: {
            Label(isCopied ? "Copied" : "Copy as Text", systemImage: isCopied ? "checkmark" : "doc.on.doc")
        }
        .task(id: copiedAt) {
            guard copiedAt != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            // Another copy has begun its own two seconds.
            guard !Task.isCancelled else { return }
            copiedAt = nil
        }
    }
}

private struct OPDSSourceInfoRow: View {
    let row: OPDSSourceInfo.Row

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.title)
                    value
                    detail
                }
            } else {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        // Keeps its width, because the value beside it goes first and would leave it none.
                        Text(row.title)
                            .fixedSize()
                        detail
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    value
                        .multilineTextAlignment(.trailing)
                        // Before the line on the left, which can wrap.
                        .layoutPriority(1)
                }
            }
        }
        // Combined, the line would be read before the value.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.spokenText)
    }

    private var value: some View {
        Text(row.value.words)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var detail: some View {
        if let detail = row.detail {
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
#endif
