import CoreModels
import Foundation

/// Tracks a comic reader session's snapshotted inherited reading direction and live override
/// so explicit menu selections take effect immediately without altering the inherited fallback.
public struct MangaReaderDirectionState: Equatable, Sendable {
    public struct SelectionResult: Equatable, Sendable {
        public let choice: DirectionChoice
        public let didChangeOverride: Bool

        public init(choice: DirectionChoice, didChangeOverride: Bool) {
            self.choice = choice
            self.didChangeOverride = didChangeOverride
        }
    }

    public private(set) var choice: DirectionChoice

    public init(choice: DirectionChoice) {
        self.choice = choice
    }

    public var effectiveDirection: ReadingDirection {
        choice.effective
    }

    public var isPinned: Bool {
        choice.override != nil
    }

    public var automaticTitle: String {
        "Automatic (\(choice.inherited == .rtl ? "RTL" : "LTR"))"
    }

    @discardableResult
    public mutating func select(_ override: ReadingDirection?) -> SelectionResult {
        let didChange = choice.override != override
        choice = DirectionChoice(override: override, inherited: choice.inherited)
        return SelectionResult(choice: choice, didChangeOverride: didChange)
    }
}

/// Applies only layout and instant-turn edits onto a preferences copy, never writing reading direction.
public enum MangaReaderPreferencesIsolation: Sendable {
    public static func applying(
        to base: ReaderPreferences,
        layoutMode: PageLayoutMode,
        instantPageTurns: Bool
    ) -> ReaderPreferences {
        var updated = base
        updated.layoutMode = layoutMode
        updated.instantPageTurns = instantPageTurns
        return updated
    }
}

/// Identifies a remote-reconciled edition and page jump to apply once without emitting progress.
public struct ReconciledReaderTarget: Equatable, Sendable {
    public let token: UUID
    public let editionKey: String
    public let pageIndex: Int
    public let landAtEnd: Bool
    /// Where to go in a book, which has no fixed pages.
    public let bookProgress: Double?
    /// Exact block index when reconciling a `/book`-backed EPUB.
    public let blockIndex: Int?

    public init(
        token: UUID = UUID(),
        editionKey: String,
        pageIndex: Int,
        landAtEnd: Bool = false,
        bookProgress: Double? = nil,
        blockIndex: Int? = nil
    ) {
        self.token = token
        self.editionKey = editionKey
        self.pageIndex = pageIndex
        self.landAtEnd = landAtEnd
        self.bookProgress = bookProgress
        self.blockIndex = blockIndex
    }
}

/// Resolves initial comic-reader arguments and consumes any initial reconciled target token on mount.
public struct MangaReaderMountPlan: Equatable, Sendable {
    public let editionKey: String?
    public let pageIndex: Int
    public let landAtEnd: Bool
    public let consumedReconciledToken: UUID?

    public static func resolve(
        initialEditionKey: String?,
        initialPage: Int,
        landAtEnd: Bool,
        reconciledTarget: ReconciledReaderTarget?
    ) -> MangaReaderMountPlan {
        MangaReaderMountPlan(
            editionKey: reconciledTarget?.editionKey ?? initialEditionKey,
            pageIndex: reconciledTarget?.pageIndex ?? initialPage,
            landAtEnd: reconciledTarget?.landAtEnd ?? landAtEnd,
            consumedReconciledToken: reconciledTarget?.token
        )
    }

    public static func shouldApplyUpdate(
        reconciledTarget: ReconciledReaderTarget?,
        lastAppliedToken: UUID?
    ) -> Bool {
        guard let reconciledTarget else { return false }
        return lastAppliedToken != reconciledTarget.token
    }
}

/// Pure-Swift layout mode menu metadata and compare-availability filtering.
public enum MangaReaderLayoutMenu: Sendable {
    public static func availableLayoutModes(isCompareAvailable: Bool) -> [PageLayoutMode] {
        isCompareAvailable
            ? PageLayoutMode.allCases
            : PageLayoutMode.allCases.filter { $0 != .compare }
    }

    public static func layoutModeTitle(_ mode: PageLayoutMode) -> String {
        switch mode {
        case .single:
            return "Single"
        case .doubleSpread:
            return "Spread"
        case .vertical:
            return "Vertical"
        case .compare:
            return "Compare Editions"
        }
    }

    public static func layoutModeIcon(_ mode: PageLayoutMode) -> String {
        switch mode {
        case .single:
            return "doc"
        case .doubleSpread:
            return "book.pages"
        case .vertical:
            return "arrow.up.and.down.text.horizontal"
        case .compare:
            return "rectangle.split.2x1"
        }
    }
}

#if canImport(UIKit)
import ArchiveReader
import Observation
import SwiftUI
import TaiyakuAPI
import TaiyakuDesign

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

private struct MangaReaderRepresentable: UIViewControllerRepresentable {
    final class Coordinator {
        var lastAppliedReconciledToken: UUID?
        weak var bridge: ReaderControllerBridge?
    }

    let volume: Volume
    let editions: [Edition]
    let initialEditionKey: String?
    let initialPage: Int
    let landAtEnd: Bool
    let isActiveSession: Bool
    let initialPreferences: ReaderPreferences
    let instantPageTurns: Bool
    let initialRegroupBreakpointsByEdition: [String: Set<Int>]
    let initialLandscapePagesByEdition: [String: Set<Int>]
    let initialCompanionEditionKey: String?
    let initialViewportWidth: Double?
    let workDetail: TaiyakuWorkDetail?
    let reconciledTarget: ReconciledReaderTarget?
    let positionProbe: ReaderPositionProbe?
    let providerFactory: @MainActor (Edition) -> (any PageProvider)?
    let editionMapper: EditionPageMapper?
    let bridge: ReaderControllerBridge
    let onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval) -> Void)?
    let onRegroupBreakpointsChange: (@MainActor (_ editionKey: String, _ breakpoints: Set<Int>) -> Void)?
    let onLandscapePagesChange: (@MainActor (_ editionKey: String, _ landscapePages: Set<Int>) -> Void)?
    let onCompanionEditionChange: (@MainActor (_ editionKey: String) -> Void)?
    let onReachVolumeBoundary: @MainActor (VolumeBoundaryDirection, VolumeBoundaryAnchor?, VolumeBoundaryInteraction) -> Void
    let onInitialPageLoadFailure: (@MainActor (String) -> Void)?
    let onFirstContentReady: (@MainActor () -> Void)?
    let pageMeasurer: PageMeasurer?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> MangaReaderViewController {
        let mountPlan = MangaReaderMountPlan.resolve(
            initialEditionKey: initialEditionKey,
            initialPage: initialPage,
            landAtEnd: landAtEnd,
            reconciledTarget: reconciledTarget
        )
        let controller = MangaReaderViewController(
            volume: volume,
            editions: editions,
            initialEditionKey: mountPlan.editionKey,
            initialPage: mountPlan.pageIndex,
            landAtEnd: mountPlan.landAtEnd,
            preferences: initialPreferences,
            initialRegroupBreakpointsByEdition: initialRegroupBreakpointsByEdition,
            initialLandscapePagesByEdition: initialLandscapePagesByEdition,
            workDetail: workDetail,
            providerFactory: providerFactory,
            editionMapper: editionMapper,
            initialCompanionEditionKey: initialCompanionEditionKey,
            initialViewportWidth: initialViewportWidth ?? 0,
            onCompanionEditionChange: onCompanionEditionChange,
            pageMeasurer: pageMeasurer
        )

        controller.instantPageTurns = instantPageTurns
        controller.isActiveSession = isActiveSession

        context.coordinator.lastAppliedReconciledToken = mountPlan.consumedReconciledToken
        context.coordinator.bridge = bridge
        bridge.controller = controller
        bridge.update(from: controller.currentSnapshot)
        positionProbe?.check = { [weak controller] position in
            controller?.isShowing(editionKey: position.editionKey, pageIndex: position.pageIndex) ?? false
        }
        positionProbe?.checkScrolled = { [weak controller] in
            controller?.hasBeenScrolled ?? false
        }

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
        controller.onLandscapePagesChange = onLandscapePagesChange
        controller.onReachVolumeBoundary = onReachVolumeBoundary
        controller.onInitialPageLoadFailure = onInitialPageLoadFailure
        controller.onFirstContentReady = onFirstContentReady

        return controller
    }

    func updateUIViewController(_ uiViewController: MangaReaderViewController, context: Context) {
        uiViewController.instantPageTurns = instantPageTurns
        uiViewController.pageMeasurer = pageMeasurer
        uiViewController.isActiveSession = isActiveSession
        uiViewController.onReachVolumeBoundary = onReachVolumeBoundary
        uiViewController.onInitialPageLoadFailure = onInitialPageLoadFailure
        uiViewController.onFirstContentReady = onFirstContentReady
        uiViewController.updateConfiguration(
            editions: editions,
            workDetail: workDetail,
            providerFactory: providerFactory,
            editionMapper: editionMapper,
            onProgressChange: onProgressChange,
            onRegroupBreakpointsChange: onRegroupBreakpointsChange,
            onLandscapePagesChange: onLandscapePagesChange,
            initialCompanionEditionKey: initialCompanionEditionKey,
            onCompanionEditionChange: onCompanionEditionChange
        )
        if let reconciledTarget,
           MangaReaderMountPlan.shouldApplyUpdate(
               reconciledTarget: reconciledTarget,
               lastAppliedToken: context.coordinator.lastAppliedReconciledToken
           )
        {
            context.coordinator.lastAppliedReconciledToken = reconciledTarget.token
            uiViewController.applyReconciledPosition(
                editionKey: reconciledTarget.editionKey,
                pageIndex: reconciledTarget.pageIndex,
                landAtEnd: reconciledTarget.landAtEnd
            )
            bridge.update(from: uiViewController.currentSnapshot)
        }
    }

    static func dismantleUIViewController(_ uiViewController: MangaReaderViewController, coordinator: Coordinator) {
        uiViewController.recordSinglePageCompletionIfNeeded()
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
    private let landAtEnd: Bool
    private let isActiveSession: Bool
    private let managesStatusBar: Bool
    private let initialPreferences: ReaderPreferences
    private let seededPreferences: ReaderPreferences
    private let directionScopeLabel: String
    private let initialRegroupBreakpointsByEdition: [String: Set<Int>]
    private let initialLandscapePagesByEdition: [String: Set<Int>]
    private let initialCompanionEditionKey: String?
    private let workDetail: TaiyakuWorkDetail?
    private let reconciledTarget: ReconciledReaderTarget?
    private let serverPositionOffer: ServerPositionOffer?
    private let positionProbe: ReaderPositionProbe?
    private let currentVolumeShortLabel: String
    private let nextVolumeHint: NextVolumeHint?
    private let previousVolumeHint: NextVolumeHint?
    private let providerFactory: @MainActor (Edition) -> (any PageProvider)?
    private let editionMapper: EditionPageMapper?
    private let onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval) -> Void)?
    private let onRegroupBreakpointsChange: (@MainActor (_ editionKey: String, _ breakpoints: Set<Int>) -> Void)?
    private let onLandscapePagesChange: (@MainActor (_ editionKey: String, _ landscapePages: Set<Int>) -> Void)?
    private let onCompanionEditionChange: (@MainActor (_ editionKey: String) -> Void)?
    private let onDirectionChange: (@MainActor (ReadingDirection?) -> Void)?
    private let onPreferencesChange: (@MainActor (ReaderPreferences) -> Void)?
    private let onInstantPageTurnsChanged: (@MainActor (Bool) -> Void)?
    private let onAdvanceToNextVolume: (@MainActor () -> Void)?
    private let onRetreatToPreviousVolume: (@MainActor () -> Void)?
    private let onInitialPageLoadFailure: (@MainActor (String) -> Void)?
    private let onFirstContentReady: (@MainActor () -> Void)?
    private let onHUDVisibilityChange: (@MainActor (Bool) -> Void)?
    private let onDismiss: (@MainActor () -> Void)?
    private let pageMeasurer: PageMeasurer?

    @State private var bridge: ReaderControllerBridge
    @State private var directionState: MangaReaderDirectionState
    @State private var instantPageTurns: Bool
    @State private var endOfVolume = EndOfVolumeCoordinator()
    @State private var topHUDHeight: CGFloat = 56
    @State private var bottomHUDHeight: CGFloat = 176
    @State private var offerRoom = ServerPositionOfferRoom()

    public init(
        volume: Volume,
        editions: [Edition],
        initialEditionKey: String? = nil,
        initialPage: Int = 0,
        landAtEnd: Bool = false,
        isActiveSession: Bool = true,
        managesStatusBar: Bool = true,
        initialPreferences: ReaderPreferences = .default,
        directionChoice: DirectionChoice? = nil,
        directionScopeLabel: String = "This session only",
        initialInstantPageTurns: Bool? = nil,
        initialRegroupBreakpointsByEdition: [String: Set<Int>] = [:],
        initialLandscapePagesByEdition: [String: Set<Int>] = [:],
        initialCompanionEditionKey: String? = nil,
        workDetail: TaiyakuWorkDetail? = nil,
        reconciledTarget: ReconciledReaderTarget? = nil,
        serverPositionOffer: ServerPositionOffer? = nil,
        positionProbe: ReaderPositionProbe? = nil,
        currentVolumeShortLabel: String = "",
        nextVolumeHint: NextVolumeHint? = nil,
        previousVolumeHint: NextVolumeHint? = nil,
        providerFactory: @escaping @MainActor (Edition) -> (any PageProvider)?,
        editionMapper: EditionPageMapper? = nil,
        onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval) -> Void)? = nil,
        onRegroupBreakpointsChange: (@MainActor (_ editionKey: String, _ breakpoints: Set<Int>) -> Void)? = nil,
        onLandscapePagesChange: (@MainActor (_ editionKey: String, _ landscapePages: Set<Int>) -> Void)? = nil,
        onCompanionEditionChange: (@MainActor (_ editionKey: String) -> Void)? = nil,
        onDirectionChange: (@MainActor (ReadingDirection?) -> Void)? = nil,
        onPreferencesChange: (@MainActor (ReaderPreferences) -> Void)? = nil,
        onInstantPageTurnsChanged: (@MainActor (Bool) -> Void)? = nil,
        onAdvanceToNextVolume: (@MainActor () -> Void)? = nil,
        onRetreatToPreviousVolume: (@MainActor () -> Void)? = nil,
        onInitialPageLoadFailure: (@MainActor (String) -> Void)? = nil,
        onFirstContentReady: (@MainActor () -> Void)? = nil,
        onHUDVisibilityChange: (@MainActor (Bool) -> Void)? = nil,
        onDismiss: (@MainActor () -> Void)? = nil,
        // No default: a caller that left it out would turn page matching off without a word.
        pageMeasurer: PageMeasurer?
    ) {
        let resolvedChoice = directionChoice ?? DirectionChoice(
            override: nil,
            inherited: initialPreferences.readingDirection
        )
        var seededPreferences = initialPreferences
        seededPreferences.readingDirection = resolvedChoice.effective

        self.volume = volume
        self.editions = editions
        self.initialEditionKey = initialEditionKey
        self.initialPage = initialPage
        self.landAtEnd = landAtEnd
        self.isActiveSession = isActiveSession
        self.managesStatusBar = managesStatusBar
        self.initialPreferences = initialPreferences
        self.seededPreferences = seededPreferences
        self.directionScopeLabel = directionScopeLabel
        let sanitizedBreakpointsByEdition = initialRegroupBreakpointsByEdition.mapValues {
            Set($0.filter { $0 >= 0 })
        }
        self.initialRegroupBreakpointsByEdition = sanitizedBreakpointsByEdition
        let sanitizedLandscapeByEdition = initialLandscapePagesByEdition.mapValues {
            Set($0.filter { $0 >= 0 })
        }
        self.initialLandscapePagesByEdition = sanitizedLandscapeByEdition
        self.initialCompanionEditionKey = initialCompanionEditionKey
        self.workDetail = workDetail
        self.reconciledTarget = reconciledTarget
        self.serverPositionOffer = serverPositionOffer
        self.positionProbe = positionProbe
        self.currentVolumeShortLabel = currentVolumeShortLabel
        self.nextVolumeHint = nextVolumeHint
        self.previousVolumeHint = previousVolumeHint
        self.providerFactory = providerFactory
        self.editionMapper = editionMapper
        self.onProgressChange = onProgressChange
        self.onRegroupBreakpointsChange = onRegroupBreakpointsChange
        self.onLandscapePagesChange = onLandscapePagesChange
        self.onCompanionEditionChange = onCompanionEditionChange
        self.onDirectionChange = onDirectionChange
        self.onPreferencesChange = onPreferencesChange
        self.onInstantPageTurnsChanged = onInstantPageTurnsChanged
        self.onAdvanceToNextVolume = onAdvanceToNextVolume
        self.onRetreatToPreviousVolume = onRetreatToPreviousVolume
        self.onInitialPageLoadFailure = onInitialPageLoadFailure
        self.onFirstContentReady = onFirstContentReady
        self.onHUDVisibilityChange = onHUDVisibilityChange
        self.onDismiss = onDismiss
        self.pageMeasurer = pageMeasurer

        let mountPlan = MangaReaderMountPlan.resolve(
            initialEditionKey: initialEditionKey,
            initialPage: initialPage,
            landAtEnd: landAtEnd,
            reconciledTarget: reconciledTarget
        )
        let resolvedEdition = editions.first(where: { $0.key == mountPlan.editionKey })
            ?? editions.first(where: { $0.isDefault })
            ?? editions.first
        let resolvedEditionKey = resolvedEdition?.key ?? "default"
        let resolvedBreakpoints = sanitizedBreakpointsByEdition[resolvedEditionKey]
            ?? (seededPreferences.regroupPagesDefault ? [0] : [])
        let resolvedPageCount = resolvedEdition?.pageCount ?? 0
        let initialLandscape = SpreadLayoutCalculator.mergedLandscapePages(
            for: resolvedEditionKey,
            editions: editions,
            persistedByEdition: sanitizedLandscapeByEdition,
            workDetail: workDetail
        )
        let initialEffectiveLayoutMode = MangaComparePolicy.effectiveLayoutMode(
            preferred: seededPreferences.layoutMode,
            editions: editions,
            viewportWidth: 0
        )
        let initialSlots = SpreadLayoutCalculator.buildSlots(
            pageCount: resolvedPageCount,
            landscapePages: initialLandscape,
            mode: initialEffectiveLayoutMode,
            regroupBreakpoints: resolvedBreakpoints
        )

        let resolvedInitialPage = (mountPlan.landAtEnd && resolvedPageCount > 0)
            ? resolvedPageCount - 1
            : max(0, mountPlan.pageIndex)
        let isCompareAvailable = MangaComparePolicy.isAvailable(editions: editions)
        let resolvedCompanion = isCompareAvailable
            ? MangaComparePolicy.resolvedCompanionEdition(
                activeEditionKey: resolvedEditionKey,
                preferredCompanionKey: initialCompanionEditionKey,
                editions: editions
            )
            : nil
        let initialSnapshot = ReaderSnapshot(
            editionKey: resolvedEditionKey,
            editionLabel: resolvedEdition?.label ?? volume.title,
            currentPageIndex: resolvedInitialPage,
            totalPages: resolvedPageCount,
            isSwappingEdition: false,
            readingDirection: seededPreferences.readingDirection,
            preferredLayoutMode: seededPreferences.layoutMode,
            layoutMode: initialEffectiveLayoutMode,
            companionEditionKey: resolvedCompanion?.key,
            companionEditionLabel: resolvedCompanion?.label,
            isCompareAvailable: isCompareAvailable,
            regroupBreakpoints: resolvedBreakpoints,
            slots: initialSlots,
            landscapePages: initialLandscape
        )
        _bridge = State(initialValue: ReaderControllerBridge(initialSnapshot: initialSnapshot))
        _directionState = State(initialValue: MangaReaderDirectionState(choice: resolvedChoice))
        _instantPageTurns = State(
            initialValue: initialInstantPageTurns ?? seededPreferences.instantPageTurns
        )
    }

    private var isPadLayout: Bool {
        TaiyakuChromeMetrics.usesPadLayout(
            isRegularWidth: horizontalSizeClass == .regular,
            isRegularHeight: verticalSizeClass == .regular
        )
    }

    private var resolvedCurrentShortLabel: String {
        let explicit = currentVolumeShortLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            return explicit
        }
        if let hintLabel = nextVolumeHint?.currentShortLabel.trimmingCharacters(in: .whitespacesAndNewlines),
           !hintLabel.isEmpty
        {
            return hintLabel
        }
        if let hintLabel = previousVolumeHint?.currentShortLabel.trimmingCharacters(in: .whitespacesAndNewlines),
           !hintLabel.isEmpty
        {
            return hintLabel
        }
        if let number = volume.volumeNumber, number.isFinite, number > 0 {
            if number.truncatingRemainder(dividingBy: 1) == 0, number < Double(Int.max) {
                return "Vol. \(Int(number))"
            }
            return "Vol. \(number)"
        }
        return volume.title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var body: some View {
        let bottomFloat = TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: isPadLayout)

        GeometryReader { outerProxy in
            // Include horizontal safe-area insets so width matches the full-bleed collection view
            // (e.g. landscape iPhones where safe-area width can dip below `twoColumnMinWidth`).
            let rawFullWidth = outerProxy.size.width
                + outerProxy.safeAreaInsets.leading
                + outerProxy.safeAreaInsets.trailing
            let measuredWidth = (rawFullWidth.isFinite && rawFullWidth > 0)
                ? Double(rawFullWidth)
                : nil

            ZStack {
                Color.black.ignoresSafeArea()

                MangaReaderRepresentable(
                    volume: volume,
                    editions: editions,
                    initialEditionKey: initialEditionKey,
                    initialPage: initialPage,
                    landAtEnd: landAtEnd,
                    isActiveSession: isActiveSession,
                    initialPreferences: seededPreferences,
                    instantPageTurns: instantPageTurns,
                    initialRegroupBreakpointsByEdition: initialRegroupBreakpointsByEdition,
                    initialLandscapePagesByEdition: initialLandscapePagesByEdition,
                    initialCompanionEditionKey: initialCompanionEditionKey,
                    initialViewportWidth: measuredWidth,
                    workDetail: workDetail,
                    reconciledTarget: reconciledTarget,
                    positionProbe: positionProbe,
                    providerFactory: providerFactory,
                    editionMapper: editionMapper,
                    bridge: bridge,
                    onProgressChange: onProgressChange,
                    onRegroupBreakpointsChange: onRegroupBreakpointsChange,
                    onLandscapePagesChange: onLandscapePagesChange,
                    onCompanionEditionChange: onCompanionEditionChange,
                    onReachVolumeBoundary: { direction, anchor, interaction in
                        let targetHint = direction == .next ? nextVolumeHint : previousVolumeHint
                        endOfVolume.handleBoundaryAttempt(
                            direction: direction,
                            targetVolume: targetHint,
                            currentShortLabel: resolvedCurrentShortLabel,
                            anchor: anchor,
                            interaction: interaction
                        ) { confirmedDirection, _ in
                            switch confirmedDirection {
                            case .next:
                                onAdvanceToNextVolume?()
                            case .previous:
                                onRetreatToPreviousVolume?()
                            }
                        }
                    },
                    onInitialPageLoadFailure: onInitialPageLoadFailure,
                    onFirstContentReady: onFirstContentReady,
                    pageMeasurer: pageMeasurer
                )
                .ignoresSafeArea()

                if bridge.showHUD {
                    VStack(spacing: 0) {
                        topHUD
                            .background {
                                GeometryReader { proxy in
                                    Color.clear
                                        .onAppear { topHUDHeight = proxy.size.height }
                                        .onChange(of: proxy.size.height) { _, newHeight in
                                            topHUDHeight = newHeight
                                        }
                                }
                            }
                        Spacer()
                        bottomHUD
                            .background {
                                GeometryReader { proxy in
                                    Color.clear
                                        .onAppear { bottomHUDHeight = proxy.size.height }
                                        .onChange(of: proxy.size.height) { _, newHeight in
                                            bottomHUDHeight = newHeight
                                        }
                                }
                            }
                    }
                    // At the largest text sizes the bars need more width than the screen has. They must not
                    // give it to the layers above them, which would then run off its sides.
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .ignoresSafeArea(edges: .bottom)
                    .transition(.opacity)
                }

                VolumeBoundaryBannerOverlay(
                    state: endOfVolume.bannerState,
                    anchor: endOfVolume.displayAnchor,
                    showHUD: bridge.showHUD,
                    topHUDHeight: topHUDHeight,
                    bottomHUDHeight: bottomHUDHeight,
                    bottomFloatMargin: bottomFloat,
                    offerHeight: serverPositionOffer == nil || offerIsInTopBar ? 0 : offerRoom.offerHeight
                ) {
                    endOfVolume.confirmArmedTransition { confirmedDirection, _ in
                        switch confirmedDirection {
                        case .next:
                            onAdvanceToNextVolume?()
                        case .previous:
                            onRetreatToPreviousVolume?()
                        }
                    }
                }

                ServerPositionOfferOverlay(
                    offer: serverPositionOffer,
                    topInset: bridge.showHUD ? topHUDHeight + ServerPositionOfferRoom.gap : 16,
                    isOverMedia: true,
                    isInTopBar: offerIsInTopBar,
                    room: $offerRoom
                ) {
                    if let notice = bridge.noticeMessage {
                        noticeBanner(message: notice)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                if let measuredWidth {
                    bridge.controller?.setViewportWidth(measuredWidth)
                }
            }
            .onChange(of: measuredWidth) { _, newWidth in
                if let newWidth {
                    bridge.controller?.setViewportWidth(newWidth)
                }
            }
        }
        .modifier(ConditionalStatusBarHidden(enabled: managesStatusBar, isHidden: !bridge.showHUD))
        .onChange(of: bridge.showHUD) { _, visible in
            onHUDVisibilityChange?(visible)
        }
        .preferredColorScheme(.dark)
        .onChange(of: bridge.snapshot.currentPageIndex) { oldPage, newPage in
            let slots = bridge.snapshot.slots
            let oldSlot = SpreadLayoutCalculator.slotIndex(forPage: oldPage, in: slots)
            let newSlot = SpreadLayoutCalculator.slotIndex(forPage: newPage, in: slots)
            if oldSlot != newSlot || !isSlotAtActiveBannerBoundary(slot: newSlot, slotCount: slots.count) {
                endOfVolume.disarm()
            }
        }
        .onChange(of: bridge.snapshot.slots) { _, newSlots in
            let currentSlot = SpreadLayoutCalculator.slotIndex(
                forPage: bridge.snapshot.currentPageIndex,
                in: newSlots
            )
            if !isSlotAtActiveBannerBoundary(slot: currentSlot, slotCount: newSlots.count) {
                endOfVolume.disarm()
            }
        }
        .onChange(of: bridge.snapshot.editionKey) { _, _ in
            endOfVolume.disarm()
        }
        .onChange(of: nextVolumeHint) { _, _ in
            endOfVolume.disarm()
        }
        .onChange(of: previousVolumeHint) { _, _ in
            endOfVolume.disarm()
        }
        .onDisappear {
            endOfVolume.disarm()
            bridge.clearThumbnailCache()
        }
    }

    private func isSlotAtActiveBannerBoundary(slot: Int?, slotCount: Int) -> Bool {
        switch endOfVolume.bannerState.boundaryDirection {
        case .next:
            return slot != nil && slotCount > 0 && slot == slotCount - 1
        case .previous:
            return slot == 0 && slotCount > 0
        case nil:
            return true
        }
    }

    // MARK: - Top HUD

    private var offerIsInTopBar: Bool {
        bridge.showHUD && !offerRoom.fitsBetweenBars(top: topHUDHeight, bottom: bottomHUDHeight)
    }

    private var topHUD: some View {
        VStack(spacing: 0) {
            TaiyakuGlassGroup(spacing: 10) {
                HStack(spacing: 10) {
                    Button {
                        bridge.controller?.recordSinglePageCompletionIfNeeded()
                        if let onDismiss {
                            onDismiss()
                        } else {
                            dismiss()
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                            .frame(width: 40, height: 40)
                            .contentShape(Circle())
                    }
                    .taiyakuGlassSurface(in: Circle(), role: .mediaOverlay(), interactive: true)
                    .accessibilityLabel("Close Reader")

                    if let serverPositionOffer, offerIsInTopBar {
                        titleCapsule
                            .replaced(by: serverPositionOffer, isOverMedia: true)
                    } else {
                        titleCapsule

                        Spacer(minLength: 8)
                    }

                    if editions.count > 1 {
                        editionPickerPill
                    } else if let edition = editions.first {
                        Text(edition.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay())
                    }
                }
            }
            .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
            .padding(.top, 8)

            compareSideLabelsRow
        }
    }

    @ViewBuilder
    private var compareSideLabelsRow: some View {
        if bridge.snapshot.layoutMode == .compare,
           let companionLabel = bridge.snapshot.companionEditionLabel,
           !companionLabel.isEmpty
        {
            let order = MangaComparePolicy.sideOrder(readingDirection: bridge.snapshot.readingDirection)
            let activeLabel = bridge.snapshot.editionLabel
            let leftText = order.leftIsCompanion ? companionLabel : activeLabel
            let rightText = order.rightIsCompanion ? companionLabel : activeLabel

            HStack(spacing: 12) {
                comparePaneLabel(text: leftText, isActive: !order.leftIsCompanion)
                Spacer(minLength: 12)
                comparePaneLabel(text: rightText, isActive: !order.rightIsCompanion)
            }
            .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
            .padding(.top, 6)
        }
    }

    private func comparePaneLabel(text: String, isActive: Bool) -> some View {
        Text(text)
            .font(.caption2.weight(isActive ? .semibold : .regular))
            .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.75))
            .lineLimit(1)
            .truncationMode(.tail)
            .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay())
            .accessibilityLabel(isActive ? "\(text), active edition" : "\(text), companion edition")
    }

    private var titleCapsule: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(volume.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(pageCounterText)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.78))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay())
    }

    private var editionPickerPill: some View {
        let isComparing = bridge.snapshot.layoutMode == .compare
            && bridge.snapshot.companionEditionKey != nil
            && !(bridge.snapshot.companionEditionLabel ?? "").isEmpty
        let companionKey = bridge.snapshot.companionEditionKey
        let companionLabel = bridge.snapshot.companionEditionLabel ?? ""
        let comicEditions = editions.filter { $0.mediaKind == .comic }
        let pillTitle = isComparing
            ? "\(bridge.snapshot.editionLabel) ⇄ \(companionLabel)"
            : bridge.snapshot.editionLabel

        return Menu {
            if isComparing, let companionKey {
                Button {
                    bridge.controller?.swapActiveAndCompanion()
                } label: {
                    Label("Swap Editions", systemImage: "arrow.left.arrow.right")
                }

                Section("Active Edition") {
                    ForEach(editions) { edition in
                        Button {
                            if edition.key == companionKey {
                                bridge.controller?.swapActiveAndCompanion()
                            } else {
                                bridge.controller?.switchEdition(to: edition.key)
                            }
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
                }

                if comicEditions.count >= 3 {
                    Section("Companion Edition") {
                        ForEach(comicEditions.filter { $0.key != bridge.snapshot.editionKey }) { edition in
                            Button {
                                bridge.controller?.setCompanionEdition(to: edition.key)
                            } label: {
                                HStack {
                                    Text(edition.label)
                                    if edition.key == companionKey {
                                        Image(systemName: "checkmark")
                                    } else if edition.downloadState.isCompleted {
                                        Image(systemName: "arrow.down.circle.fill")
                                    } else {
                                        Image(systemName: "icloud")
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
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
                Text(pillTitle)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay(), interactive: true)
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
        let bottomFloat = TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: isPadLayout)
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
                    prefetchCache: bridge.controller?.activePrefetchCache,
                    onSelectSlot: { slot, began in
                        bridge.isScrubbing = false
                        bridge.controller?.beginTurn(at: began)
                        bridge.controller?.jumpToSlot(slot, animated: false)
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
                        .foregroundStyle(TaiyakuPalette.text)
                        .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                        .frame(minWidth: 32, alignment: .leading)

                    TaiyakuProgressScrubber(
                        value: $bridge.scrubPageValue,
                        totalPages: bridge.snapshot.totalPages,
                        isRTL: flowsRTL,
                        breakpointPages: bridge.snapshot.layoutMode == .doubleSpread
                            ? bridge.snapshot.regroupBreakpoints
                            : [],
                        onEditingChanged: { editing, began in
                            bridge.isScrubbing = editing
                            if !editing {
                                bridge.controller?.beginTurn(at: began)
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
                        .foregroundStyle(TaiyakuPalette.text.opacity(0.82))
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
        .taiyakuGlassSurface(
            in: RoundedRectangle(cornerRadius: TaiyakuChromeMetrics.hudCornerRadius, style: .continuous),
            role: .mediaOverlay()
        )
        .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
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
        let effective = directionState.effectiveDirection
        let isRTL = effective == .rtl
        let isPinned = directionState.isPinned
        return Menu {
            Section(directionScopeLabel) {
                Button {
                    applyDirectionSelection(nil)
                } label: {
                    directionMenuOptionLabel(
                        directionState.automaticTitle,
                        isSelected: directionState.choice.override == nil
                    )
                }
                Button {
                    applyDirectionSelection(.rtl)
                } label: {
                    directionMenuOptionLabel(
                        "Right-to-left",
                        isSelected: directionState.choice.override == .rtl
                    )
                }
                Button {
                    applyDirectionSelection(.ltr)
                } label: {
                    directionMenuOptionLabel(
                        "Left-to-right",
                        isSelected: directionState.choice.override == .ltr
                    )
                }
            }
        } label: {
            Label(isRTL ? "RTL" : "LTR", systemImage: isRTL ? "arrow.left" : "arrow.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isPinned ? .white : TaiyakuPalette.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .taiyakuEmbeddedControlPill(active: isPinned)
        }
        .accessibilityLabel("Reading Direction")
        .accessibilityValue(
            directionState.choice.override == nil
                ? directionState.automaticTitle
                : (isRTL ? "Right-to-left" : "Left-to-right")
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

    private func applyDirectionSelection(_ override: ReadingDirection?) {
        let result = directionState.select(override)
        bridge.controller?.setReadingDirection(result.choice.effective)
        if result.didChangeOverride {
            onDirectionChange?(override)
        }
    }

    private var layoutModeMenu: some View {
        let modes = Self.availableLayoutModes(isCompareAvailable: bridge.snapshot.isCompareAvailable)
        return Menu {
            ForEach(modes, id: \.self) { mode in
                Button {
                    bridge.controller?.setLayoutMode(mode)
                    notifyPreferencesChange(layoutMode: mode)
                } label: {
                    HStack {
                        Label(Self.layoutModeTitle(mode), systemImage: Self.layoutModeIcon(mode))
                        if mode == bridge.snapshot.preferredLayoutMode {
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
            .foregroundStyle(TaiyakuPalette.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .taiyakuEmbeddedControlPill(active: false)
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
            .foregroundStyle(active ? .white : TaiyakuPalette.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .taiyakuEmbeddedControlPill(active: active)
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
            .foregroundStyle(activeCount > 0 ? .white : TaiyakuPalette.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .taiyakuEmbeddedControlPill(active: activeCount > 0)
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
        .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay())
        .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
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

    internal var callerInitialPreferences: ReaderPreferences {
        initialPreferences
    }

    internal var sessionSeededPreferences: ReaderPreferences {
        seededPreferences
    }

    internal func notifyPreferencesChange(
        layoutMode: PageLayoutMode? = nil,
        instantPageTurns: Bool? = nil
    ) {
        guard let onPreferencesChange else { return }
        let updated = MangaReaderPreferencesIsolation.applying(
            to: initialPreferences,
            layoutMode: layoutMode ?? bridge.snapshot.preferredLayoutMode,
            instantPageTurns: instantPageTurns ?? self.instantPageTurns
        )
        onPreferencesChange(updated)
    }

    public static func availableLayoutModes(isCompareAvailable: Bool) -> [PageLayoutMode] {
        MangaReaderLayoutMenu.availableLayoutModes(isCompareAvailable: isCompareAvailable)
    }

    public static func layoutModeTitle(_ mode: PageLayoutMode) -> String {
        MangaReaderLayoutMenu.layoutModeTitle(mode)
    }

    public static func layoutModeIcon(_ mode: PageLayoutMode) -> String {
        MangaReaderLayoutMenu.layoutModeIcon(mode)
    }
}

private struct TaiyakuProgressScrubber: View {
    @Binding var value: Double
    let totalPages: Int
    let isRTL: Bool
    let breakpointPages: Set<Int>
    /// `began` is the system uptime at which the finger went down.
    let onEditingChanged: (_ editing: Bool, _ began: TimeInterval) -> Void
    let onCancelScrubbing: () -> Void

    @GestureState private var isGestureActive = false
    @State private var didEndNormally = false
    @State private var touchDown: TimeInterval?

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
                    .fill(TaiyakuPalette.line.opacity(0.95))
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
                        .fill(TaiyakuPalette.readerAccent)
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
                        .fill(TaiyakuPalette.text.opacity(0.9))
                        .frame(width: 2.5, height: isGestureActive ? 11 : 8)
                        .position(x: min(max(tickX, 2), width - 2), y: geo.size.height / 2)
                }

                // Subtle round thumb handle (expands while scrubbing)
                Circle()
                    .fill(TaiyakuPalette.readerAccent)
                    .overlay(
                        Circle()
                            .stroke(TaiyakuPalette.text, lineWidth: isGestureActive ? 2 : 1.5)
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
                        if touchDown == nil {
                            touchDown = ProcessInfo.processInfo.systemUptime
                        }
                        let rawFrac = min(max(gesture.location.x / width, 0), 1)
                        let directedFrac = isRTL ? (1 - rawFrac) : rawFrac
                        value = (Double(directedFrac) * maxIndex).rounded()
                    }
                    .onEnded { gesture in
                        let rawFrac = min(max(gesture.location.x / width, 0), 1)
                        let directedFrac = isRTL ? (1 - rawFrac) : rawFrac
                        value = (Double(directedFrac) * maxIndex).rounded()
                        didEndNormally = true
                        onEditingChanged(false, touchDown ?? ProcessInfo.processInfo.systemUptime)
                        touchDown = nil
                    }
            )
        }
        .environment(\.layoutDirection, .leftToRight)
        .frame(height: 24)
        .onChange(of: isGestureActive) { wasActive, nowActive in
            if !wasActive && nowActive {
                didEndNormally = false
                onEditingChanged(true, touchDown ?? ProcessInfo.processInfo.systemUptime)
            } else if wasActive && !nowActive {
                touchDown = nil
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
                onEditingChanged(false, ProcessInfo.processInfo.systemUptime)
            case .decrement:
                let prev = max(value - 1, 0)
                value = prev
                onEditingChanged(false, ProcessInfo.processInfo.systemUptime)
            @unknown default:
                break
            }
        }
    }
}
private struct ConditionalStatusBarHidden: ViewModifier {
    let enabled: Bool
    let isHidden: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.statusBarHidden(isHidden)
        } else {
            content
        }
    }
}
#endif
