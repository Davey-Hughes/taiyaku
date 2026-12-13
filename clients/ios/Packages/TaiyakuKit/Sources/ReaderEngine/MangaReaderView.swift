#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Observation
import SwiftUI
import TaiyakuAPI

@MainActor
@Observable
private final class ReaderControllerBridge {
    weak var controller: MangaReaderViewController?
    var snapshot: ReaderSnapshot
    var showHUD = false
    var noticeMessage: String?
    var isScrubbing = false
    var scrubPageValue: Double

    private var noticeDismissTask: Task<Void, Never>?

    init(initialSnapshot: ReaderSnapshot) {
        self.snapshot = initialSnapshot
        self.scrubPageValue = Double(initialSnapshot.currentPageIndex)
    }

    func update(from newSnapshot: ReaderSnapshot) {
        snapshot = newSnapshot
        if !isScrubbing {
            scrubPageValue = Double(newSnapshot.currentPageIndex)
        }
    }

    func toggleHUD() {
        withAnimation(.easeOut(duration: 0.12)) {
            showHUD.toggle()
        }
    }

    func presentNotice(_ message: String) {
        noticeDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            noticeMessage = message
        }
        noticeDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                self?.noticeMessage = nil
            }
        }
    }

    func dismissNotice() {
        noticeDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            noticeMessage = nil
        }
    }
}

/// Identifies a remote-reconciled edition and page jump to apply once without emitting progress.
public struct ReconciledReaderTarget: Equatable, Sendable {
    public let token: UUID
    public let editionKey: String
    public let pageIndex: Int

    public init(token: UUID = UUID(), editionKey: String, pageIndex: Int) {
        self.token = token
        self.editionKey = editionKey
        self.pageIndex = pageIndex
    }
}

private struct MangaReaderRepresentable: UIViewControllerRepresentable {
    final class Coordinator {
        var lastAppliedReconciledToken: UUID?
    }

    let volume: Volume
    let editions: [Edition]
    let initialEditionKey: String?
    let initialPage: Int
    let initialPreferences: ReaderPreferences
    let instantPageTurns: Bool
    let workDetail: TaiyakuWorkDetail?
    let reconciledTarget: ReconciledReaderTarget?
    let providerFactory: @MainActor (Edition) -> (any PageProvider)?
    let editionMapper: EditionPageMapper?
    let bridge: ReaderControllerBridge
    let onProgressChange: (@MainActor (ReadingProgress) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> MangaReaderViewController {
        let controller = MangaReaderViewController(
            volume: volume,
            editions: editions,
            initialEditionKey: initialEditionKey,
            initialPage: initialPage,
            preferences: initialPreferences,
            workDetail: workDetail,
            providerFactory: providerFactory,
            editionMapper: editionMapper
        )

        controller.instantPageTurns = instantPageTurns

        bridge.controller = controller
        bridge.update(from: controller.currentSnapshot)

        controller.onStateChange = { [weak bridge] snapshot in
            bridge?.update(from: snapshot)
        }
        controller.onToggleHUD = { [weak bridge] in
            bridge?.toggleHUD()
        }
        controller.onNotice = { [weak bridge] message in
            bridge?.presentNotice(message)
        }
        controller.onProgressChange = onProgressChange

        return controller
    }

    func updateUIViewController(_ uiViewController: MangaReaderViewController, context: Context) {
        uiViewController.instantPageTurns = instantPageTurns
        uiViewController.updateConfiguration(
            editions: editions,
            workDetail: workDetail,
            providerFactory: providerFactory,
            editionMapper: editionMapper,
            onProgressChange: onProgressChange
        )
        if let reconciledTarget,
           context.coordinator.lastAppliedReconciledToken != reconciledTarget.token
        {
            context.coordinator.lastAppliedReconciledToken = reconciledTarget.token
            uiViewController.applyReconciledPosition(
                editionKey: reconciledTarget.editionKey,
                pageIndex: reconciledTarget.pageIndex
            )
            bridge.update(from: uiViewController.currentSnapshot)
        }
    }

    static func dismantleUIViewController(_ uiViewController: MangaReaderViewController, coordinator: Coordinator) {
        uiViewController.cancelAllWork()
    }
}

/// Full-screen SwiftUI manga reader wrapping `MangaReaderViewController` with a minimal,
/// toggleable top/bottom HUD, edition switcher pill, page scrubber, and layout controls.
@MainActor
public struct MangaReaderView: View {
    @Environment(\.dismiss) private var dismiss

    private let volume: Volume
    private let editions: [Edition]
    private let initialEditionKey: String?
    private let initialPage: Int
    private let initialPreferences: ReaderPreferences
    private let workDetail: TaiyakuWorkDetail?
    private let reconciledTarget: ReconciledReaderTarget?
    private let providerFactory: @MainActor (Edition) -> (any PageProvider)?
    private let editionMapper: EditionPageMapper?
    private let onProgressChange: (@MainActor (ReadingProgress) -> Void)?
    private let onPreferencesChange: (@MainActor (ReaderPreferences) -> Void)?
    private let onInstantPageTurnsChanged: (@MainActor (Bool) -> Void)?
    private let onDismiss: (@MainActor () -> Void)?

    @State private var bridge: ReaderControllerBridge
    @State private var instantPageTurns: Bool

    public init(
        volume: Volume,
        editions: [Edition],
        initialEditionKey: String? = nil,
        initialPage: Int = 0,
        initialPreferences: ReaderPreferences = .default,
        initialInstantPageTurns: Bool? = nil,
        workDetail: TaiyakuWorkDetail? = nil,
        reconciledTarget: ReconciledReaderTarget? = nil,
        providerFactory: @escaping @MainActor (Edition) -> (any PageProvider)?,
        editionMapper: EditionPageMapper? = nil,
        onProgressChange: (@MainActor (ReadingProgress) -> Void)? = nil,
        onPreferencesChange: (@MainActor (ReaderPreferences) -> Void)? = nil,
        onInstantPageTurnsChanged: (@MainActor (Bool) -> Void)? = nil,
        onDismiss: (@MainActor () -> Void)? = nil
    ) {
        self.volume = volume
        self.editions = editions
        self.initialEditionKey = initialEditionKey
        self.initialPage = initialPage
        self.initialPreferences = initialPreferences
        self.workDetail = workDetail
        self.reconciledTarget = reconciledTarget
        self.providerFactory = providerFactory
        self.editionMapper = editionMapper
        self.onProgressChange = onProgressChange
        self.onPreferencesChange = onPreferencesChange
        self.onInstantPageTurnsChanged = onInstantPageTurnsChanged
        self.onDismiss = onDismiss

        let resolvedEdition = editions.first(where: { $0.key == initialEditionKey })
            ?? editions.first(where: { $0.isDefault })
            ?? editions.first

        let initialSnapshot = ReaderSnapshot(
            editionKey: resolvedEdition?.key ?? "default",
            editionLabel: resolvedEdition?.label ?? volume.title,
            currentPageIndex: max(0, initialPage),
            totalPages: resolvedEdition?.pageCount ?? 0,
            isSwappingEdition: false,
            readingDirection: initialPreferences.readingDirection,
            layoutMode: initialPreferences.layoutMode,
            regroupOffset: initialPreferences.regroupPagesDefault
        )
        _bridge = State(initialValue: ReaderControllerBridge(initialSnapshot: initialSnapshot))
        _instantPageTurns = State(
            initialValue: initialInstantPageTurns ?? initialPreferences.instantPageTurns
        )
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            MangaReaderRepresentable(
                volume: volume,
                editions: editions,
                initialEditionKey: initialEditionKey,
                initialPage: initialPage,
                initialPreferences: initialPreferences,
                instantPageTurns: instantPageTurns,
                workDetail: workDetail,
                reconciledTarget: reconciledTarget,
                providerFactory: providerFactory,
                editionMapper: editionMapper,
                bridge: bridge,
                onProgressChange: onProgressChange
            )
            .ignoresSafeArea()

            if bridge.showHUD {
                VStack(spacing: 0) {
                    topHUD
                    Spacer()
                    bottomHUD
                }
                .transition(.opacity)
            }

            if let notice = bridge.noticeMessage {
                VStack {
                    noticeBanner(message: notice)
                        .padding(.top, bridge.showHUD ? 72 : 16)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .statusBarHidden(!bridge.showHUD)
        .preferredColorScheme(.dark)
    }

    // MARK: - Top HUD

    private var topHUD: some View {
        HStack(spacing: 12) {
            Button {
                if let onDismiss {
                    onDismiss()
                } else {
                    dismiss()
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.12), in: Circle())
            }
            .accessibilityLabel("Close Reader")

            VStack(alignment: .leading, spacing: 2) {
                Text(volume.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(pageCounterText)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
                    .monospacedDigit()
            }

            Spacer(minLength: 8)

            if editions.count > 1 {
                editionPickerPill
            } else if let edition = editions.first {
                Text(edition.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.12), in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    private var editionPickerPill: some View {
        Menu {
            ForEach(editions) { edition in
                Button {
                    bridge.controller?.switchEdition(to: edition.key)
                } label: {
                    HStack {
                        Text(edition.label)
                        if edition.key == bridge.snapshot.editionKey {
                            Image(systemName: "checkmark")
                        } else if edition.downloadState.isCompleted {
                            Image(systemName: "arrow.down.circle.fill")
                        } else {
                            Image(systemName: "icloud")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if bridge.snapshot.isSwappingEdition {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                } else {
                    Image(systemName: "books.vertical")
                        .font(.caption.weight(.semibold))
                }
                Text(bridge.snapshot.editionLabel)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.16), in: Capsule())
        }
        .accessibilityLabel("Switch Edition")
    }

    // MARK: - Bottom HUD

    private var bottomHUD: some View {
        VStack(spacing: 12) {
            if bridge.snapshot.totalPages > 1 {
                HStack(spacing: 12) {
                    Text("\(Int(bridge.scrubPageValue) + 1)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(minWidth: 30, alignment: .leading)

                    Slider(
                        value: $bridge.scrubPageValue,
                        in: 0...Double(max(bridge.snapshot.totalPages - 1, 1)),
                        step: 1
                    ) { editing in
                        bridge.isScrubbing = editing
                        if !editing {
                            bridge.controller?.jumpToPage(Int(bridge.scrubPageValue), animated: false)
                        }
                    }
                    .tint(.white)
                    .environment(
                        \.layoutDirection,
                        bridge.snapshot.layoutMode != .vertical && bridge.snapshot.readingDirection == .rtl
                            ? .rightToLeft
                            : .leftToRight
                    )

                    Text("\(bridge.snapshot.totalPages)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(minWidth: 30, alignment: .trailing)
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    directionButton
                    layoutModeMenu
                    instantPageTurnsButton
                    if bridge.snapshot.layoutMode == .doubleSpread {
                        regroupButton
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    private var directionButton: some View {
        let isRTL = bridge.snapshot.readingDirection == .rtl
        return Button {
            let next: ReadingDirection = isRTL ? .ltr : .rtl
            bridge.controller?.setReadingDirection(next)
            notifyPreferencesChange(direction: next)
        } label: {
            Label(isRTL ? "RTL" : "LTR", systemImage: isRTL ? "arrow.left" : "arrow.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.14), in: Capsule())
        }
        .accessibilityLabel("Reading Direction")
    }

    private var layoutModeMenu: some View {
        Menu {
            ForEach(PageLayoutMode.allCases, id: \.self) { mode in
                Button {
                    bridge.controller?.setLayoutMode(mode)
                    notifyPreferencesChange(layoutMode: mode)
                } label: {
                    HStack {
                        Label(Self.layoutModeTitle(mode), systemImage: Self.layoutModeIcon(mode))
                        if mode == bridge.snapshot.layoutMode {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label(
                Self.layoutModeTitle(bridge.snapshot.layoutMode),
                systemImage: Self.layoutModeIcon(bridge.snapshot.layoutMode)
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.14), in: Capsule())
        }
        .accessibilityLabel("Layout Mode")
    }

    private var instantPageTurnsButton: some View {
        let active = instantPageTurns
        return Button {
            let next = !active
            instantPageTurns = next
            bridge.controller?.instantPageTurns = next
            onInstantPageTurnsChanged?(next)
            notifyPreferencesChange(instantPageTurns: next)
        } label: {
            Label(
                "Instant",
                systemImage: active ? "bolt.fill" : "bolt"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(active ? Color.black : Color.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(active ? Color.white : Color.white.opacity(0.14), in: Capsule())
        }
        .accessibilityLabel("Instant Page Turns")
        .accessibilityValue(active ? "On" : "Off")
    }

    private var regroupButton: some View {
        let active = bridge.snapshot.regroupOffset
        return Button {
            let next = !active
            bridge.controller?.setRegroupOffset(next)
            notifyPreferencesChange(regroupOffset: next)
        } label: {
            Label(
                "Regroup",
                systemImage: active ? "rectangle.split.2x1.fill" : "rectangle.split.2x1"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(active ? Color.black : Color.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(active ? Color.white : Color.white.opacity(0.14), in: Capsule())
        }
        .accessibilityLabel("Regroup Double Spread Pages")
    }

    private func noticeBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.exclamationmark")
                .font(.caption.weight(.semibold))
            Text(message)
                .font(.caption)
                .lineLimit(2)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.82), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.2), lineWidth: 1))
        .padding(.horizontal, 20)
        .onTapGesture {
            bridge.dismissNotice()
        }
    }

    private var pageCounterText: String {
        guard bridge.snapshot.totalPages > 0 else { return "0 / 0" }
        let displayedPage = bridge.isScrubbing
            ? Int(bridge.scrubPageValue) + 1
            : bridge.snapshot.currentPageIndex + 1
        return "\(displayedPage) / \(bridge.snapshot.totalPages)"
    }

    private func notifyPreferencesChange(
        direction: ReadingDirection? = nil,
        layoutMode: PageLayoutMode? = nil,
        regroupOffset: Bool? = nil,
        instantPageTurns: Bool? = nil
    ) {
        guard let onPreferencesChange else { return }
        var updated = initialPreferences
        updated.readingDirection = direction ?? bridge.snapshot.readingDirection
        updated.layoutMode = layoutMode ?? bridge.snapshot.layoutMode
        updated.regroupPagesDefault = regroupOffset ?? bridge.snapshot.regroupOffset
        updated.instantPageTurns = instantPageTurns ?? self.instantPageTurns
        onPreferencesChange(updated)
    }

    private static func layoutModeTitle(_ mode: PageLayoutMode) -> String {
        switch mode {
        case .single:
            return "Single"
        case .doubleSpread:
            return "Spread"
        case .vertical:
            return "Vertical"
        }
    }

    private static func layoutModeIcon(_ mode: PageLayoutMode) -> String {
        switch mode {
        case .single:
            return "doc"
        case .doubleSpread:
            return "book.pages"
        case .vertical:
            return "arrow.up.and.down.text.horizontal"
        }
    }
}
#endif
