#if canImport(UIKit)
import CoreModels
import Observation
import SafariServices
import SwiftUI
import TaiyakuAPI
import TaiyakuDesign
import UIKit
import WebKit

private struct TaiyakuBookFootnoteTarget: Identifiable, Equatable {
    let editionKey: String
    let blockIndex: Int

    var id: String { "\(editionKey):\(blockIndex)" }
}

private struct TaiyakuBookFigureTarget: Identifiable, Equatable {
    let editionKey: String
    let imageIndex: Int
    let alt: String

    var id: String { "\(editionKey):\(imageIndex)" }
}

private struct TaiyakuBookExternalURLTarget: Identifiable, Equatable {
    let url: URL

    var id: String { url.absoluteString }
}

@MainActor
@Observable
private final class TaiyakuBookReaderBridge {
    weak var controller: TaiyakuBookReaderViewController?
    var snapshot: TaiyakuBookSnapshot
    var showHUD = false {
        didSet {
            guard oldValue, !showHUD else { return }
            showAppearanceSheet = false
            if TaiyakuBookPolicy.isSearchEmpty(search.query) { showSearchPanel = false }
        }
    }
    /// Beside the menu's state, so that whatever closes the menu closes the text settings in the same animation.
    var showAppearanceSheet = false
    /// Here for the same reason: an empty search panel closes with the menu.
    var showSearchPanel = false
    let search: TaiyakuBookSearchController
    var noticeMessage: String?
    var isScrubbing = false
    var scrubProgress: Double
    var pendingScrubCommitProgress: Double?
    @ObservationIgnored private(set) var scrubBegan: TimeInterval = 0
    var activeFootnote: TaiyakuBookFootnoteTarget?
    var activeFigure: TaiyakuBookFigureTarget?
    var activeExternalURL: TaiyakuBookExternalURLTarget?

    private var noticeDismissTask: Task<Void, Never>?

    init(initialSnapshot: TaiyakuBookSnapshot, search: TaiyakuBookSearchController) {
        self.snapshot = initialSnapshot
        self.search = search
        let rawProgress = initialSnapshot.bookProgress
        self.scrubProgress = rawProgress.isFinite ? min(max(rawProgress, 0.0), 1.0) : 0.0
    }

    func update(from newSnapshot: TaiyakuBookSnapshot) {
        let hadPendingCommit = pendingScrubCommitProgress != nil
        if newSnapshot == snapshot && !hadPendingCommit {
            return
        }
        snapshot = newSnapshot
        pendingScrubCommitProgress = nil
        if !isScrubbing {
            let rawProgress = newSnapshot.bookProgress
            scrubProgress = rawProgress.isFinite ? min(max(rawProgress, 0.0), 1.0) : 0.0
        }
    }

    func beginScrubbing() {
        pendingScrubCommitProgress = nil
        isScrubbing = true
        scrubBegan = ProcessInfo.processInfo.systemUptime
    }

    func commitScrubbing(to progress: Double) {
        let clamped = progress.isFinite ? min(max(progress, 0.0), 1.0) : 0.0
        pendingScrubCommitProgress = clamped
        scrubProgress = clamped
        isScrubbing = false
    }

    func toggleHUD() {
        withAnimation(.easeOut(duration: 0.14)) {
            showHUD.toggle()
        }
    }

    func presentNotice(_ message: String) {
        noticeDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) {
            noticeMessage = message
        }
        noticeDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                self?.noticeMessage = nil
            }
        }
    }

    func presentExternalURL(_ url: URL) {
        guard TaiyakuBookTapRouter.isSafeExternalURL(url) else { return }
        activeExternalURL = TaiyakuBookExternalURLTarget(url: url)
    }
}

private struct TaiyakuBookReaderRepresentable: UIViewControllerRepresentable {
    final class Coordinator {
        var lastBook: TaiyakuBookDocument?
        var lastEditions: [Edition]?
        var lastIsOffline: Bool?
        var lastActiveEditionKey: String?
        var lastReportedActiveEditionKey: String?
        var lastAppliedReconciledToken: UUID?
        let panelWatch = BookPanelWatch()
    }

    let volume: Volume
    let book: TaiyakuBookDocument
    let editions: [Edition]
    let activeEditionKey: String
    let initialCompanionEditionKey: String?
    let isOffline: Bool
    let initialLocator: BookLocator?
    let preferences: BookReaderPreferences
    let isSystemChromeVisible: Bool
    let isMenuOpen: Bool
    let isSearchOpen: Bool
    /// Whether the search panel stands beside the page, not in a sheet over it.
    let docksPanels: Bool
    let reconciledTarget: ReconciledReaderTarget?
    let positionProbe: ReaderPositionProbe?
    let imageLoader: TaiyakuBookImageLoader
    let bridge: TaiyakuBookReaderBridge
    let onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval?) -> Void)?
    let onCompanionEditionChange: (@MainActor (String) -> Void)?
    let onActiveEditionChange: (@MainActor (String) -> Void)?
    let onReachVolumeBoundary: @MainActor (VolumeBoundaryDirection, VolumeBoundaryAnchor?, VolumeBoundaryInteraction) -> Void
    let onFirstContentReady: (@MainActor () -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> TaiyakuBookReaderViewController {
        let controller = TaiyakuBookReaderViewController(
            volumeID: volume.id,
            book: book,
            editions: editions,
            activeEditionKey: activeEditionKey,
            companionEditionKey: initialCompanionEditionKey,
            isOffline: isOffline,
            initialLocator: initialLocator,
            preferences: preferences,
            imageLoader: imageLoader
        )
        let initialSnapshot = controller.currentSnapshot
        context.coordinator.lastBook = book
        context.coordinator.lastEditions = editions
        context.coordinator.lastIsOffline = isOffline
        context.coordinator.lastActiveEditionKey = activeEditionKey
        context.coordinator.lastReportedActiveEditionKey = initialSnapshot.activeEditionKey

        bridge.controller = controller
        bridge.update(from: initialSnapshot)
        positionProbe?.check = { [weak controller] position in
            controller?.isShowing(
                editionKey: position.editionKey,
                blockIndex: position.bookLocator?.blockIndex,
                bookProgress: position.bookLocator?.bookProgress,
                isCompleted: position.isCompleted
            ) ?? false
        }

        bindCallbacks(on: controller, coordinator: context.coordinator)
        controller.setSystemChromeVisible(isSystemChromeVisible)
        controller.isMenuOpen = isMenuOpen
        return controller
    }

    func updateUIViewController(_ uiViewController: TaiyakuBookReaderViewController, context: Context) {
        bindCallbacks(on: uiViewController, coordinator: context.coordinator)
        uiViewController.setSystemChromeVisible(isSystemChromeVisible)
        uiViewController.isMenuOpen = isMenuOpen
        context.coordinator.panelWatch.look(
            at: BookPanelState(isOpen: isSearchOpen, isDocked: docksPanels),
            inVerticalBook: uiViewController.currentSnapshot.isVertical,
            willSlide: uiViewController.dockedPanelWillMove(opens:side:)
        )
        uiViewController.applyPreferences(preferences)

        if context.coordinator.lastBook != book
            || context.coordinator.lastEditions != editions
            || context.coordinator.lastIsOffline != isOffline
        {
            context.coordinator.lastBook = book
            context.coordinator.lastEditions = editions
            context.coordinator.lastIsOffline = isOffline
            uiViewController.updateBookDocument(book, editions: editions, isOffline: isOffline)
        }

        if context.coordinator.lastActiveEditionKey != activeEditionKey {
            context.coordinator.lastActiveEditionKey = activeEditionKey
            if activeEditionKey != uiViewController.currentSnapshot.activeEditionKey {
                // Record before switching so the resulting snapshot does not echo back to the parent.
                context.coordinator.lastReportedActiveEditionKey = activeEditionKey
                uiViewController.selectActiveEdition(activeEditionKey)
            }
        }

        if let reconciledTarget,
           context.coordinator.lastAppliedReconciledToken != reconciledTarget.token
        {
            context.coordinator.lastAppliedReconciledToken = reconciledTarget.token
            uiViewController.applyReconciledPosition(
                editionKey: reconciledTarget.editionKey,
                blockIndex: reconciledTarget.blockIndex,
                bookProgress: reconciledTarget.bookProgress,
                landAtEnd: reconciledTarget.landAtEnd
            )
        }
    }

    static func dismantleUIViewController(_ uiViewController: TaiyakuBookReaderViewController, coordinator: Coordinator) {
        uiViewController.cleanup()
    }

    private func bindCallbacks(on controller: TaiyakuBookReaderViewController, coordinator: Coordinator) {
        let onActiveChange = onActiveEditionChange
        controller.onStateChange = { [weak bridge, weak coordinator] snapshot in
            bridge?.update(from: snapshot)
            guard let coordinator else { return }
            if coordinator.lastReportedActiveEditionKey != snapshot.activeEditionKey {
                coordinator.lastReportedActiveEditionKey = snapshot.activeEditionKey
                onActiveChange?(snapshot.activeEditionKey)
            }
        }
        controller.onToggleHUD = { [weak bridge] in
            bridge?.toggleHUD()
        }
        controller.onNotice = { [weak bridge] message in
            bridge?.presentNotice(message)
        }
        controller.onProgressChange = onProgressChange
        controller.onCompanionEditionChange = onCompanionEditionChange
        controller.onOpenFootnote = { [weak bridge] editionKey, blockIndex in
            bridge?.activeFootnote = TaiyakuBookFootnoteTarget(
                editionKey: editionKey,
                blockIndex: blockIndex
            )
        }
        controller.onOpenFigure = { [weak bridge] editionKey, imageIndex, alt in
            bridge?.activeFigure = TaiyakuBookFigureTarget(
                editionKey: editionKey,
                imageIndex: imageIndex,
                alt: alt
            )
        }
        controller.onOpenExternalURL = { [weak bridge] url in
            bridge?.presentExternalURL(url)
        }
        controller.onReachVolumeBoundary = onReachVolumeBoundary
        controller.onFirstContentReady = onFirstContentReady
    }
}

/// Full-screen SwiftUI reader for `/book`-backed EPUBs supporting single-edition, side-by-side
/// Compare, and Interlinear reading with live appearance customization, TOC, search, footnotes,
/// and zoomable figures.
@MainActor
public struct TaiyakuBookReaderView: View {
    private let volume: Volume
    private let book: TaiyakuBookDocument
    /// Whether any edition has a heading, not only the one on screen.
    private let hasChapters: Bool
    private let editions: [Edition]
    private let activeEditionKey: String
    private let initialCompanionEditionKey: String?
    private let isOffline: Bool
    private let initialLocator: BookLocator?
    private let isActiveSession: Bool
    private let managesStatusBar: Bool
    private let reconciledTarget: ReconciledReaderTarget?
    private let serverPositionOffer: ServerPositionOffer?
    private let positionProbe: ReaderPositionProbe?
    private let currentVolumeShortLabel: String?
    private let nextVolumeHint: NextVolumeHint?
    private let previousVolumeHint: NextVolumeHint?
    private let imageLoader: TaiyakuBookImageLoader
    private let onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval?) -> Void)?
    private let onPreferencesChange: (@MainActor (BookReaderPreferences) -> Void)?
    private let onCompanionEditionChange: (@MainActor (String) -> Void)?
    private let onActiveEditionChange: (@MainActor (String) -> Void)?
    private let onAdvanceToNextVolume: (@MainActor () -> Void)?
    private let onRetreatToPreviousVolume: (@MainActor () -> Void)?
    private let onFirstContentReady: (@MainActor () -> Void)?
    private let onHUDVisibilityChange: (@MainActor (Bool) -> Void)?
    private let onDismiss: (@MainActor () -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var bridge: TaiyakuBookReaderBridge
    @State private var preferences: BookReaderPreferences
    @State private var searchController: TaiyakuBookSearchController
    @State private var endOfVolume = EndOfVolumeCoordinator()
    @State private var topHUDHeight: CGFloat = 56
    @State private var panelHeadroom = BookPanelHeadroom()
    @State private var bottomHUDHeight: CGFloat = 108
    @State private var offerRoom = ServerPositionOfferRoom()
    @State private var showTOCSheet = false
    @State private var shouldFocusSearchOnOpen = false
    @State private var searchFocusTrigger = 0
    @State private var searchChoiceCount = 0

    public init(
        volume: Volume,
        book: TaiyakuBookDocument,
        editions: [Edition],
        activeEditionKey: String,
        initialCompanionEditionKey: String? = nil,
        isOffline: Bool = false,
        initialLocator: BookLocator? = nil,
        isActiveSession: Bool = true,
        managesStatusBar: Bool = true,
        initialPreferences: BookReaderPreferences = .default,
        reconciledTarget: ReconciledReaderTarget? = nil,
        serverPositionOffer: ServerPositionOffer? = nil,
        positionProbe: ReaderPositionProbe? = nil,
        currentVolumeShortLabel: String? = nil,
        nextVolumeHint: NextVolumeHint? = nil,
        previousVolumeHint: NextVolumeHint? = nil,
        imageLoader: @escaping TaiyakuBookImageLoader,
        onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval?) -> Void)? = nil,
        onPreferencesChange: (@MainActor (BookReaderPreferences) -> Void)? = nil,
        onCompanionEditionChange: (@MainActor (String) -> Void)? = nil,
        onActiveEditionChange: (@MainActor (String) -> Void)? = nil,
        onAdvanceToNextVolume: (@MainActor () -> Void)? = nil,
        onRetreatToPreviousVolume: (@MainActor () -> Void)? = nil,
        onFirstContentReady: (@MainActor () -> Void)? = nil,
        onHUDVisibilityChange: (@MainActor (Bool) -> Void)? = nil,
        onDismiss: (@MainActor () -> Void)? = nil
    ) {
        self.volume = volume
        self.book = book
        self.hasChapters = book.editions.values.contains { $0.blocks.contains(where: \.heading) }
        self.editions = editions
        self.activeEditionKey = activeEditionKey
        self.initialCompanionEditionKey = initialCompanionEditionKey
        self.isOffline = isOffline
        self.initialLocator = initialLocator
        self.isActiveSession = isActiveSession
        self.managesStatusBar = managesStatusBar
        self.reconciledTarget = reconciledTarget
        self.serverPositionOffer = serverPositionOffer
        self.positionProbe = positionProbe
        self.currentVolumeShortLabel = currentVolumeShortLabel
        self.nextVolumeHint = nextVolumeHint
        self.previousVolumeHint = previousVolumeHint
        self.imageLoader = imageLoader
        self.onProgressChange = onProgressChange
        self.onPreferencesChange = onPreferencesChange
        self.onCompanionEditionChange = onCompanionEditionChange
        self.onActiveEditionChange = onActiveEditionChange
        self.onAdvanceToNextVolume = onAdvanceToNextVolume
        self.onRetreatToPreviousVolume = onRetreatToPreviousVolume
        self.onFirstContentReady = onFirstContentReady
        self.onHUDVisibilityChange = onHUDVisibilityChange
        self.onDismiss = onDismiss

        let resolvedActiveKey = book.editions[activeEditionKey] != nil
            ? activeEditionKey
            : (TaiyakuBookEngine.editionOrder(in: book).first ?? activeEditionKey)
        let selectable = TaiyakuBookPolicy.selectableEditions(
            from: editions,
            in: book,
            isOffline: isOffline
        )
        let effectiveMode = TaiyakuBookPolicy.effectiveViewMode(
            preferred: initialPreferences.editionViewMode,
            selectableEditions: selectable,
            hasBookDocument: true
        )
        let companion = TaiyakuBookPolicy.resolvedCompanionEdition(
            activeEditionKey: resolvedActiveKey,
            preferredCompanionKey: initialCompanionEditionKey,
            selectableEditions: selectable
        )
        let activeBookEdition = book.editions[resolvedActiveKey]
        let companionBookEdition = companion.flatMap { book.editions[$0.key] }
        let blocks = activeBookEdition?.blocks ?? []
        let starts = TaiyakuBookEngine.characterStarts(of: blocks)
        let entries = TaiyakuBookEngine.contents(of: blocks)
        let initialBlock: Int
        if let explicitBlock = initialLocator?.blockIndex {
            initialBlock = blocks.isEmpty ? 0 : min(max(0, explicitBlock), blocks.count - 1)
        } else if let progress = initialLocator?.bookProgress {
            initialBlock = blocks.isEmpty
                ? 0
                : min(max(0, TaiyakuBookEngine.blockIndex(starts: starts, progress: progress)), blocks.count - 1)
        } else {
            initialBlock = 0
        }
        let isVertical = activeBookEdition.map {
            TaiyakuBookPolicy.resolvesToVertical(
                mode: effectiveMode,
                writingDirection: initialPreferences.writingDirection,
                activeEdition: $0
            )
        } ?? false
        let isActiveJapanese = activeBookEdition.map {
            TaiyakuBookEngine.isJapanese(edition: $0)
        } ?? false
        let showsFurigana = activeBookEdition.map {
            TaiyakuBookPolicy.showsFuriganaToggle(
                mode: effectiveMode,
                activeEdition: $0,
                companionEdition: companionBookEdition
            )
        } ?? false

        let initialSnapshot = TaiyakuBookSnapshot(
            bookTitle: book.title.isEmpty ? volume.title : book.title,
            activeEditionKey: resolvedActiveKey,
            activeEditionLabel: activeBookEdition?.label ?? resolvedActiveKey,
            companionEditionKey: effectiveMode == .oneEdition ? nil : companion?.key,
            companionEditionLabel: effectiveMode == .oneEdition ? nil : companionBookEdition?.label,
            selectableEditions: selectable,
            preferredViewMode: initialPreferences.editionViewMode,
            effectiveViewMode: effectiveMode,
            hideInterlinearTranslation: initialPreferences.hideInterlinearTranslation,
            blockIndex: initialBlock,
            blockCount: blocks.count,
            chapterTitle: TaiyakuBookEngine.entryIndex(in: entries, at: initialBlock).map { entries[$0].title },
            pageIndex: 0,
            pageCount: 1,
            bookProgress: TaiyakuBookEngine.bookProgress(starts: starts, blockIndex: initialBlock),
            isRTL: isVertical,
            isVertical: isVertical,
            isActiveJapanese: isActiveJapanese,
            showsFuriganaToggle: showsFurigana,
            canGoBack: false,
            hasHighlightedSentencePair: false,
            isHighlightMatchModeOn: false
        )
        let search = TaiyakuBookSearchController(editionKey: resolvedActiveKey, blocks: blocks)
        _bridge = State(initialValue: TaiyakuBookReaderBridge(initialSnapshot: initialSnapshot, search: search))
        _preferences = State(initialValue: initialPreferences)
        _searchController = State(initialValue: search)
    }

    private var usesSidePanel: Bool {
        TaiyakuChromeMetrics.usesPadLayout(
            isRegularWidth: horizontalSizeClass == .regular,
            isRegularHeight: verticalSizeClass == .regular
        )
    }

    private var showAppearanceSheet: Bool {
        get { bridge.showAppearanceSheet }
        nonmutating set { bridge.showAppearanceSheet = newValue }
    }

    private var showSearchPanel: Bool {
        get { bridge.showSearchPanel }
        nonmutating set { bridge.showSearchPanel = newValue }
    }

    /// The panel is open, or a result is still marked on the page.
    private var isSearchInUse: Bool {
        showSearchPanel || searchController.hasActiveHighlight
    }

    private var bottomPill: BookBottomPill? {
        TaiyakuBookPolicy.bottomPill(
            isMenuOpen: bridge.showHUD,
            isPanelOpen: showSearchPanel || showAppearanceSheet,
            showsEndOfVolume: endOfVolume.isVisible,
            isHighlightMatchModeOn: bridge.snapshot.isHighlightMatchModeOn,
            hasSearchMatch: searchController.hasActiveHighlight
        )
    }

    private var showSystemChrome: Bool {
        bridge.showHUD
            // Docked beside the page, the search leaves the status bar to the menu: the bar would stand on the first
            // line of the text.
            || (showSearchPanel && !usesSidePanel)
            // The text settings close with the menu. This shows if they ever do not, and a test reads it.
            || showAppearanceSheet
            || showTOCSheet
            || bridge.activeFootnote != nil
            || bridge.activeFigure != nil
            || bridge.activeExternalURL != nil
    }

    private var activeBlocks: [TaiyakuBookBlock] {
        book.editions[bridge.snapshot.activeEditionKey]?.blocks ?? []
    }

    private var activeTOCEntries: [TaiyakuBookTOCEntry] {
        TaiyakuBookEngine.contents(of: activeBlocks)
    }

    private var activeCharStarts: [Int] {
        TaiyakuBookEngine.characterStarts(of: activeBlocks)
    }

    private var eligibleEditionCount: Int {
        TaiyakuBookPolicy.eligibleEditions(from: editions, in: book).count
    }

    private var unavailableModeMessage: String? {
        TaiyakuBookPolicy.unavailableModeMessage(
            isOffline: isOffline,
            eligibleCount: eligibleEditionCount,
            selectableCount: bridge.snapshot.selectableEditions.count,
            fallbackReason: nil
        )
    }

    private var resolvedCurrentShortLabel: String {
        let explicit = (currentVolumeShortLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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
        let title = volume.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            return title
        }
        return book.title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var themeBackgroundColor: Color {
        let rgb = preferences.theme.backgroundRGB
        return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
    }

    public var body: some View {
        ZStack {
            themeBackgroundColor.ignoresSafeArea()

            HStack(spacing: 0) {
                if usesSidePanel && showSearchPanel && bridge.snapshot.isVertical {
                    dockedSearchPanel(isLeading: true)
                }

                readerStage

                if usesSidePanel && showSearchPanel && !bridge.snapshot.isVertical {
                    dockedSearchPanel(isLeading: false)
                }
            }
            // Whatever opens or closes the panel, it and what goes with it move as the page's cover expects. A panel
            // that only turns into the sheet, or back, gets no cover, and the page is not to be seen at every width
            // on the way.
            .transaction(value: showSearchPanel) { transaction in
                if usesSidePanel {
                    transaction.animation = BookDockedPanel.slide
                }
            }
        }
        .notesPanelHeadroom($panelHeadroom)
        .background {
            keyboardShortcutButtons
        }
        .tint(TaiyakuTheme.accent)
        .modifier(ConditionalBookSystemChrome(enabled: managesStatusBar, isChromeVisible: showSystemChrome))
        .onChange(of: showSystemChrome, initial: true) { _, visible in
            onHUDVisibilityChange?(visible)
        }
        .preferredColorScheme(preferences.theme.isDark ? .dark : .light)
        .onChange(of: preferences) { _, updated in
            onPreferencesChange?(updated)
        }
        .onChange(of: bridge.snapshot.activeEditionKey) { _, newKey in
            searchController.update(
                editionKey: newKey,
                blocks: book.editions[newKey]?.blocks ?? []
            )
            bridge.controller?.forgetSearchStart()
            endOfVolume.disarm()
        }
        .onChange(of: book) { _, newBook in
            let key = bridge.snapshot.activeEditionKey
            searchController.update(
                editionKey: key,
                blocks: newBook.editions[key]?.blocks ?? []
            )
            endOfVolume.disarm()
        }
        .onChange(of: nextVolumeHint) { _, _ in
            endOfVolume.disarm()
        }
        .onChange(of: previousVolumeHint) { _, _ in
            endOfVolume.disarm()
        }
        .onChange(of: bridge.snapshot.pageIndex) { _, _ in
            endOfVolume.disarm()
        }
        .onChange(of: bridge.snapshot.bookProgress) { oldProgress, newProgress in
            if preferences.layoutMode == .scroll {
                switch endOfVolume.bannerState.boundaryDirection {
                case .next where newProgress < oldProgress - 0.02:
                    endOfVolume.disarm()
                case .previous where newProgress > oldProgress + 0.02:
                    endOfVolume.disarm()
                default:
                    break
                }
            }
        }
        .onChange(of: preferences.layoutMode) { _, _ in
            endOfVolume.disarm()
        }
        .onChange(of: searchController.hasActiveHighlight) { wasActive, isActive in
            if wasActive && !isActive {
                bridge.controller?.clearSearchHighlight()
            }
        }
        .onChange(of: showSearchPanel) { wasOpen, isOpen in
            if isOpen {
                endOfVolume.disarm()
            }
            if wasOpen && !isOpen {
                shouldFocusSearchOnOpen = false
                if searchController.isSearching {
                    searchController.cancelInFlightSearch()
                }
                if searchController.hasActiveHighlight && !showAppearanceSheet {
                    withAnimation(.easeOut(duration: 0.14)) {
                        bridge.showHUD = false
                    }
                }
            }
        }
        .onChange(of: isSearchInUse) { _, isInUse in
            if !isInUse {
                bridge.controller?.forgetSearchStart()
            }
        }
        .modifier(BookSearchClosesMenu(
            panelHoldsText: { showSearchPanel && !TaiyakuBookPolicy.isSearchEmpty(searchController.query) },
            closeMenu: { bridge.showHUD = false }
        ))
        .onChange(of: showTOCSheet) { _, isOpen in
            if isOpen {
                endOfVolume.disarm()
            }
        }
        .onChange(of: showAppearanceSheet) { _, isOpen in
            if isOpen {
                endOfVolume.disarm()
            }
        }
        .onChange(of: bridge.activeFootnote) { _, target in
            if target != nil {
                endOfVolume.disarm()
            }
        }
        .onChange(of: bridge.activeFigure) { _, target in
            if target != nil {
                endOfVolume.disarm()
            }
        }
        .onDisappear {
            endOfVolume.disarm()
            searchController.cancelInFlightSearch()
        }
        .sheet(isPresented: Binding(
            get: { !usesSidePanel && showAppearanceSheet },
            set: { newValue in
                if !usesSidePanel {
                    showAppearanceSheet = newValue
                }
            }
        )) {
            TaiyakuBookAppearanceSheet(
                preferences: $preferences,
                effectiveViewMode: bridge.snapshot.effectiveViewMode,
                isActiveJapanese: bridge.snapshot.isActiveJapanese,
                showsFuriganaToggle: bridge.snapshot.showsFuriganaToggle,
                isVerticalActive: bridge.snapshot.isVertical
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        .sheet(isPresented: Binding(
            get: { !usesSidePanel && showSearchPanel },
            set: { newValue in
                if !usesSidePanel {
                    showSearchPanel = newValue
                }
            }
        )) {
            makeSearchPanelView(isDocked: false)
                .tint(TaiyakuTheme.accent)
                .preferredColorScheme(preferences.theme.isDark ? .dark : .light)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showTOCSheet) {
            TaiyakuBookTOCSheet(
                entries: activeTOCEntries,
                currentBlockIndex: bridge.snapshot.blockIndex,
                onSelect: { entry in
                    showTOCSheet = false
                    searchController.clearActiveHit()
                    bridge.controller?.navigateToBlock(
                        entry.blockIndex,
                        charOffset: 0,
                        recordBackStack: true,
                        highlight: false
                    )
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $bridge.activeFootnote) { target in
            TaiyakuBookFootnoteSheet(
                book: book,
                initialEditionKey: target.editionKey,
                initialBlockIndex: target.blockIndex,
                preferences: preferences,
                imageLoader: imageLoader,
                onGoToBlock: { editionKey, blockIndex in
                    bridge.activeFootnote = nil
                    navigateToBookTarget(editionKey: editionKey, blockIndex: blockIndex)
                }
            )
            .tint(TaiyakuTheme.accent)
            .preferredColorScheme(preferences.theme.isDark ? .dark : .light)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $bridge.activeFigure) { target in
            TaiyakuBookFigureSheet(
                editionKey: target.editionKey,
                imageIndex: target.imageIndex,
                imageVersion: book.editions[target.editionKey]?.imageVersion,
                alt: target.alt,
                imageLoader: imageLoader
            )
            .preferredColorScheme(.dark)
        }
        .sheet(item: $bridge.activeExternalURL) { target in
            TaiyakuBookSafariView(url: target.url)
                .ignoresSafeArea()
        }
    }

    private var readerStage: some View {
        let isPadLayout = usesSidePanel
        let bottomFloat = TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: isPadLayout)

        return ZStack {
            TaiyakuBookReaderRepresentable(
                volume: volume,
                book: book,
                editions: editions,
                activeEditionKey: activeEditionKey,
                initialCompanionEditionKey: initialCompanionEditionKey,
                isOffline: isOffline,
                initialLocator: initialLocator,
                preferences: preferences,
                isSystemChromeVisible: showSystemChrome,
                isMenuOpen: bridge.showHUD,
                isSearchOpen: showSearchPanel,
                docksPanels: usesSidePanel,
                reconciledTarget: reconciledTarget,
                positionProbe: positionProbe,
                imageLoader: imageLoader,
                bridge: bridge,
                onProgressChange: onProgressChange,
                onCompanionEditionChange: onCompanionEditionChange,
                onActiveEditionChange: onActiveEditionChange,
                onReachVolumeBoundary: { direction, anchor, interaction in
                    guard !showTOCSheet,
                          bridge.activeFootnote == nil,
                          bridge.activeFigure == nil,
                          bridge.activeExternalURL == nil,
                          !(!usesSidePanel && (showSearchPanel || showAppearanceSheet))
                    else {
                        return
                    }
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
                onFirstContentReady: onFirstContentReady
            )
            .ignoresSafeArea()
            // SwiftUI draws a layer that is leaving under its equals, and the page is opaque: at the
            // same index the menu would be gone at once instead of fading out.
            .zIndex(-1)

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
                .frame(minWidth: 0, maxWidth: .infinity)
                .ignoresSafeArea(edges: .bottom)
                .transition(.opacity)
            }

            // Above the bars and mounted apart from them, so that opening the menu leaves it alone.
            if TaiyakuBookPolicy.showsReadingLine(
                isEnabled: preferences.showsReadingLine,
                isMenuOpen: bridge.showHUD,
                bottomPill: bottomPill,
                showsEndOfVolume: endOfVolume.isVisible
            ) {
                readingLine
                    .transition(.opacity)
            }

            if bottomPill == .searchStepper, let stepperLabel = searchController.stepperLabel {
                VStack {
                    Spacer()
                    BookSearchStepperPill(
                        label: stepperLabel,
                        canGoBack: bridge.snapshot.canGoBack,
                        totalMatches: searchController.hits.count,
                        onBack: {
                            bridge.controller?.navigateBack()
                            searchController.clearActiveHit()
                        },
                        onSearch: {
                            openSearchPanel(focusSearchField: false)
                        },
                        onPrevious: {
                            stepSearchHit(delta: -1)
                        },
                        onNext: {
                            stepSearchHit(delta: 1)
                        },
                        onClear: {
                            withAnimation(.easeOut(duration: 0.14)) {
                                searchController.clearActiveHit()
                                bridge.controller?.clearSearchHighlight()
                            }
                        }
                    )
                    .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
                    .padding(.bottom, bottomFloat)
                }
                .ignoresSafeArea(edges: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            highlightMatchPill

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
                isOverMedia: false,
                isInTopBar: offerIsInTopBar,
                room: $offerRoom
            ) {
                if let notice = bridge.noticeMessage {
                    Text(notice)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .taiyakuGlassSurface(in: Capsule(), role: .regularChrome)
                        .allowsHitTesting(false)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }

            if usesSidePanel && showAppearanceSheet {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    TaiyakuBookAppearanceSheet(
                        preferences: $preferences,
                        effectiveViewMode: bridge.snapshot.effectiveViewMode,
                        isActiveJapanese: bridge.snapshot.isActiveJapanese,
                        showsFuriganaToggle: bridge.snapshot.showsFuriganaToggle,
                        isVerticalActive: bridge.snapshot.isVertical
                    ) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            showAppearanceSheet = false
                        }
                    }
                    .frame(width: 360)
                    .frame(maxHeight: 680)
                    .clipShape(RoundedRectangle(cornerRadius: TaiyakuChromeMetrics.hudCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: TaiyakuChromeMetrics.hudCornerRadius, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.24), radius: 24, x: 0, y: 10)
                    .padding(.trailing, TaiyakuChromeMetrics.horizontalFloatMargin)
                    // The settings are open only while the menu is.
                    .padding(.top, topHUDHeight + 12)
                    .padding(.bottom, 116)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
    }

    // MARK: - Highlight Match Pill

    /// Nil while the pill does not show.
    private var standingHighlightMatchPill: BookHighlightMatchPill? {
        guard bottomPill == .highlightMatch else { return nil }
        return BookHighlightMatchPill(isPadLayout: usesSidePanel) {
            bridge.controller?.endHighlightMatchMode()
        }
    }

    /// In a layer with an animation of its own. The chapter's name makes room at once when the pill comes, so the pill
    /// can slide in. It takes the room back at once when the pill goes, so the pill is not animated then: on its way out
    /// it could stand over the name.
    private var highlightMatchPill: some View {
        ZStack {
            if let pill = standingHighlightMatchPill {
                StandingHighlightMatchPill(
                    pill: pill,
                    title: scrubChapterLabel,
                    readout: preferences.showsReadingLine ? scrubPositionReadout : nil,
                    isRegularWidth: usesSidePanel
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(bottomPill == .highlightMatch ? .easeOut(duration: 0.14) : nil, value: bottomPill)
    }

    // MARK: - Search Panel & Shortcuts

    private func dockedSearchPanel(isLeading: Bool) -> some View {
        HStack(spacing: 0) {
            if !isLeading {
                Rectangle()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: 1)
                    .ignoresSafeArea()
            }

            makeSearchPanelView(isDocked: true)
                .belowPanelHeadroom(panelHeadroom)

            if isLeading {
                Rectangle()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: 1)
                    .ignoresSafeArea()
            }
        }
        .frame(width: BookDockedPanel.width)
        .transition(.move(edge: isLeading ? .leading : .trailing))
    }

    private func makeSearchPanelView(isDocked: Bool) -> TaiyakuBookSearchPanelView {
        TaiyakuBookSearchPanelView(
            controller: searchController,
            tocEntries: activeTOCEntries,
            focusOnAppear: shouldFocusSearchOnOpen,
            focusTrigger: searchFocusTrigger,
            isDocked: isDocked,
            choiceCount: searchChoiceCount,
            canReturnToStart: bridge.snapshot.canReturnToSearchStart,
            onSelectHit: { index in
                selectSearchHit(at: index)
            },
            onSubmitSearch: {
                submitSearch()
            },
            onReturnToStart: {
                returnToSearchStart()
            },
            onClose: {
                closeSearchPanel()
            }
        )
    }

    private var keyboardShortcutButtons: some View {
        Group {
            if isActiveSession {
                Button("Search Book") {
                    openSearchPanel(focusSearchField: true)
                }
                .keyboardShortcut("f", modifiers: .command)

                if !searchController.hits.isEmpty {
                    Button("Next Search Match") {
                        stepSearchHit(delta: 1)
                    }
                    .keyboardShortcut("g", modifiers: .command)

                    Button("Previous Search Match") {
                        stepSearchHit(delta: -1)
                    }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                }
            }
        }
        .frame(width: 0, height: 0)
        .opacity(0.001)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func openSearchPanel(focusSearchField: Bool) {
        shouldFocusSearchOnOpen = focusSearchField
        withAnimation(.easeOut(duration: 0.2)) {
            showAppearanceSheet = false
            showTOCSheet = false
            showSearchPanel = true
        }
        if focusSearchField {
            searchFocusTrigger &+= 1
        }
    }

    private func closeSearchPanel() {
        withAnimation(.easeOut(duration: 0.2)) {
            showSearchPanel = false
            if searchController.hasActiveHighlight {
                bridge.showHUD = false
            }
        }
    }

    private func toggleSearchPanel() {
        if showSearchPanel {
            closeSearchPanel()
        } else {
            openSearchPanel(focusSearchField: true)
        }
    }

    private func returnToSearchStart() {
        bridge.controller?.returnToSearchStart()
        searchController.clearActiveHit()
        closeSearchSheet()
    }

    /// The sheet covers the page that the reader has just been led to. A panel beside the page stays.
    private func closeSearchSheet() {
        guard !usesSidePanel else { return }
        withAnimation(.easeOut(duration: 0.18)) {
            showSearchPanel = false
            bridge.showHUD = false
        }
    }

    private func selectSearchHit(at index: Int) {
        let shouldRecord = !searchController.hasRecordedBackStackForSession
        guard let hit = searchController.selectHit(at: index) else { return }
        showSearchHit(hit, recordBackStack: shouldRecord)
        closeSearchSheet()
    }

    private func showSearchHit(_ hit: TaiyakuBookSearchHit, recordBackStack: Bool) {
        searchChoiceCount &+= 1
        endOfVolume.disarm()
        bridge.controller?.navigateToSearchHit(hit, recordBackStack: recordBackStack)
    }

    private func stepSearchHit(delta: Int) {
        let shouldRecord = !searchController.hasRecordedBackStackForSession
        guard let hit = searchController.step(delta: delta) else { return }
        showSearchHit(hit, recordBackStack: shouldRecord)
    }

    private func submitSearch() {
        searchController.searchImmediately()
        let shouldRecord = !searchController.hasRecordedBackStackForSession
        guard let hit = searchController.step(delta: 1) else { return }
        showSearchHit(hit, recordBackStack: shouldRecord)
        closeSearchSheet()
    }

    private func navigateToBookTarget(editionKey: String, blockIndex: Int) {
        let currentKey = bridge.snapshot.activeEditionKey
        if editionKey == currentKey {
            bridge.controller?.navigateToBlock(
                blockIndex,
                charOffset: 0,
                recordBackStack: true,
                highlight: true
            )
            return
        }
        let mapped = TaiyakuBookEngine.blockSpan(
            in: book,
            from: editionKey,
            to: currentKey,
            blockIndex: blockIndex
        )
        if !mapped.isEmpty {
            bridge.controller?.navigateToBlock(
                mapped.lowerBound,
                charOffset: 0,
                recordBackStack: true,
                highlight: true
            )
            return
        }
        if bridge.snapshot.selectableEditions.contains(where: { $0.key == editionKey }) {
            bridge.controller?.applyReconciledPosition(
                editionKey: editionKey,
                blockIndex: blockIndex,
                bookProgress: nil,
                landAtEnd: false
            )
        }
    }

    // MARK: - Reading Line

    private var readingLine: some View {
        StandingReadingLine(
            title: scrubChapterLabel,
            readout: scrubPositionReadout,
            isRegularWidth: usesSidePanel,
            isMenuOpen: bridge.showHUD,
            theme: preferences.theme,
            pill: standingHighlightMatchPill
        )
    }

    // MARK: - Top HUD & Edition Pair

    private var offerIsInTopBar: Bool {
        bridge.showHUD && !offerRoom.fitsBetweenBars(top: topHUDHeight, bottom: bottomHUDHeight)
    }

    private var editionMenuTitle: String {
        switch bridge.snapshot.effectiveViewMode {
        case .oneEdition:
            return bridge.snapshot.activeEditionLabel
        case .compare:
            return "Compare"
        case .interlinear:
            return "Interlinear"
        }
    }

    private var editionMenuSymbol: String {
        switch bridge.snapshot.effectiveViewMode {
        case .oneEdition:
            return "books.vertical"
        case .compare:
            return "rectangle.split.2x1"
        case .interlinear:
            return "text.line.first.and.arrowtriangle.forward"
        }
    }

    private var topHUD: some View {
        let isCompact = horizontalSizeClass == .compact
        let controlSpacing: CGFloat = isCompact ? 6 : 10
        let buttonDiameter: CGFloat = isCompact ? 36 : 40
        let iconFontSize: CGFloat = isCompact ? 14 : 15

        return TaiyakuGlassGroup(spacing: controlSpacing) {
            ReaderTopBar(
                spacing: controlSpacing,
                openRoom: offerIsInTopBar && serverPositionOffer != nil ? nil : (isCompact ? 4 : 8)
            ) {
                Button {
                    if let onDismiss {
                        onDismiss()
                    } else {
                        dismiss()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: isCompact ? 15 : 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: buttonDiameter, height: buttonDiameter)
                        .contentShape(Circle())
                }
                .taiyakuGlassSurface(in: Circle(), role: .regularChrome, interactive: true)
                .accessibilityLabel("Close Reader")

                if let serverPositionOffer, offerIsInTopBar {
                    titleCapsule
                        .replaced(by: serverPositionOffer, isOverMedia: false)
                } else {
                    titleCapsule
                }
            } centre: {
                if bridge.snapshot.effectiveViewMode == .compare {
                    editionPairPill
                }
            } trailing: {
                if bridge.snapshot.canGoBack {
                    Button {
                        bridge.controller?.navigateBack()
                        searchController.clearActiveHit()
                    } label: {
                        if isCompact {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: iconFontSize, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: buttonDiameter, height: buttonDiameter)
                                .contentShape(Circle())
                        } else {
                            Label("Back", systemImage: "arrow.uturn.backward")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .contentShape(Capsule())
                        }
                    }
                    .taiyakuGlassSurface(
                        in: Capsule(),
                        role: .regularChrome,
                        interactive: true,
                        tint: TaiyakuTheme.accent
                    )
                    .accessibilityLabel("Return to Previous Location")
                }

                editionMenu(isCompact: isCompact, buttonDiameter: buttonDiameter, iconFontSize: iconFontSize)

                Button {
                    toggleSearchPanel()
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: iconFontSize, weight: .semibold))
                        .foregroundStyle(isSearchInUse ? .white : .primary)
                        .frame(width: buttonDiameter, height: buttonDiameter)
                        .contentShape(Circle())
                }
                .taiyakuGlassSurface(
                    in: Circle(),
                    role: .regularChrome,
                    interactive: true,
                    tint: isSearchInUse ? TaiyakuTheme.accent : nil
                )
                .accessibilityLabel("Search Book")

                Button {
                    showTOCSheet = true
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: iconFontSize, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: buttonDiameter, height: buttonDiameter)
                        .contentShape(Circle())
                }
                .taiyakuGlassSurface(in: Circle(), role: .regularChrome, interactive: true)
                .accessibilityLabel("Table of Contents")

                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        let willShow = !showAppearanceSheet
                        if willShow {
                            showSearchPanel = false
                        }
                        showAppearanceSheet = willShow
                    }
                } label: {
                    Text("Aa")
                        .font(.system(size: isCompact ? 15 : 16, weight: .semibold, design: .serif))
                        .foregroundStyle(showAppearanceSheet ? .white : .primary)
                        .frame(width: buttonDiameter, height: buttonDiameter)
                        .contentShape(Circle())
                }
                .taiyakuGlassSurface(
                    in: Circle(),
                    role: .regularChrome,
                    interactive: true,
                    tint: showAppearanceSheet ? TaiyakuTheme.accent : nil
                )
                .accessibilityLabel("Appearance Settings")
            }
        }
        .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
        .padding(.top, 8)
    }

    private func editionMenu(
        isCompact: Bool,
        buttonDiameter: CGFloat,
        iconFontSize: CGFloat
    ) -> some View {
        let selectable = bridge.snapshot.selectableEditions
        let effectiveMode = bridge.snapshot.effectiveViewMode
        let canCompare = selectable.count >= 2
        let isRestricted = unavailableModeMessage

        return Menu {
            Section("View Mode") {
                ForEach(BookEditionViewMode.allCases) { mode in
                    Button {
                        preferences.editionViewMode = mode
                        bridge.controller?.setEditionViewMode(mode)
                    } label: {
                        if effectiveMode == mode {
                            Label(mode.displayName, systemImage: "checkmark")
                        } else {
                            Text(mode.displayName)
                        }
                    }
                    .disabled(mode != .oneEdition && !canCompare)
                }

                if let isRestricted {
                    Text(isRestricted)
                        .font(.caption)
                }
            }

            if effectiveMode == .interlinear {
                Section {
                    Toggle(
                        "Hide translation",
                        isOn: Binding(
                            get: { bridge.snapshot.hideInterlinearTranslation },
                            set: { hidden in
                                preferences.hideInterlinearTranslation = hidden
                                bridge.controller?.setHideInterlinearTranslation(hidden)
                            }
                        )
                    )
                }
            }

            if effectiveMode != .oneEdition && bridge.snapshot.companionEditionKey != nil {
                Section {
                    Button {
                        bridge.controller?.swapEditions()
                    } label: {
                        Label("Swap Editions", systemImage: "arrow.left.arrow.right")
                    }
                }
            }

            if !selectable.isEmpty {
                Section("Active Edition") {
                    ForEach(selectable) { edition in
                        Button {
                            bridge.controller?.selectActiveEdition(edition.key)
                        } label: {
                            if edition.key == bridge.snapshot.activeEditionKey {
                                Label(edition.label, systemImage: "checkmark")
                            } else {
                                Text(edition.label)
                            }
                        }
                    }
                }
            }

            if canCompare {
                Section("Companion Edition") {
                    ForEach(selectable) { edition in
                        if edition.key != bridge.snapshot.activeEditionKey {
                            Button {
                                pickCompanion(edition.key, from: effectiveMode)
                            } label: {
                                if effectiveMode != .oneEdition && edition.key == bridge.snapshot.companionEditionKey {
                                    Label(edition.label, systemImage: "checkmark")
                                } else {
                                    Text(edition.label)
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            if isCompact {
                Image(systemName: editionMenuSymbol)
                    .font(.system(size: iconFontSize, weight: .semibold))
                    .foregroundStyle(effectiveMode == .oneEdition ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.white))
                    .frame(width: buttonDiameter, height: buttonDiameter)
                    .contentShape(Circle())
            } else {
                Label(editionMenuTitle, systemImage: editionMenuSymbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(effectiveMode == .oneEdition ? AnyShapeStyle(.primary) : AnyShapeStyle(Color.white))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .contentShape(Capsule())
            }
        }
        .taiyakuGlassSurface(
            in: Capsule(),
            role: .regularChrome,
            interactive: true,
            tint: effectiveMode == .oneEdition ? nil : TaiyakuTheme.accent
        )
        .accessibilityLabel("Editions and View Mode")
    }

    private func pickCompanion(_ editionKey: String, from current: BookEditionViewMode) {
        bridge.controller?.selectCompanionEdition(editionKey)
        let mode = TaiyakuBookPolicy.viewModeAfterPickingCompanion(
            current: current,
            paired: preferences.pairedViewMode
        )
        guard mode != current else { return }
        preferences.editionViewMode = mode
        bridge.controller?.setEditionViewMode(mode)
    }

    private var editionPairPill: some View {
        let selectable = bridge.snapshot.selectableEditions
        let activeKey = bridge.snapshot.activeEditionKey
        let companionKey = bridge.snapshot.companionEditionKey

        return EditionPairPill(
            leadingTitle: bridge.snapshot.activeEditionLabel,
            trailingTitle: bridge.snapshot.companionEditionLabel ?? "Companion",
            leadingLabel: "Primary Column Edition",
            trailingLabel: "Companion Column Edition",
            role: .regularChrome,
            canSwap: companionKey != nil,
            onSwap: { bridge.controller?.swapEditions() },
            leadingMenu: {
                ForEach(selectable) { edition in
                    Button {
                        bridge.controller?.selectActiveEdition(edition.key)
                    } label: {
                        if edition.key == activeKey {
                            Label(edition.label, systemImage: "checkmark")
                        } else {
                            Text(edition.label)
                        }
                    }
                }
            },
            trailingMenu: {
                ForEach(selectable) { edition in
                    if edition.key != activeKey {
                        Button {
                            bridge.controller?.selectCompanionEdition(edition.key)
                        } label: {
                            if edition.key == companionKey {
                                Label(edition.label, systemImage: "checkmark")
                            } else {
                                Text(edition.label)
                            }
                        }
                    }
                }
            }
        )
    }

    private var titleCapsule: some View {
        ReaderTitleCapsule(
            title: bridge.snapshot.bookTitle,
            chapterTitle: bridge.snapshot.chapterTitle,
            keepsChapterRoom: hasChapters,
            isCompact: horizontalSizeClass == .compact
        )
    }

    // MARK: - Bottom HUD Bar

    private var bottomHUD: some View {
        let isPadLayout = usesSidePanel
        let entries = activeTOCEntries
        let currentEntryIndex = TaiyakuBookEngine.entryIndex(in: entries, at: bridge.snapshot.blockIndex)

        return ReaderBottomBar(
            title: scrubChapterLabel,
            readout: scrubPositionReadout,
            isRegularWidth: isPadLayout
        ) {
            HStack(spacing: 10) {
                ReaderChapterButton(direction: .previous, isEnabled: bridge.snapshot.blockIndex > 0) {
                    searchController.clearActiveHit()
                    let targetBlock: Int
                    if let currentEntryIndex, currentEntryIndex > 0 {
                        targetBlock = entries[currentEntryIndex - 1].blockIndex
                    } else {
                        targetBlock = 0
                    }
                    bridge.controller?.navigateToBlock(
                        targetBlock,
                        charOffset: 0,
                        recordBackStack: false,
                        highlight: false
                    )
                }

                Slider(
                    value: Binding(
                        get: { bridge.scrubProgress },
                        set: { newValue in
                            bridge.scrubProgress = newValue
                            if bridge.isScrubbing {
                                bridge.controller?.previewScrubToBookProgress(newValue)
                            } else {
                                endOfVolume.disarm()
                                searchController.clearActiveHit()
                                bridge.controller?.scrubToBookProgress(newValue)
                            }
                        }
                    ),
                    in: 0.0...1.0,
                    onEditingChanged: { editing in
                        if editing {
                            endOfVolume.disarm()
                            bridge.beginScrubbing()
                            bridge.controller?.beginScrubbing(at: bridge.scrubBegan)
                            searchController.clearActiveHit()
                        } else {
                            let committed = bridge.scrubProgress
                            let began = bridge.scrubBegan > 0 ? bridge.scrubBegan : nil
                            endOfVolume.disarm()
                            bridge.commitScrubbing(to: committed)
                            searchController.clearActiveHit()
                            bridge.controller?.scrubToBookProgress(committed, began: began)
                        }
                    }
                )
                .tint(TaiyakuTheme.accent)
                .accessibilityLabel("Book Progress")
                .takesTaps()

                ReaderChapterButton(direction: .next, isEnabled: bridge.snapshot.blockIndex < max(0, bridge.snapshot.blockCount - 1)) {
                    searchController.clearActiveHit()
                    let targetBlock: Int
                    if let currentEntryIndex, currentEntryIndex + 1 < entries.count {
                        targetBlock = entries[currentEntryIndex + 1].blockIndex
                    } else if currentEntryIndex == nil, let first = entries.first, first.blockIndex > bridge.snapshot.blockIndex {
                        targetBlock = first.blockIndex
                    } else {
                        targetBlock = max(0, bridge.snapshot.blockCount - 1)
                    }
                    bridge.controller?.navigateToBlock(
                        targetBlock,
                        charOffset: 0,
                        recordBackStack: false,
                        highlight: false
                    )
                }
            }
            .foregroundStyle(.primary)
            .environment(\.layoutDirection, bridge.snapshot.isRTL ? .rightToLeft : .leftToRight)
        }
    }

    private var displayedHUDProgress: Double {
        BookProgressDisplayResolver.displayedBookProgress(
            isScrubbing: bridge.isScrubbing,
            liveScrubProgress: bridge.scrubProgress,
            pendingCommitProgress: bridge.pendingScrubCommitProgress,
            snapshotBookProgress: bridge.snapshot.bookProgress
        )
    }

    private var isScrubbingOrPendingCommit: Bool {
        bridge.isScrubbing || bridge.pendingScrubCommitProgress != nil
    }

    private var scrubChapterLabel: String {
        if isScrubbingOrPendingCommit {
            let entries = activeTOCEntries
            let block = TaiyakuBookEngine.blockIndex(starts: activeCharStarts, progress: displayedHUDProgress)
            if let entryIndex = TaiyakuBookEngine.entryIndex(in: entries, at: block) {
                return entries[entryIndex].title
            }
            return bridge.snapshot.bookTitle
        }
        return bridge.snapshot.chapterTitle ?? bridge.snapshot.bookTitle
    }

    private var scrubPositionReadout: String {
        let clamped = displayedHUDProgress.isFinite ? min(max(displayedHUDProgress, 0.0), 1.0) : 0.0
        let pct = Int((clamped * 100.0).rounded())
        if preferences.layoutMode == .paged && !isScrubbingOrPendingCommit && bridge.snapshot.pageCount > 1 {
            return "\(bridge.snapshot.pageIndex + 1) / \(bridge.snapshot.pageCount)  •  \(pct)%"
        }
        return "\(pct)%"
    }
}

// MARK: - Search Panel

@MainActor
struct TaiyakuBookSearchPanelView: View {
    let controller: TaiyakuBookSearchController
    let tocEntries: [TaiyakuBookTOCEntry]
    let focusOnAppear: Bool
    let focusTrigger: Int
    let isDocked: Bool
    /// Goes up with every result chosen, also with the one that is current already.
    let choiceCount: Int
    let canReturnToStart: Bool
    let onSelectHit: (Int) -> Void
    let onSubmitSearch: () -> Void
    let onReturnToStart: () -> Void
    let onClose: () -> Void

    @FocusState private var isSearchFieldFocused: Bool
    @State private var scroll = SearchListScroll()

    private struct HitSection: Identifiable {
        let id: String
        let title: String
        var items: [(index: Int, hit: TaiyakuBookSearchHit)]
    }

    private var sections: [HitSection] {
        var grouped: [HitSection] = []
        var sectionIndexByID: [String: Int] = [:]

        for (index, hit) in controller.hits.enumerated() {
            let entryIdx = TaiyakuBookEngine.entryIndex(in: tocEntries, at: hit.blockIndex)
            let id = entryIdx.map { "chapter-\($0)" } ?? "preamble"
            let title = entryIdx.map { tocEntries[$0].title } ?? "Beginning"

            if let existing = sectionIndexByID[id] {
                grouped[existing].items.append((index: index, hit: hit))
            } else {
                sectionIndexByID[id] = grouped.count
                grouped.append(HitSection(id: id, title: title, items: [(index: index, hit: hit)]))
            }
        }
        return grouped
    }

    var body: some View {
        let activeHitID = controller.activeHit?.id
        VStack(spacing: 0) {
            searchHeader
            Divider()
            Group {
                if !controller.hits.isEmpty {
                    resultsList(activeHitID: activeHitID)
                } else {
                    emptyStateView
                }
            }
            .searchWayBack(
                isOffered: canReturnToStart,
                scroll: scroll,
                hasResults: !controller.hits.isEmpty,
                choiceCount: choiceCount,
                action: onReturnToStart
            )
        }
        .background(TaiyakuTheme.surfaceGrouped)
        .onAppear {
            if focusOnAppear || controller.hits.isEmpty || controller.query.isEmpty {
                isSearchFieldFocused = true
            }
        }
        .onChange(of: focusTrigger) { _, _ in
            isSearchFieldFocused = true
        }
    }

    private var searchHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)

                    TextField(
                        "Search this book",
                        text: Binding(
                            get: { controller.query },
                            set: { newValue in
                                guard newValue != controller.query else { return }
                                controller.setQuery(newValue)
                            }
                        )
                    )
                    .accessibilityLabel("Search this book")
                    .focused($isSearchFieldFocused)
                    .submitLabel(.search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .onSubmit {
                        onSubmitSearch()
                    }
                    .steadyTextFieldHeight()

                    if !controller.query.isEmpty {
                        Button {
                            controller.clear()
                            isSearchFieldFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear Search")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    TaiyakuTheme.surfaceSecondary,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )

                Button("Done") {
                    onClose()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(TaiyakuTheme.accent)
                .accessibilityLabel("Close Search")
            }

            HStack(spacing: 6) {
                if controller.isSearching {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(controller.statusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, isDocked ? 12 : 18)
        .padding(.bottom, 10)
    }

    private func resultsList(activeHitID: String?) -> some View {
        ScrollViewReader { scrollProxy in
            List {
                ForEach(sections) { section in
                    Section {
                        ForEach(section.items, id: \.hit.id) { item in
                            hitRow(item.hit, index: item.index, isActive: item.hit.id == activeHitID)
                                .id(item.hit.id)
                                .tellsScroll(scroll)
                        }
                    } header: {
                        HStack(spacing: 8) {
                            Text(section.title)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(section.items.count)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .font(.caption.weight(.semibold))
                        .textCase(nil)
                    }
                }

                if controller.hits.count >= TaiyakuBookSearchController.defaultMaxHits {
                    Section {
                        Text("Showing first \(controller.hits.count) matches. Refine your query to narrow results.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                if let activeHitID {
                    scrollProxy.scrollTo(activeHitID, anchor: .center)
                }
            }
            .onChange(of: activeHitID) { _, newID in
                if let newID {
                    withAnimation(.easeOut(duration: 0.15)) {
                        scrollProxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
    }

    private func hitRow(_ hit: TaiyakuBookSearchHit, index: Int, isActive: Bool) -> some View {
        Button {
            onSelectHit(index)
        } label: {
            Text(highlightedExcerpt(for: hit, isActive: isActive))
                .font(.subheadline)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(
            isActive
                ? TaiyakuTheme.accent.opacity(0.10)
                : TaiyakuTheme.surfaceSecondary
        )
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private func highlightedExcerpt(for hit: TaiyakuBookSearchHit, isActive: Bool) -> AttributedString {
        let excerpt = hit.excerpt
        let utf16 = excerpt.utf16
        let lowerOffset = max(0, min(hit.matchRangeInExcerpt.lowerBound, utf16.count))
        let upperOffset = max(lowerOffset, min(hit.matchRangeInExcerpt.upperBound, utf16.count))
        guard let startIndex = utf16.index(utf16.startIndex, offsetBy: lowerOffset, limitedBy: utf16.endIndex),
              let endIndex = utf16.index(utf16.startIndex, offsetBy: upperOffset, limitedBy: utf16.endIndex)
        else {
            return AttributedString(excerpt)
        }

        var combined = AttributedString()
        if lowerOffset > 0 {
            var prefix = AttributedString(String(excerpt[..<startIndex]))
            prefix.foregroundColor = .secondary
            combined.append(prefix)
        }
        var match = AttributedString(String(excerpt[startIndex..<endIndex]))
        match.font = .subheadline.weight(.bold)
        match.foregroundColor = TaiyakuTheme.accent
        match.backgroundColor = TaiyakuTheme.accent.opacity(isActive ? 0.22 : 0.14)
        combined.append(match)
        if upperOffset < utf16.count {
            var suffix = AttributedString(String(excerpt[endIndex...]))
            suffix.foregroundColor = .secondary
            combined.append(suffix)
        }
        return combined
    }

    private var emptyStateView: some View {
        let symbolName: String = if controller.isSearching {
            "doc.text.magnifyingglass"
        } else if !controller.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !controller.isQueryTooShort {
            "text.magnifyingglass"
        } else {
            "magnifyingglass"
        }
        return VStack(spacing: 10) {
            Spacer(minLength: 24)
            Image(systemName: symbolName)
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.secondary)
            Text(controller.statusText)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Spacer(minLength: 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TaiyakuTheme.surfaceGrouped)
    }
}

// MARK: - Appearance Sheet (`Aa`)

@MainActor
private struct TaiyakuBookAppearanceSheet: View {
    @Binding var preferences: BookReaderPreferences
    let effectiveViewMode: BookEditionViewMode
    let isActiveJapanese: Bool
    let showsFuriganaToggle: Bool
    let isVerticalActive: Bool
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private let themeColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    private var showsWritingDirection: Bool {
        effectiveViewMode == .oneEdition && isActiveJapanese
    }

    private var twoColumnReason: String? {
        TaiyakuBookPolicy.twoColumnDisabledReason(mode: effectiveViewMode)
    }

    private var twoColumnDisabled: Bool {
        !TaiyakuBookPolicy.allowsTwoColumnOnWideScreens(
            mode: effectiveViewMode,
            layoutMode: preferences.layoutMode
        )
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Theme & Background") {
                    LazyVGrid(columns: themeColumns, spacing: 10) {
                        ForEach(mainActor: BookTheme.allCases) { theme in
                            themeSwatch(theme)
                        }
                    }
                    .padding(.vertical, 6)
                }

                Section("Typography") {
                    NavigationLink {
                        BookFontPickerView(selectedFont: $preferences.fontFamily, onClose: onClose)
                    } label: {
                        HStack {
                            Text("Font")
                            Spacer()
                            Text(preferences.fontFamily.displayName)
                                .font(previewFont(for: preferences.fontFamily, size: 15))
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(spacing: 8) {
                        HStack {
                            Button {
                                preferences.fontSize = max(
                                    BookReaderPreferences.fontSizeRange.lowerBound,
                                    preferences.fontSize - 1
                                )
                            } label: {
                                Text("A−")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(width: 44, height: 32)
                                    .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .disabled(preferences.fontSize <= BookReaderPreferences.fontSizeRange.lowerBound)

                            Slider(
                                value: $preferences.fontSize,
                                in: BookReaderPreferences.fontSizeRange,
                                step: 1
                            )

                            Button {
                                preferences.fontSize = min(
                                    BookReaderPreferences.fontSizeRange.upperBound,
                                    preferences.fontSize + 1
                                )
                            } label: {
                                Text("A+")
                                    .font(.headline.weight(.semibold))
                                    .frame(width: 44, height: 32)
                                    .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .disabled(preferences.fontSize >= BookReaderPreferences.fontSizeRange.upperBound)
                        }

                        HStack {
                            Text("Size")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            let safeFontSize = preferences.fontSize.isFinite
                                ? min(max(preferences.fontSize, BookReaderPreferences.fontSizeRange.lowerBound), BookReaderPreferences.fontSizeRange.upperBound)
                                : 18.0
                            Text("\(Int(safeFontSize.rounded())) pt")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    VStack(spacing: 6) {
                        HStack {
                            Text("Line Spacing")
                            Spacer()
                            Text(String(format: "%.2f×", preferences.lineSpacing))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: $preferences.lineSpacing,
                            in: BookReaderPreferences.lineSpacingRange,
                            step: 0.05
                        )
                    }
                    .padding(.vertical, 2)

                    Picker("Alignment", selection: $preferences.textAlignment) {
                        ForEach(BookTextAlignment.allCases) { alignment in
                            Text(alignment.displayName).tag(alignment)
                        }
                    }
                    .pickerStyle(.segmented)

                    VStack(spacing: 6) {
                        HStack {
                            Text("Margins")
                            Spacer()
                            Text(preferences.marginSize.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Slider(
                            value: Binding(
                                get: {
                                    Double(BookMarginSize.allCases.firstIndex(of: preferences.marginSize) ?? 1)
                                },
                                set: { newValue in
                                    let presets = BookMarginSize.allCases
                                    let idx = min(max(Int(newValue.rounded()), 0), presets.count - 1)
                                    preferences.marginSize = presets[idx]
                                }
                            ),
                            in: 0...Double(max(0, BookMarginSize.allCases.count - 1)),
                            step: 1
                        )
                    }
                    .padding(.vertical, 2)

                    if showsFuriganaToggle {
                        Toggle("Show Furigana", isOn: $preferences.showFurigana)
                    }
                }

                Section {
                    Picker("Layout", selection: $preferences.layoutMode) {
                        ForEach(BookLayoutMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if showsWritingDirection {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Writing Direction")
                            Picker("Writing Direction", selection: $preferences.writingDirection) {
                                ForEach(BookWritingDirection.allCases) { direction in
                                    Text(direction.displayName).tag(direction)
                                }
                            }
                            .pickerStyle(.segmented)
                        }
                        .padding(.vertical, 2)
                    }

                    Picker("Page Transition", selection: $preferences.pageTransition) {
                        ForEach(BookPageTransition.allCases) { transition in
                            Text(transition.displayName).tag(transition)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(preferences.layoutMode == .scroll)

                    Toggle("Two Columns on Wide Screens", isOn: $preferences.twoColumnOnWideScreens)
                        .disabled(twoColumnDisabled)

                    Toggle("Show Chapter and Progress", isOn: $preferences.showsReadingLine)
                } header: {
                    Text("Page Turns & Layout")
                } footer: {
                    layoutFooter
                }

                Section {
                    Button("Reset Appearance to Defaults", role: .destructive) {
                        preferences = TaiyakuBookPolicy.preferencesAfterReset(preferences)
                    }
                }
            }
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        if let onClose {
                            onClose()
                        } else {
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    @ViewBuilder
    private var layoutFooter: some View {
        let directionHint: String? = (showsWritingDirection && preferences.writingDirection == .auto)
            ? (isVerticalActive
                ? "Auto uses Vertical layout for this Japanese book."
                : "Auto uses Horizontal layout based on this book’s layout metadata.")
            : nil
        let combined = [twoColumnReason, directionHint].compactMap { $0 }
        if !combined.isEmpty {
            Text(combined.joined(separator: "\n"))
        }
    }

    private func themeSwatch(_ theme: BookTheme) -> some View {
        let isSelected = preferences.theme == theme
        let bgRGB = theme.backgroundRGB
        let textRGB = theme.textRGB
        return Button {
            preferences.theme = theme
        } label: {
            VStack(spacing: 4) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(red: bgRGB.r, green: bgRGB.g, blue: bgRGB.b))
                        .frame(height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    isSelected ? TaiyakuTheme.accent : Color.secondary.opacity(0.32),
                                    lineWidth: isSelected ? 2.5 : 1
                                )
                        )

                    Text("Aa")
                        .font(.system(size: 16, weight: .medium, design: .serif))
                        .foregroundStyle(Color(red: textRGB.r, green: textRGB.g, blue: textRGB.b))
                }

                Text(theme.displayName)
                    .font(.caption2.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? TaiyakuTheme.accent : .secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(theme.displayName) theme")
    }
}

// MARK: - Table of Contents Sheet

@MainActor
private struct TaiyakuBookTOCSheet: View {
    let entries: [TaiyakuBookTOCEntry]
    let currentBlockIndex: Int
    let onSelect: (TaiyakuBookTOCEntry) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let activeEntryIndex = TaiyakuBookEngine.entryIndex(in: entries, at: currentBlockIndex)
        NavigationStack {
            Group {
                if entries.isEmpty {
                    ContentUnavailableView(
                        "No Table of Contents",
                        systemImage: "list.bullet",
                        description: Text("This edition does not include chapter headings.")
                    )
                } else {
                    List(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        let isCurrent = index == activeEntryIndex
                        Button {
                            onSelect(entry)
                        } label: {
                            HStack(spacing: 8) {
                                Text(entry.title)
                                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                    .foregroundStyle(isCurrent ? TaiyakuTheme.accent : .primary)
                                    .lineLimit(2)
                                Spacer(minLength: 8)
                                if isCurrent {
                                    Image(systemName: "bookmark.fill")
                                        .font(.caption)
                                        .foregroundStyle(TaiyakuTheme.accent)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Footnote Popup Sheet

@MainActor
private struct TaiyakuBookFootnoteSheet: View {
    let book: TaiyakuBookDocument
    let initialEditionKey: String
    let initialBlockIndex: Int
    let preferences: BookReaderPreferences
    let imageLoader: TaiyakuBookImageLoader
    let onGoToBlock: (_ editionKey: String, _ blockIndex: Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var currentEditionKey: String
    @State private var currentBlockIndex: Int
    @State private var history: [(editionKey: String, blockIndex: Int)] = []
    @State private var activeExternalURL: TaiyakuBookExternalURLTarget?

    init(
        book: TaiyakuBookDocument,
        initialEditionKey: String,
        initialBlockIndex: Int,
        preferences: BookReaderPreferences,
        imageLoader: @escaping TaiyakuBookImageLoader,
        onGoToBlock: @escaping (_ editionKey: String, _ blockIndex: Int) -> Void
    ) {
        self.book = book
        self.initialEditionKey = initialEditionKey
        self.initialBlockIndex = initialBlockIndex
        self.preferences = preferences
        self.imageLoader = imageLoader
        self.onGoToBlock = onGoToBlock
        _currentEditionKey = State(initialValue: initialEditionKey)
        _currentBlockIndex = State(initialValue: initialBlockIndex)
    }

    private var currentEdition: TaiyakuBookEdition? {
        book.editions[currentEditionKey]
    }

    private var currentBlock: TaiyakuBookBlock? {
        guard let edition = currentEdition,
              edition.blocks.indices.contains(currentBlockIndex)
        else {
            return nil
        }
        return edition.blocks[currentBlockIndex]
    }

    private var firstSentenceIndex: Int {
        guard let edition = currentEdition else { return 0 }
        let starts = TaiyakuBookEngine.sentenceStarts(in: edition.blocks)
        guard starts.indices.contains(currentBlockIndex) else { return 0 }
        return starts[currentBlockIndex]
    }

    private var themeBackgroundColor: Color {
        let rgb = preferences.theme.backgroundRGB
        return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let block = currentBlock, let edition = currentEdition {
                    TaiyakuBookFootnoteWebView(
                        block: block,
                        editionKey: currentEditionKey,
                        language: edition.language,
                        blockIndex: currentBlockIndex,
                        firstSentenceIndex: firstSentenceIndex,
                        imageVersions: imageVersionsMap,
                        preferences: preferences,
                        imageLoader: imageLoader,
                        onInternalLink: { targetEdition, targetBlock, isNote in
                            if isNote,
                               let nextEdition = book.editions[targetEdition],
                               nextEdition.blocks.indices.contains(targetBlock)
                            {
                                history.append((editionKey: currentEditionKey, blockIndex: currentBlockIndex))
                                currentEditionKey = targetEdition
                                currentBlockIndex = targetBlock
                            } else {
                                onGoToBlock(targetEdition, targetBlock)
                            }
                        },
                        onExternalLink: { url in
                            guard TaiyakuBookTapRouter.isSafeExternalURL(url) else { return }
                            activeExternalURL = TaiyakuBookExternalURLTarget(url: url)
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        "Note Unavailable",
                        systemImage: "note.text",
                        description: Text("This note could not be found in the current edition.")
                    )
                }

                Divider()

                HStack {
                    Button {
                        onGoToBlock(currentEditionKey, currentBlockIndex)
                    } label: {
                        Label("Go to note", systemImage: "arrow.right.circle")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TaiyakuTheme.accent)
                    .disabled(currentBlock == nil)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(themeBackgroundColor)
            }
            .background(themeBackgroundColor)
            .navigationTitle("Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !history.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            guard let previous = history.popLast() else { return }
                            currentEditionKey = previous.editionKey
                            currentBlockIndex = previous.blockIndex
                        } label: {
                            Label("Back", systemImage: "chevron.backward")
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .sheet(item: $activeExternalURL) { target in
                TaiyakuBookSafariView(url: target.url)
                    .ignoresSafeArea()
            }
        }
    }

    private var imageVersionsMap: [String: String] {
        var versions: [String: String] = [:]
        for (key, edition) in book.editions {
            if let version = edition.imageVersion {
                versions[key] = version
            }
        }
        return versions
    }
}

private struct TaiyakuBookFootnoteWebView: UIViewRepresentable {
    private static let messageName = "taiyakuBookFootnote"
    private static let bridgeWorld = WKContentWorld.world(name: "taiyaku-book-footnote")

    private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
        weak var target: Coordinator?

        init(target: Coordinator) {
            self.target = target
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            target?.userContentController(userContentController, didReceive: message)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let schemeHandler: TaiyakuBookURLSchemeHandler
        var currentDocumentURL: URL?
        var lastSignature: String?
        var hasNetworkBlock = false
        var networkBlockTask: Task<Void, Never>?
        var onInternalLink: (String, Int, Bool) -> Void
        var onExternalLink: (URL) -> Void

        init(
            imageLoader: @escaping TaiyakuBookImageLoader,
            onInternalLink: @escaping (String, Int, Bool) -> Void,
            onExternalLink: @escaping (URL) -> Void
        ) {
            self.schemeHandler = TaiyakuBookURLSchemeHandler(imageLoader: imageLoader)
            self.onInternalLink = onInternalLink
            self.onExternalLink = onExternalLink
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard let body = message.body as? [String: Any],
                  let type = body["type"] as? String
            else {
                return
            }
            switch type {
            case "internal":
                guard let edition = body["edition"] as? String,
                      !edition.isEmpty,
                      let blockNum = (body["block"] as? NSNumber)?.intValue,
                      blockNum >= 0
                else {
                    return
                }
                let isNote = (body["isNote"] as? Bool) ?? false
                onInternalLink(edition, blockNum, isNote)
            case "external":
                guard let rawURL = body["url"] as? String,
                      let url = URL(string: rawURL),
                      TaiyakuBookTapRouter.isSafeExternalURL(url)
                else {
                    return
                }
                onExternalLink(url)
            default:
                break
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if navigationAction.navigationType == .linkActivated {
                if TaiyakuBookTapRouter.isSafeExternalURL(url) {
                    onExternalLink(url)
                }
                decisionHandler(.cancel)
                return
            }
            guard navigationAction.targetFrame?.isMainFrame ?? true,
                  let expected = currentDocumentURL,
                  url == expected
            else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    let block: TaiyakuBookBlock
    let editionKey: String
    let language: String?
    let blockIndex: Int
    let firstSentenceIndex: Int
    let imageVersions: [String: String]
    let preferences: BookReaderPreferences
    let imageLoader: TaiyakuBookImageLoader
    let onInternalLink: (String, Int, Bool) -> Void
    let onExternalLink: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            imageLoader: imageLoader,
            onInternalLink: onInternalLink,
            onExternalLink: onExternalLink
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let contentController = WKUserContentController()
        contentController.add(
            WeakScriptMessageProxy(target: context.coordinator),
            contentWorld: Self.bridgeWorld,
            name: Self.messageName
        )
        contentController.addUserScript(
            WKUserScript(
                source: Self.linkScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: Self.bridgeWorld
            )
        )

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController = contentController
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(
            context.coordinator.schemeHandler,
            forURLScheme: TaiyakuBookHTMLGenerator.scheme
        )

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear

        context.coordinator.networkBlockTask = Task { @MainActor [weak webView, weak coordinator = context.coordinator] in
            let ruleList = await BookWebView.networkBlock()
            guard let webView, let coordinator, !coordinator.hasNetworkBlock, let ruleList else { return }
            webView.configuration.userContentController.add(ruleList)
            coordinator.hasNetworkBlock = true
        }
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onInternalLink = onInternalLink
        context.coordinator.onExternalLink = onExternalLink

        let imageVersion = imageVersions[editionKey] ?? ""
        let signature = "\(editionKey):\(blockIndex):\(imageVersion):\(preferences.theme.rawValue):\(preferences.fontFamily.rawValue):\(preferences.fontSize):\(preferences.lineSpacing):\(preferences.showFurigana)"
        guard context.coordinator.lastSignature != signature else { return }
        context.coordinator.lastSignature = signature

        let host = context.coordinator.schemeHandler.rotateHost()
        let html = Self.makeHTML(
            block: block,
            editionKey: editionKey,
            language: language,
            blockIndex: blockIndex,
            firstSentenceIndex: firstSentenceIndex,
            schemeHost: host,
            preferences: preferences
        )
        context.coordinator.schemeHandler.setDocument(
            html: html,
            imageVersions: imageVersions,
            host: host
        )
        let url = TaiyakuBookRoute.documentURL(host: host)
        context.coordinator.currentDocumentURL = url
        webView.load(URLRequest(url: url))
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.networkBlockTask?.cancel()
        coordinator.networkBlockTask = nil
        coordinator.schemeHandler.cancelAllTasks()
        webView.configuration.userContentController.removeAllUserScripts()
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: Self.messageName,
            contentWorld: Self.bridgeWorld
        )
        webView.stopLoading()
        webView.navigationDelegate = nil
    }

    private static let linkScript = """
    (function() {
      document.addEventListener('click', function(event) {
        var target = event.target;
        if (!target || !target.closest) { return; }
        var link = target.closest('a[data-link]');
        if (!link) { return; }
        event.preventDefault();
        var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(messageName);
        if (!handler || typeof handler.postMessage !== 'function') { return; }
        var url = link.getAttribute('data-link-url');
        if (url) {
          handler.postMessage({ type: 'external', url: url });
          return;
        }
        var rawBlock = link.getAttribute('data-link-block');
        var blockNum = rawBlock !== null ? parseInt(rawBlock, 10) : NaN;
        if (!isNaN(blockNum)) {
          handler.postMessage({
            type: 'internal',
            edition: link.getAttribute('data-link-edition') || '',
            block: blockNum,
            isNote: link.getAttribute('data-link-note') === '1'
          });
        }
      }, true);
    })();
    """

    private static func makeHTML(
        block: TaiyakuBookBlock,
        editionKey: String,
        language: String?,
        blockIndex: Int,
        firstSentenceIndex: Int,
        schemeHost: String,
        preferences: BookReaderPreferences
    ) -> String {
        let theme = preferences.theme
        let fontCSS = preferences.fontFamily.cssFontFamily ?? "ui-serif, Georgia, serif"
        let fontSize = preferences.fontSize.isFinite
            ? min(max(preferences.fontSize, BookReaderPreferences.fontSizeRange.lowerBound), BookReaderPreferences.fontSizeRange.upperBound)
            : 18.0
        let lineSpacing = preferences.lineSpacing.isFinite
            ? min(max(preferences.lineSpacing, BookReaderPreferences.lineSpacingRange.lowerBound), BookReaderPreferences.lineSpacingRange.upperBound)
            : 1.5
        let furiganaRule = preferences.showFurigana ? "" : "ruby rt, ruby rp { display: none !important; }"
        let langAttr: String = {
            guard let language = language?.trimmingCharacters(in: .whitespacesAndNewlines), !language.isEmpty else {
                return ""
            }
            let escaped = language
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return " lang=\"\(escaped)\""
        }()
        let csp = TaiyakuBookHTMLGenerator.contentSecurityPolicy
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        let body = TaiyakuBookHTMLGenerator.renderBlockHTML(
            block: block,
            editionKey: editionKey,
            blockIndex: blockIndex,
            firstSentenceIndex: firstSentenceIndex,
            schemeHost: schemeHost,
            isVertical: false
        )
        return """
        <!DOCTYPE html>
        <html\(langAttr)>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <style>
        html, body {
          margin: 0;
          padding: 16px 20px 24px;
          background-color: \(theme.backgroundHex);
          color: \(theme.textHex);
          font-family: \(fontCSS);
          font-size: \(String(format: "%.1f", fontSize))px;
          line-height: \(String(format: "%.2f", lineSpacing));
          -webkit-font-smoothing: antialiased;
          word-break: break-word;
        }
        p, h2 { margin: 0 0 0.8em; }
        a[data-link] { color: \(theme.linkHex); text-decoration: underline; }
        ruby rt { line-height: 1.0; -webkit-user-select: none; user-select: none; }
        \(furiganaRule)
        .taiyaku-inline-image { max-inline-size: 100%; vertical-align: middle; }
        .taiyaku-line-num { display: none; }
        </style>
        </head>
        <body>
        \(body)
        </body>
        </html>
        """
    }
}

// MARK: - Full-Screen Figure Sheet

@MainActor
private struct TaiyakuBookFigureSheet: View {
    let editionKey: String
    let imageIndex: Int
    let imageVersion: String?
    let alt: String
    let imageLoader: TaiyakuBookImageLoader

    @Environment(\.dismiss) private var dismiss
    @State private var loadedImage: UIImage?
    @State private var isLoading = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let loadedImage {
                ZoomableFigureImageView(image: loadedImage)
                    .ignoresSafeArea()
            } else if isLoading {
                ProgressView()
                    .tint(.white)
            } else {
                ContentUnavailableView(
                    "Image Unavailable",
                    systemImage: "photo",
                    description: Text("This figure could not be loaded.")
                )
                .foregroundStyle(.white)
            }

            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .contentShape(Circle())
                    }
                    .taiyakuGlassSurface(in: Circle(), role: .mediaOverlay(), interactive: true)
                    .accessibilityLabel("Close Image")
                }
                .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
                .padding(.top, 12)

                Spacer()

                let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedAlt.isEmpty {
                    Text(trimmedAlt)
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .taiyakuGlassSurface(
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous),
                            role: .mediaOverlay()
                        )
                        .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
                        .padding(.bottom, 20)
                }
            }
        }
        .task(id: "\(editionKey):\(imageIndex):\(imageVersion ?? "")") {
            isLoading = true
            let result = await imageLoader(editionKey, imageIndex, imageVersion)
            guard !Task.isCancelled else { return }
            if let data = result?.data, let image = UIImage(data: data) {
                loadedImage = image
            } else {
                loadedImage = nil
            }
            isLoading = false
        }
    }
}

private final class FigureZoomScrollView: UIScrollView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

private struct ZoomableFigureImageView: UIViewRepresentable {
    final class Coordinator: NSObject, UIScrollViewDelegate {
        let imageView = UIImageView()
        weak var scrollView: UIScrollView?
        private var lastBoundsSize: CGSize = .zero

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            centerImage(in: scrollView)
        }

        func syncLayout(in scrollView: UIScrollView) {
            let boundsSize = scrollView.bounds.size
            guard boundsSize.width > 0, boundsSize.height > 0 else { return }
            let isUnzoomed = scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
            let needsUnzoomedSync = isUnzoomed
                && (imageView.frame.size != boundsSize || scrollView.contentSize != boundsSize)
            if boundsSize != lastBoundsSize || needsUnzoomedSync {
                lastBoundsSize = boundsSize
                if isUnzoomed {
                    imageView.frame = CGRect(origin: .zero, size: boundsSize)
                    scrollView.contentSize = boundsSize
                }
                centerImage(in: scrollView)
            }
        }

        func centerImage(in scrollView: UIScrollView) {
            let boundsSize = scrollView.bounds.size
            let contentSize = scrollView.contentSize
            let insetX = max(0, (boundsSize.width - contentSize.width) * 0.5)
            let insetY = max(0, (boundsSize.height - contentSize.height) * 0.5)
            let nextInset = UIEdgeInsets(top: insetY, left: insetX, bottom: insetY, right: insetX)
            // Guard equality so layoutSubviews cannot re-trigger itself after insets settle.
            if scrollView.contentInset != nextInset {
                scrollView.contentInset = nextInset
            }
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView else { return }
            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let targetScale = min(scrollView.maximumZoomScale, 2.5)
                let width = scrollView.bounds.width / targetScale
                let height = scrollView.bounds.height / targetScale
                let rect = CGRect(
                    x: point.x - width * 0.5,
                    y: point.y - height * 0.5,
                    width: width,
                    height: height
                )
                scrollView.zoom(to: rect, animated: true)
            }
        }
    }

    let image: UIImage

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> FigureZoomScrollView {
        let scrollView = FigureZoomScrollView()
        scrollView.delegate = context.coordinator
        scrollView.backgroundColor = .clear
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.scrollView = scrollView

        let imageView = context.coordinator.imageView
        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        scrollView.addSubview(imageView)

        scrollView.onLayout = { [weak scrollView, weak coordinator = context.coordinator] in
            guard let scrollView, let coordinator else { return }
            coordinator.syncLayout(in: scrollView)
        }

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        return scrollView
    }

    func updateUIView(_ scrollView: FigureZoomScrollView, context: Context) {
        let imageView = context.coordinator.imageView
        if imageView.image !== image {
            imageView.image = image
            scrollView.setZoomScale(1.0, animated: false)
        }
        context.coordinator.syncLayout(in: scrollView)
    }
}

// MARK: - Safe External Browser Sheet

private struct TaiyakuBookSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
#endif
