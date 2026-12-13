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
    let thumbnailCache = PageThumbnailCache()
    var snapshot: ReaderSnapshot
    var showHUD = false
    var noticeMessage: String?
    var isScrubbing = false
    var scrubPageValue: Double

    private var noticeDismissTask: Task<Void, Never>?
    private var evictionTasks: [String: Task<Void, Never>] = [:]

    init(initialSnapshot: ReaderSnapshot) {
        self.snapshot = initialSnapshot
        self.scrubPageValue = Double(initialSnapshot.currentPageIndex)
    }

    func update(from newSnapshot: ReaderSnapshot) {
        let previousEditionKey = snapshot.editionKey
        let editionChanged = newSnapshot.editionKey != previousEditionKey
        if editionChanged {
            evictionTasks.removeValue(forKey: newSnapshot.editionKey)?.cancel()
            thumbnailCache.evictCachedThumbnails(forEdition: previousEditionKey)
        }
        snapshot = newSnapshot
        if !isScrubbing {
            scrubPageValue = Double(newSnapshot.currentPageIndex)
        }
        if editionChanged {
            evictionTasks[previousEditionKey]?.cancel()
            let cache = thumbnailCache
            evictionTasks[previousEditionKey] = Task { [weak self] in
                guard !Task.isCancelled else { return }
                guard self?.snapshot.editionKey != previousEditionKey else { return }
                await cache.cancelAndEvict(editionKey: previousEditionKey)
                self?.evictionTasks[previousEditionKey] = nil
            }
        }
    }

    func toggleHUD() {
        withAnimation(.easeOut(duration: 0.12)) {
            showHUD.toggle()
        }
    }

    func clearThumbnailCache() {
        let cache = thumbnailCache
        Task {
            await cache.clearAll()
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
        weak var bridge: ReaderControllerBridge?
    }

    let volume: Volume
    let editions: [Edition]
    let initialEditionKey: String?
    let initialPage: Int
    let initialPreferences: ReaderPreferences
    let instantPageTurns: Bool
    let initialRegroupBreakpointsByEdition: [String: Set<Int>]
    let workDetail: TaiyakuWorkDetail?
    let reconciledTarget: ReconciledReaderTarget?
    let providerFactory: @MainActor (Edition) -> (any PageProvider)?
    let editionMapper: EditionPageMapper?
    let bridge: ReaderControllerBridge
    let onProgressChange: (@MainActor (ReadingProgress) -> Void)?
    let onRegroupBreakpointsChange: (@MainActor (_ editionKey: String, _ breakpoints: Set<Int>) -> Void)?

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
            initialRegroupBreakpointsByEdition: initialRegroupBreakpointsByEdition,
            workDetail: workDetail,
            providerFactory: providerFactory,
            editionMapper: editionMapper
        )

        controller.instantPageTurns = instantPageTurns

        context.coordinator.bridge = bridge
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
        controller.onRegroupBreakpointsChange = onRegroupBreakpointsChange

        return controller
    }

    func updateUIViewController(_ uiViewController: MangaReaderViewController, context: Context) {
        uiViewController.instantPageTurns = instantPageTurns
        uiViewController.updateConfiguration(
            editions: editions,
            workDetail: workDetail,
            providerFactory: providerFactory,
            editionMapper: editionMapper,
            onProgressChange: onProgressChange,
            onRegroupBreakpointsChange: onRegroupBreakpointsChange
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
        coordinator.bridge?.clearThumbnailCache()
    }
}

/// Full-screen SwiftUI manga reader wrapping `MangaReaderViewController` with a minimal,
/// toggleable top/bottom HUD, edition switcher pill, page scrubber, and layout controls.
@MainActor
public struct MangaReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private let volume: Volume
    private let editions: [Edition]
    private let initialEditionKey: String?
    private let initialPage: Int
    private let initialPreferences: ReaderPreferences
    private let initialRegroupBreakpointsByEdition: [String: Set<Int>]
    private let workDetail: TaiyakuWorkDetail?
    private let reconciledTarget: ReconciledReaderTarget?
    private let providerFactory: @MainActor (Edition) -> (any PageProvider)?
    private let editionMapper: EditionPageMapper?
    private let onProgressChange: (@MainActor (ReadingProgress) -> Void)?
    private let onRegroupBreakpointsChange: (@MainActor (_ editionKey: String, _ breakpoints: Set<Int>) -> Void)?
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
        initialRegroupBreakpointsByEdition: [String: Set<Int>] = [:],
        workDetail: TaiyakuWorkDetail? = nil,
        reconciledTarget: ReconciledReaderTarget? = nil,
        providerFactory: @escaping @MainActor (Edition) -> (any PageProvider)?,
        editionMapper: EditionPageMapper? = nil,
        onProgressChange: (@MainActor (ReadingProgress) -> Void)? = nil,
        onRegroupBreakpointsChange: (@MainActor (_ editionKey: String, _ breakpoints: Set<Int>) -> Void)? = nil,
        onPreferencesChange: (@MainActor (ReaderPreferences) -> Void)? = nil,
        onInstantPageTurnsChanged: (@MainActor (Bool) -> Void)? = nil,
        onDismiss: (@MainActor () -> Void)? = nil
    ) {
        self.volume = volume
        self.editions = editions
        self.initialEditionKey = initialEditionKey
        self.initialPage = initialPage
        self.initialPreferences = initialPreferences
        let sanitizedBreakpointsByEdition = initialRegroupBreakpointsByEdition.mapValues {
            Set($0.filter { $0 >= 0 })
        }
        self.initialRegroupBreakpointsByEdition = sanitizedBreakpointsByEdition
        self.workDetail = workDetail
        self.reconciledTarget = reconciledTarget
        self.providerFactory = providerFactory
        self.editionMapper = editionMapper
        self.onProgressChange = onProgressChange
        self.onRegroupBreakpointsChange = onRegroupBreakpointsChange
        self.onPreferencesChange = onPreferencesChange
        self.onInstantPageTurnsChanged = onInstantPageTurnsChanged
        self.onDismiss = onDismiss

        let resolvedEdition = editions.first(where: { $0.key == initialEditionKey })
            ?? editions.first(where: { $0.isDefault })
            ?? editions.first
        let resolvedEditionKey = resolvedEdition?.key ?? "default"
        let resolvedBreakpoints = sanitizedBreakpointsByEdition[resolvedEditionKey]
            ?? (initialPreferences.regroupPagesDefault ? [0] : [])
        let resolvedPageCount = resolvedEdition?.pageCount ?? 0
        let initialLandscape = Set(workDetail?.editions[resolvedEditionKey]?.spreads ?? [])
        let initialSlots = SpreadLayoutCalculator.buildSlots(
            pageCount: resolvedPageCount,
            landscapePages: initialLandscape,
            mode: initialPreferences.layoutMode,
            regroupBreakpoints: resolvedBreakpoints
        )

        let initialSnapshot = ReaderSnapshot(
            editionKey: resolvedEditionKey,
            editionLabel: resolvedEdition?.label ?? volume.title,
            currentPageIndex: max(0, initialPage),
            totalPages: resolvedPageCount,
            isSwappingEdition: false,
            readingDirection: initialPreferences.readingDirection,
            layoutMode: initialPreferences.layoutMode,
            regroupBreakpoints: resolvedBreakpoints,
            slots: initialSlots,
            landscapePages: initialLandscape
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
                initialRegroupBreakpointsByEdition: initialRegroupBreakpointsByEdition,
                workDetail: workDetail,
                reconciledTarget: reconciledTarget,
                providerFactory: providerFactory,
                editionMapper: editionMapper,
                bridge: bridge,
                onProgressChange: onProgressChange,
                onRegroupBreakpointsChange: onRegroupBreakpointsChange
            )
            .ignoresSafeArea()

            if bridge.showHUD {
                VStack(spacing: 0) {
                    topHUD
                    Spacer()
                    bottomHUD
                }
                .ignoresSafeArea(edges: .bottom)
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
        .onDisappear {
            bridge.clearThumbnailCache()
        }
    }

    // MARK: - Top HUD

    private var topHUD: some View {
        ReaderGlassGroup(spacing: 10) {
            HStack(spacing: 10) {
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
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                }
                .readerGlassSurface(in: Circle(), interactive: true)
                .accessibilityLabel("Close Reader")

                VStack(alignment: .leading, spacing: 2) {
                    Text(volume.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(pageCounterText)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.78))
                        .monospacedDigit()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .readerGlassSurface(in: Capsule())

                Spacer(minLength: 8)

                if editions.count > 1 {
                    editionPickerPill
                } else if let edition = editions.first {
                    Text(edition.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .readerGlassSurface(in: Capsule())
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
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
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .readerGlassSurface(in: Capsule(), interactive: true)
        }
        .accessibilityLabel("Switch Edition")
    }

    // MARK: - Bottom HUD

    private var displayedPageIndex: Int {
        guard bridge.snapshot.totalPages > 0 else { return 0 }
        let raw = bridge.isScrubbing ? Int(bridge.scrubPageValue) : bridge.snapshot.currentPageIndex
        return min(max(raw, 0), bridge.snapshot.totalPages - 1)
    }

    private var activeSlot: PageSlot? {
        guard !bridge.snapshot.slots.isEmpty else { return nil }
        if let idx = SpreadLayoutCalculator.slotIndex(forPage: displayedPageIndex, in: bridge.snapshot.slots) {
            return bridge.snapshot.slots[idx]
        }
        return bridge.snapshot.slots.first
    }

    private var bottomHUD: some View {
        let hasNavigationContent = !bridge.snapshot.slots.isEmpty || bridge.snapshot.totalPages > 1
        let isPadLayout = horizontalSizeClass == .regular && verticalSizeClass == .regular
        let bottomFloat: CGFloat = isPadLayout ? 14 : 20
        return VStack(spacing: 6) {
            if !bridge.snapshot.slots.isEmpty {
                ReaderFilmstripView(
                    slots: bridge.snapshot.slots,
                    activeSlot: activeSlot,
                    editionKey: bridge.snapshot.editionKey,
                    pageCount: bridge.snapshot.totalPages,
                    landscapePages: bridge.snapshot.landscapePages,
                    regroupBreakpoints: bridge.snapshot.regroupBreakpoints,
                    readingDirection: bridge.snapshot.readingDirection,
                    layoutMode: bridge.snapshot.layoutMode,
                    pageProvider: bridge.controller?.activePageProvider,
                    thumbnailCache: bridge.thumbnailCache,
                    onSelectSlot: { slot in
                        bridge.isScrubbing = false
                        bridge.controller?.jumpToPage(slot.primaryPageIndex, animated: false)
                    },
                    onRegroupAction: { action in
                        handleRegroupAction(action)
                    }
                )
            }

            if bridge.snapshot.totalPages > 1 {
                let flowsRTL = bridge.snapshot.layoutMode != .vertical
                    && bridge.snapshot.readingDirection == .rtl
                HStack(spacing: 12) {
                    Text("\(displayedPageIndex + 1)")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(TaiyakuReaderPalette.text)
                        .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                        .frame(minWidth: 32, alignment: .leading)

                    TaiyakuProgressScrubber(
                        value: $bridge.scrubPageValue,
                        totalPages: bridge.snapshot.totalPages,
                        isRTL: flowsRTL,
                        breakpointPages: bridge.snapshot.layoutMode == .doubleSpread
                            ? bridge.snapshot.regroupBreakpoints
                            : [],
                        onEditingChanged: { editing in
                            bridge.isScrubbing = editing
                            if !editing {
                                bridge.controller?.jumpToPage(
                                    Int(bridge.scrubPageValue),
                                    animated: false
                                )
                            }
                        },
                        onCancelScrubbing: {
                            bridge.isScrubbing = false
                        }
                    )

                    Text("\(bridge.snapshot.totalPages)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(TaiyakuReaderPalette.text.opacity(0.82))
                        .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                        .frame(minWidth: 32, alignment: .trailing)
                }
                .padding(.horizontal, 6)
            }

            if hasNavigationContent {
                Rectangle()
                    .fill(Color.white.opacity(0.18))
                    .frame(height: 0.5)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
            }

            ViewThatFits(in: .horizontal) {
                bottomHUDControlsRow
                    .frame(maxWidth: .infinity)

                ScrollView(.horizontal, showsIndicators: false) {
                    bottomHUDControlsRow
                        .padding(.horizontal, 2)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .readerGlassSurface(
            in: RoundedRectangle(cornerRadius: 24, style: .continuous),
            clear: true,
            tint: TaiyakuReaderPalette.ink.opacity(0.42)
        )
        .padding(.horizontal, 14)
        .padding(.bottom, bottomFloat)
    }

    private var bottomHUDControlsRow: some View {
        HStack(spacing: 8) {
            directionButton
            layoutModeMenu
            instantPageTurnsButton
            if bridge.snapshot.layoutMode == .doubleSpread {
                regroupMenu
            }
        }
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
                .foregroundStyle(TaiyakuReaderPalette.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .readerEmbeddedControlPill(active: false)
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
            .foregroundStyle(TaiyakuReaderPalette.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .readerEmbeddedControlPill(active: false)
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
            .foregroundStyle(active ? .white : TaiyakuReaderPalette.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .readerEmbeddedControlPill(active: active)
        }
        .accessibilityLabel("Instant Page Turns")
        .accessibilityValue(active ? "On" : "Off")
    }

    private var regroupMenu: some View {
        let breakpoints = bridge.snapshot.regroupBreakpoints
        let activeCount = breakpoints.count
        let slotActions = FilmstripPresentationBuilder.currentSlotRegroupActions(
            currentPageIndex: bridge.snapshot.currentPageIndex,
            slots: bridge.snapshot.slots,
            pageCount: bridge.snapshot.totalPages,
            landscapePages: bridge.snapshot.landscapePages,
            regroupBreakpoints: breakpoints
        )
        let hasCurrentSlotClear = slotActions.contains {
            if case .clearBreakpoint = $0.kind { return true }
            return false
        }
        let showResetAll = activeCount > 1 || (activeCount == 1 && !hasCurrentSlotClear)

        return Menu {
            if slotActions.isEmpty {
                Button {} label: {
                    Label("Regroup from this page", systemImage: "rectangle.split.2x1")
                }
                .disabled(true)
            } else {
                ForEach(slotActions) { action in
                    Button {
                        handleRegroupAction(action.kind)
                    } label: {
                        Label(action.title, systemImage: action.systemImage)
                    }
                }
            }

            if showResetAll {
                Divider()
                Button(role: .destructive) {
                    handleRegroupAction(.resetAll)
                } label: {
                    Label(
                        "Reset all regrouping (\(activeCount))",
                        systemImage: "arrow.counterclockwise"
                    )
                }
            }
        } label: {
            Label(
                activeCount > 0 ? "Regroup (\(activeCount))" : "Regroup",
                systemImage: "rectangle.split.2x1"
            )
            .font(.caption.weight(.semibold))
            .foregroundStyle(activeCount > 0 ? .white : TaiyakuReaderPalette.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .readerEmbeddedControlPill(active: activeCount > 0)
        }
        .accessibilityLabel("Regroup Double Spread Pages")
        .accessibilityValue(activeCount > 0 ? "\(activeCount) breakpoints" : "Default")
    }

    private func handleRegroupAction(_ action: FilmstripRegroupActionKind) {
        switch action {
        case let .regroupFromPage(page):
            bridge.controller?.toggleRegroup(at: page)
        case let .clearBreakpoint(page):
            bridge.controller?.clearRegroupBreakpoint(at: page)
        case .resetAll:
            bridge.controller?.resetAllRegroupBreakpoints()
        }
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
        .readerGlassSurface(in: Capsule())
        .padding(.horizontal, 20)
        .onTapGesture {
            bridge.dismissNotice()
        }
    }

    private var pageCounterText: String {
        guard bridge.snapshot.totalPages > 0 else { return "0 / 0" }
        if !bridge.isScrubbing,
           bridge.snapshot.layoutMode == .doubleSpread,
           let slot = activeSlot
        {
            return "\(FilmstripPresentationBuilder.label(for: slot)) / \(bridge.snapshot.totalPages)"
        }
        return "\(displayedPageIndex + 1) / \(bridge.snapshot.totalPages)"
    }

    private func notifyPreferencesChange(
        direction: ReadingDirection? = nil,
        layoutMode: PageLayoutMode? = nil,
        instantPageTurns: Bool? = nil
    ) {
        guard let onPreferencesChange else { return }
        var updated = initialPreferences
        updated.readingDirection = direction ?? bridge.snapshot.readingDirection
        updated.layoutMode = layoutMode ?? bridge.snapshot.layoutMode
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

private struct TaiyakuProgressScrubber: View {
    @Binding var value: Double
    let totalPages: Int
    let isRTL: Bool
    let breakpointPages: Set<Int>
    let onEditingChanged: (Bool) -> Void
    let onCancelScrubbing: () -> Void

    @GestureState private var isGestureActive = false
    @State private var didEndNormally = false

    private var maxIndex: Double {
        Double(max(totalPages - 1, 1))
    }

    private var fraction: CGFloat {
        let clamped = min(max(value, 0), maxIndex)
        return CGFloat(clamped / maxIndex)
    }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let railHeight: CGFloat = isGestureActive ? 6 : 3.5
            let fillWidth = max(width * fraction, railHeight)
            let thumbX = isRTL ? width * (1 - fraction) : width * fraction
            let sortedBreakpoints = breakpointPages
                .filter { $0 >= 0 && $0 < totalPages }
                .sorted()

            ZStack(alignment: .leading) {
                // Full hairline track (matching web `.reader-progress`)
                Capsule()
                    .fill(TaiyakuReaderPalette.line.opacity(0.95))
                    .overlay(
                        Capsule()
                            .stroke(Color.white.opacity(0.1), lineWidth: 0.5)
                    )
                    .frame(height: railHeight)

                // Vermilion-coral progress fill (matching web `.reader-progress-fill`)
                HStack(spacing: 0) {
                    if isRTL {
                        Spacer(minLength: 0)
                    }
                    Capsule()
                        .fill(TaiyakuReaderPalette.accent)
                        .frame(width: min(fillWidth, width), height: railHeight)
                    if !isRTL {
                        Spacer(minLength: 0)
                    }
                }

                // Subtle breakpoint tick marks along the rail so regrouped pages are easy to revisit.
                ForEach(sortedBreakpoints, id: \.self) { page in
                    let tickFrac = CGFloat(Double(page) / maxIndex)
                    let tickX = isRTL ? width * (1 - tickFrac) : width * tickFrac
                    Capsule()
                        .fill(TaiyakuReaderPalette.text.opacity(0.9))
                        .frame(width: 2.5, height: isGestureActive ? 11 : 8)
                        .position(x: min(max(tickX, 2), width - 2), y: geo.size.height / 2)
                }

                // Subtle round thumb handle (expands while scrubbing)
                Circle()
                    .fill(TaiyakuReaderPalette.accent)
                    .overlay(
                        Circle()
                            .stroke(TaiyakuReaderPalette.text, lineWidth: isGestureActive ? 2 : 1.5)
                    )
                    .shadow(color: Color.black.opacity(0.45), radius: 3, y: 1)
                    .frame(width: isGestureActive ? 16 : 11, height: isGestureActive ? 16 : 11)
                    .position(x: min(max(thumbX, 6), width - 6), y: geo.size.height / 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.12), value: isGestureActive)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isGestureActive) { _, state, _ in
                        state = true
                    }
                    .onChanged { gesture in
                        let rawFrac = min(max(gesture.location.x / width, 0), 1)
                        let directedFrac = isRTL ? (1 - rawFrac) : rawFrac
                        value = (Double(directedFrac) * maxIndex).rounded()
                    }
                    .onEnded { gesture in
                        let rawFrac = min(max(gesture.location.x / width, 0), 1)
                        let directedFrac = isRTL ? (1 - rawFrac) : rawFrac
                        value = (Double(directedFrac) * maxIndex).rounded()
                        didEndNormally = true
                        onEditingChanged(false)
                    }
            )
        }
        .environment(\.layoutDirection, .leftToRight)
        .frame(height: 24)
        .onChange(of: isGestureActive) { wasActive, nowActive in
            if !wasActive && nowActive {
                didEndNormally = false
                onEditingChanged(true)
            } else if wasActive && !nowActive {
                if !didEndNormally {
                    onCancelScrubbing()
                }
                didEndNormally = false
            }
        }
        .onDisappear {
            if isGestureActive && !didEndNormally {
                onCancelScrubbing()
            }
            didEndNormally = false
        }
        .accessibilityElement()
        .accessibilityLabel("Page Progress")
        .accessibilityValue("Page \(Int(value) + 1) of \(totalPages)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment:
                let next = min(value + 1, maxIndex)
                value = next
                onEditingChanged(false)
            case .decrement:
                let prev = max(value - 1, 0)
                value = prev
                onEditingChanged(false)
            @unknown default:
                break
            }
        }
    }
}

private struct ReaderGlassGroup<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

private extension View {
    @ViewBuilder
    func readerGlassSurface<S: Shape>(
        in shape: S,
        clear: Bool = false,
        interactive: Bool = false,
        tint: Color? = nil
    ) -> some View {
        if #available(iOS 26.0, *) {
            let base = clear ? Glass.clear : Glass.regular
            let tinted = tint.map { base.tint($0) } ?? base
            let configured = interactive ? tinted.interactive() : tinted
            self.glassEffect(configured, in: shape)
        } else {
            self
                .background {
                    if clear {
                        shape.fill(.ultraThinMaterial)
                            .overlay(shape.fill(tint ?? TaiyakuReaderPalette.ink.opacity(0.42)))
                    } else if let tint {
                        shape.fill(tint)
                    } else {
                        shape.fill(.ultraThinMaterial)
                    }
                }
                .overlay(
                    shape
                        .stroke(Color.white.opacity(0.18), lineWidth: 1)
                        .clipShape(shape)
                )
        }
    }

    func readerEmbeddedControlPill(active: Bool) -> some View {
        self
            .background(
                Capsule().fill(
                    active
                        ? TaiyakuReaderPalette.accent.opacity(0.90)
                        : TaiyakuReaderPalette.ink.opacity(0.64)
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    active
                        ? TaiyakuReaderPalette.accent
                        : Color.white.opacity(0.28),
                    lineWidth: 0.75
                )
            )
    }
}
#endif
