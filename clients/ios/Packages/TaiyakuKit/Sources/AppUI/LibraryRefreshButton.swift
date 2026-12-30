import CoreModels
import Foundation
import SwiftUI

/// What the button in the corner of the Library shows, and what a tap on it does.
enum LibraryRefreshButtonState: Equatable {
    /// A tap refreshes the library on screen.
    case refresh(isEnabled: Bool)
    /// A tap shows how far each source is.
    case reading(count: Int)

    /// `readCount` counts the sources of every library, because the button tells of all of them.
    init(readCount: Int, isRefreshing: Bool, canRefreshScope: Bool) {
        self = readCount > 0 ? .reading(count: readCount) : .refresh(isEnabled: !isRefreshing && canRefreshScope)
    }

    enum TapResult {
        case refresh, openList, nothing
    }

    /// A tap counts when the finger lifts, and the last read can end while it is down. Whoever touched the spinner
    /// wanted the list, so for half a second after that read a tap does not refresh.
    func tapResult(at now: ContinuousClock.Instant, lastReadEnd: ContinuousClock.Instant?) -> TapResult {
        switch self {
        case .reading: .openList
        case .refresh: if let lastReadEnd, now - lastReadEnd < .milliseconds(500) { .nothing } else { .refresh }
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .refresh: "Refresh Library"
        case .reading(1): "1 source is being read"
        case .reading(let count): "\(count) sources are being read"
        }
    }

    var accessibilityHint: String {
        switch self {
        case .refresh: ""
        case .reading: "Shows how far each one is"
        }
    }
}

/// "Since 20:14", with the day unless that is today.
func startText(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
    let (time, day) = date.timeAndDay(now: now, calendar: calendar, locale: locale)
    return if let day { "Since \(day) at \(time)" } else { "Since \(time)" }
}

/// Refreshes the library on screen. While any source is being read it shows how far each one is instead.
///
/// It does not read the `stage` of a read, because each new count would then draw the toolbar again.
struct LibraryRefreshButton: View {
    let canRefreshScope: Bool
    /// Belongs to the Library, which registers the list as a modal. The button can leave the toolbar while the list is
    /// open.
    @Binding var isListOpen: Bool

    @Environment(AppEnvironment.self) private var environment
    @State private var lastReadEnd: ContinuousClock.Instant?

    var body: some View {
        let reads = environment.readsUnderWay
        let isRefreshing = environment.isRefreshing
        let state = LibraryRefreshButtonState(
            readCount: reads.count,
            isRefreshing: isRefreshing,
            canRefreshScope: canRefreshScope
        )
        // One button for both, because the popover would lose its anchor if another view took its place.
        Button {
            switch state.tapResult(at: .now, lastReadEnd: lastReadEnd) {
            case .refresh: Task { await environment.refreshCurrentScope() }
            case .openList: isListOpen = true
            case .nothing: break
            }
        } label: {
            Group {
                // A refresh begins a little before its first read and ends a little after its last.
                if isRefreshing || !reads.isEmpty {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            // Only what the label covers takes a tap, and the spinner is narrower than the arrow.
            // 30, because the toolbar adds the rest of the 44 points.
            .frame(minWidth: 30, minHeight: 36)
            .contentShape(.rect)
        }
        .disabled(state == .refresh(isEnabled: false))
        .accessibilityLabel(state.accessibilityLabel)
        .accessibilityHint(state.accessibilityHint)
        .popover(isPresented: $isListOpen) {
            SourceReadList(reads: reads)
                .presentationCompactAdaptation(.popover)
        }
        .onChange(of: reads.isEmpty) { _, isEmpty in
            guard isEmpty else { return }
            lastReadEnd = .now
            isListOpen = false
        }
    }
}

/// How far each source is that is being read, and since when.
private struct SourceReadList: View {
    let reads: [(source: Source, progress: SourceReadProgress)]

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // Beside each other at the largest text sizes, the line and the button break their words.
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 12))
        ScrollView {
            // Wider when stacked, so that a button does not seem to belong to the line under it.
            VStack(alignment: .leading, spacing: dynamicTypeSize.isAccessibilitySize ? 28 : 14) {
                ForEach(reads, id: \.source.id) { source, progress in
                    layout {
                        VStack(alignment: .leading, spacing: 2) {
                            SourceReadProgressLine(progress: progress, sourceName: source.name)
                                .font(.subheadline)
                            Text(startText(
                                progress.startedAt,
                                now: .now,
                                calendar: .autoupdatingCurrent,
                                locale: .autoupdatingCurrent
                            ))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .frame(maxWidth: .infinity, alignment: .leading)

                        if environment.canCancelRefresh(of: source) {
                            Button {
                                environment.cancelRefreshAndAnnounce(of: source)
                            } label: {
                                Text("Cancel")
                                    .font(.subheadline)
                                    // In the label, because only what the label covers takes a tap.
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Cancel refresh of \(source.name)")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .scrollBounceBehavior(.basedOnSize)
        // A popover takes the ideal size of its content, and that of a text is one line, however long.
        .frame(width: 280)
    }
}
