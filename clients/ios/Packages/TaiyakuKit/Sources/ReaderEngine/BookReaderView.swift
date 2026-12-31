#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Observation
import SwiftUI
import TaiyakuDesign
import UIKit

@MainActor
@Observable
private final class BookReaderBridge {
    weak var controller: BookReaderViewController?
    var snapshot: BookReaderSnapshot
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
    let search: BookSearchController
    var noticeMessage: String?
    var isScrubbing = false
    var scrubProgress: Double
    var pendingScrubCommitProgress: Double?
    /// The system uptime at which the latest scrub began.
    @ObservationIgnored private(set) var scrubBegan: TimeInterval = 0

    private var noticeDismissTask: Task<Void, Never>?

    init(initialSnapshot: BookReaderSnapshot, search: BookSearchController) {
        self.snapshot = initialSnapshot
        self.search = search
        let rawProgress = initialSnapshot.bookProgress
        self.scrubProgress = rawProgress.isFinite ? min(max(rawProgress, 0.0), 1.0) : 0.0
    }

    func update(from newSnapshot: BookReaderSnapshot) {
        let hadPendingCommit = pendingScrubCommitProgress != nil
        if newSnapshot == snapshot && !hadPendingCommit {
            return
        }
        // Saved places alone are told while a chapter loads, and are not the page that the slider waits for.
        guard newSnapshot == snapshot || !newSnapshot.isSamePage(as: snapshot) else {
            snapshot = newSnapshot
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
}

private struct BookReaderRepresentable: UIViewControllerRepresentable {
    final class Coordinator {
        var lastArchiveFileURL: URL?
        var lastEditionKey: String?
        var lastAppliedReconciledToken: UUID?
        let panelWatch = BookPanelWatch()
    }

    let volume: Volume
    let archive: EPUBArchive
    let editions: [Edition]
    let activeEditionKey: String
    let initialLocator: BookLocator?
    let isActiveSession: Bool
    let preferences: BookReaderPreferences
    let isSystemChromeVisible: Bool
    let isSearchOpen: Bool
    /// Whether the search panel stands beside the page, not in a sheet over it.
    let docksPanels: Bool
    let reconciledTarget: ReconciledReaderTarget?
    let positionProbe: ReaderPositionProbe?
    let bridge: BookReaderBridge
    let onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval) -> Void)?
    let onSearchHighlightCleared: (@MainActor () -> Void)?
    let onReachVolumeBoundary: @MainActor (VolumeBoundaryDirection, VolumeBoundaryAnchor?, VolumeBoundaryInteraction) -> Void
    let onFirstContentReady: (@MainActor () -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> BookReaderViewController {
        let controller = BookReaderViewController(
            volume: volume,
            archive: archive,
            editions: editions,
            activeEditionKey: activeEditionKey,
            initialLocator: initialLocator,
            preferences: preferences
        )
        context.coordinator.lastArchiveFileURL = archive.fileURL
        context.coordinator.lastEditionKey = activeEditionKey
        controller.isActiveSession = isActiveSession

        bridge.controller = controller
        bridge.update(from: controller.currentSnapshot)
        positionProbe?.check = { [weak controller] position in
            guard let bookProgress = position.bookLocator?.bookProgress else { return false }
            return controller?.isShowing(editionKey: position.editionKey, bookProgress: bookProgress) ?? false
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
        controller.onSearchHighlightCleared = onSearchHighlightCleared
        controller.onReachVolumeBoundary = onReachVolumeBoundary
        controller.onFirstContentReady = onFirstContentReady

        controller.setSystemChromeVisible(isSystemChromeVisible)
        return controller
    }

    func updateUIViewController(_ uiViewController: BookReaderViewController, context: Context) {
        uiViewController.isActiveSession = isActiveSession
        uiViewController.onProgressChange = onProgressChange
        uiViewController.onSearchHighlightCleared = onSearchHighlightCleared
        uiViewController.onReachVolumeBoundary = onReachVolumeBoundary
        uiViewController.onFirstContentReady = onFirstContentReady
        uiViewController.setSystemChromeVisible(isSystemChromeVisible)
        context.coordinator.panelWatch.look(
            at: BookPanelState(isOpen: isSearchOpen, isDocked: docksPanels),
            inVerticalBook: uiViewController.currentSnapshot.isVertical,
            willSlide: uiViewController.dockedPanelWillMove(opens:side:)
        )
        uiViewController.applyPreferences(preferences)

        if context.coordinator.lastArchiveFileURL != archive.fileURL
            || context.coordinator.lastEditionKey != activeEditionKey
        {
            context.coordinator.lastArchiveFileURL = archive.fileURL
            context.coordinator.lastEditionKey = activeEditionKey
            var switchTargetBookProgress: Double?
            var suppressProgressOnReady = false
            if let reconciledTarget,
               context.coordinator.lastAppliedReconciledToken != reconciledTarget.token,
               reconciledTarget.editionKey == activeEditionKey
            {
                context.coordinator.lastAppliedReconciledToken = reconciledTarget.token
                switchTargetBookProgress = reconciledTarget.landAtEnd ? 1.0 : reconciledTarget.bookProgress
                suppressProgressOnReady = true
            }
            uiViewController.switchArchive(
                archive,
                editionKey: activeEditionKey,
                editions: editions,
                targetBookProgress: switchTargetBookProgress,
                suppressProgressOnReady: suppressProgressOnReady
            )
        }

        if let reconciledTarget,
           context.coordinator.lastAppliedReconciledToken != reconciledTarget.token,
           reconciledTarget.editionKey == activeEditionKey
        {
            context.coordinator.lastAppliedReconciledToken = reconciledTarget.token
            let targetProgress = reconciledTarget.landAtEnd ? 1.0 : reconciledTarget.bookProgress
            if let targetProgress {
                uiViewController.applyReconciledPosition(bookProgress: targetProgress)
            }
        }
    }

    static func dismantleUIViewController(_ uiViewController: BookReaderViewController, coordinator: Coordinator) {
        uiViewController.cleanup()
    }
}

/// Full-screen SwiftUI EPUB reader hosting `BookReaderViewController` with theme-matched chrome,
/// live `Aa` appearance customization, Table of Contents navigation, and edition switching.
@MainActor
public struct BookReaderView: View {
    private let volume: Volume
    private let archive: EPUBArchive
    private let editions: [Edition]
    private let activeEditionKey: String
    private let initialLocator: BookLocator?
    private let isActiveSession: Bool
    private let managesStatusBar: Bool
    private let reconciledTarget: ReconciledReaderTarget?
    private let serverPositionOffer: ServerPositionOffer?
    private let positionProbe: ReaderPositionProbe?
    private let currentVolumeShortLabel: String
    private let nextVolumeHint: NextVolumeHint?
    private let previousVolumeHint: NextVolumeHint?
    private let bookModeUnavailableMessage: String?
    private let onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval) -> Void)?
    private let onPreferencesChange: (@MainActor (BookReaderPreferences) -> Void)?
    private let onSelectEdition: (@MainActor (Edition) -> Void)?
    private let onAdvanceToNextVolume: (@MainActor () -> Void)?
    private let onRetreatToPreviousVolume: (@MainActor () -> Void)?
    private let onFirstContentReady: (@MainActor () -> Void)?
    private let onHUDVisibilityChange: (@MainActor (Bool) -> Void)?
    private let onDismiss: (@MainActor () -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var bridge: BookReaderBridge
    @State private var preferences: BookReaderPreferences
    @State private var searchController: BookSearchController
    @State private var endOfVolume = EndOfVolumeCoordinator()
    @State private var topHUDHeight: CGFloat = 56
    @State private var panelHeadroom = BookPanelHeadroom()
    @State private var bottomHUDHeight: CGFloat = 108
    @State private var offerRoom = ServerPositionOfferRoom()
    @State private var showTOCSheet = false
    @State private var showEditionSheet = false
    @State private var shouldFocusSearchOnOpen = false
    @State private var searchFocusTrigger = 0
    @State private var searchChoiceCount = 0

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

    /// Reading on into another chapter unmarks a result, and the way back that it brought stays all the same.
    private var keepsWayBack: Bool {
        isSearchInUse || searchController.isMatchLeftBehind
    }

    private var showSearchStepperPill: Bool {
        !bridge.showHUD
            && !showSearchPanel
            && !endOfVolume.isVisible
            && searchController.hasActiveHighlight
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
        let title = volume.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            return title
        }
        return archive.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var showSystemChrome: Bool {
        bridge.showHUD
            // Docked beside the page, the search leaves the status bar to the menu: the bar would stand on the first
            // line of the text.
            || (showSearchPanel && !usesSidePanel)
            // The text settings close with the menu. This shows if they ever do not, and a test reads it.
            || showAppearanceSheet
            || showTOCSheet
            || showEditionSheet
    }

    public init(
        volume: Volume,
        archive: EPUBArchive,
        editions: [Edition],
        activeEditionKey: String,
        initialLocator: BookLocator? = nil,
        isActiveSession: Bool = true,
        managesStatusBar: Bool = true,
        initialPreferences: BookReaderPreferences = .default,
        reconciledTarget: ReconciledReaderTarget? = nil,
        serverPositionOffer: ServerPositionOffer? = nil,
        positionProbe: ReaderPositionProbe? = nil,
        currentVolumeShortLabel: String = "",
        nextVolumeHint: NextVolumeHint? = nil,
        previousVolumeHint: NextVolumeHint? = nil,
        bookModeUnavailableMessage: String? = nil,
        onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval) -> Void)? = nil,
        onPreferencesChange: (@MainActor (BookReaderPreferences) -> Void)? = nil,
        onSelectEdition: (@MainActor (Edition) -> Void)? = nil,
        onAdvanceToNextVolume: (@MainActor () -> Void)? = nil,
        onRetreatToPreviousVolume: (@MainActor () -> Void)? = nil,
        onFirstContentReady: (@MainActor () -> Void)? = nil,
        onHUDVisibilityChange: (@MainActor (Bool) -> Void)? = nil,
        onDismiss: (@MainActor () -> Void)? = nil
    ) {
        self.volume = volume
        self.archive = archive
        self.editions = editions
        self.activeEditionKey = activeEditionKey
        self.initialLocator = initialLocator
        self.isActiveSession = isActiveSession
        self.managesStatusBar = managesStatusBar
        self.reconciledTarget = reconciledTarget
        self.serverPositionOffer = serverPositionOffer
        self.positionProbe = positionProbe
        self.currentVolumeShortLabel = currentVolumeShortLabel
        self.nextVolumeHint = nextVolumeHint
        self.previousVolumeHint = previousVolumeHint
        self.bookModeUnavailableMessage = bookModeUnavailableMessage
        self.onProgressChange = onProgressChange
        self.onPreferencesChange = onPreferencesChange
        self.onSelectEdition = onSelectEdition
        self.onAdvanceToNextVolume = onAdvanceToNextVolume
        self.onRetreatToPreviousVolume = onRetreatToPreviousVolume
        self.onFirstContentReady = onFirstContentReady
        self.onHUDVisibilityChange = onHUDVisibilityChange
        self.onDismiss = onDismiss

        let activeEdition = editions.first(where: { $0.key == activeEditionKey })
        let startChapter = min(max(initialLocator?.chapterIndex ?? 0, 0), max(0, archive.spine.count - 1))
        let rawFraction = initialLocator?.chapterProgress ?? 0.0
        let startFraction = rawFraction.isFinite ? min(max(rawFraction, 0.0), 1.0) : 0.0
        let initialJapanese = archive.metadataJapaneseHint ?? false
        let initialPrefersVertical = archive.metadataVerticalHint ?? false
        let initialVertical = initialPreferences.writingDirection.resolvesToVertical(
            isJapanese: initialJapanese,
            prefersVertical: initialPrefersVertical
        )
        let initialSnapshot = BookReaderSnapshot(
            bookTitle: archive.metadata.title.isEmpty ? volume.title : archive.metadata.title,
            chapterIndex: startChapter,
            chapterCount: archive.spine.count,
            chapterTitle: archive.chapterTitle(forSpineIndex: startChapter),
            pageInChapter: 0,
            pagesInChapter: 1,
            chapterProgress: startFraction,
            bookProgress: archive.bookProgress(chapterIndex: startChapter, chapterProgress: startFraction),
            isRTL: initialVertical,
            canGoBack: false,
            activeEditionKey: activeEditionKey,
            activeEditionLabel: activeEdition?.label ?? activeEditionKey,
            editions: editions,
            isVertical: initialVertical,
            isJapanese: initialJapanese
        )
        let search = BookSearchController(archive: archive)
        _bridge = State(initialValue: BookReaderBridge(initialSnapshot: initialSnapshot, search: search))
        _preferences = State(initialValue: initialPreferences)
        _searchController = State(initialValue: search)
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
        .onChange(of: archive.fileURL) { _, _ in
            takeArchive()
            bridge.controller?.forgetSearchStart()
            endOfVolume.disarm()
        }
        .onChange(of: activeEditionKey) { _, _ in
            takeArchive()
            searchController.clearActiveMatch()
            bridge.controller?.clearSearchHighlight()
            bridge.controller?.forgetSearchStart()
            endOfVolume.disarm()
        }
        .onChange(of: nextVolumeHint) { _, _ in
            endOfVolume.disarm()
        }
        .onChange(of: previousVolumeHint) { _, _ in
            endOfVolume.disarm()
        }
        .onChange(of: bridge.snapshot.chapterIndex) { _, newChapterIndex in
            endOfVolume.disarm()
            if let activeIndex = searchController.activeMatchIndex,
               let results = searchController.results,
               results.allLocators.indices.contains(activeIndex),
               results.allLocators[activeIndex].spineIndex != newChapterIndex
            {
                searchController.leaveActiveMatch()
            }
        }
        .onChange(of: bridge.snapshot.pageInChapter) { _, _ in
            endOfVolume.disarm()
        }
        .onChange(of: bridge.snapshot.chapterProgress) { oldProgress, newProgress in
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
        .onChange(of: keepsWayBack) { _, isKept in
            if !isKept {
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
        .onChange(of: showEditionSheet) { _, isOpen in
            if isOpen {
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
            BookAppearanceSheet(
                preferences: $preferences,
                isJapaneseBook: bridge.snapshot.isJapanese,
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
            BookTOCSheet(
                title: bridge.snapshot.bookTitle,
                items: archive.tableOfContents,
                currentSpineIndex: bridge.snapshot.chapterIndex,
                onSelect: { item in
                    showTOCSheet = false
                    searchController.clearActiveMatch()
                    bridge.controller?.beginTurn()
                    bridge.controller?.navigateToTOCItem(item)
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showEditionSheet) {
            BookEditionSwitcherSheet(
                editions: editions,
                activeEditionKey: activeEditionKey,
                unavailableMessage: bookModeUnavailableMessage,
                onSelect: { edition in
                    showEditionSheet = false
                    onSelectEdition?(edition)
                }
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
    }

    private var readerStage: some View {
        let isPadLayout = usesSidePanel
        let bottomFloat = TaiyakuChromeMetrics.bottomFloatMargin(isRegularWidth: isPadLayout)
        let activeSearchController = searchController

        return ZStack {
            BookReaderRepresentable(
                volume: volume,
                archive: archive,
                editions: editions,
                activeEditionKey: activeEditionKey,
                initialLocator: initialLocator,
                isActiveSession: isActiveSession,
                preferences: preferences,
                isSystemChromeVisible: showSystemChrome,
                isSearchOpen: showSearchPanel,
                docksPanels: usesSidePanel,
                reconciledTarget: reconciledTarget,
                positionProbe: positionProbe,
                bridge: bridge,
                onProgressChange: onProgressChange,
                onSearchHighlightCleared: { [weak activeSearchController] in
                    // Called for a page turn into another chapter, a link, and a result that is not found on the page
                    // or whose chapter does not load. A control that gives the match up clears it itself.
                    activeSearchController?.leaveActiveMatch()
                },
                onReachVolumeBoundary: { direction, anchor, interaction in
                    guard !showTOCSheet,
                          !showEditionSheet,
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

            // Full HUD overlays toggled by tapping center of screen.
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

            // Above the bars and mounted apart from them, so that opening the menu leaves it alone.
            if TaiyakuBookPolicy.showsReadingLine(
                isEnabled: preferences.showsReadingLine,
                isMenuOpen: bridge.showHUD,
                bottomPill: showSearchStepperPill ? .searchStepper : nil,
                showsEndOfVolume: endOfVolume.isVisible
            ) {
                readingLine
                    .transition(.opacity)
            }

            // Compact floating match stepper when reading with an active search highlight.
            if showSearchStepperPill, let stepperLabel = searchController.stepperLabel {
                VStack {
                    Spacer()
                    BookSearchStepperPill(
                        label: stepperLabel,
                        canGoBack: bridge.snapshot.canGoBack,
                        totalMatches: searchController.results?.allLocators.count ?? 0,
                        onBack: {
                            bridge.controller?.beginTurn()
                            bridge.controller?.navigateBack()
                            searchController.clearActiveMatch()
                        },
                        onSearch: {
                            openSearchPanel(focusSearchField: false)
                        },
                        onPrevious: {
                            stepSearchMatch(delta: -1)
                        },
                        onNext: {
                            stepSearchMatch(delta: 1)
                        },
                        onClear: {
                            withAnimation(.easeOut(duration: 0.14)) {
                                searchController.clearActiveMatch()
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
                // Ephemeral toast notice (start/end of book, etc.).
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

            // Undimmed floating side panel on iPad / regular-width screens so text stays visible live.
            if usesSidePanel && showAppearanceSheet {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    BookAppearanceSheet(
                        preferences: $preferences,
                        isJapaneseBook: bridge.snapshot.isJapanese,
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

    private func makeSearchPanelView(isDocked: Bool) -> BookSearchPanelView {
        BookSearchPanelView(
            controller: searchController,
            focusOnAppear: shouldFocusSearchOnOpen,
            focusTrigger: searchFocusTrigger,
            isDocked: isDocked,
            choiceCount: searchChoiceCount,
            canReturnToStart: bridge.snapshot.canReturnToSearchStart,
            onSelectMatch: { index in
                selectSearchMatch(at: index)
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

                if let results = searchController.results, !results.allLocators.isEmpty {
                    Button("Next Search Match") {
                        stepSearchMatch(delta: 1)
                    }
                    .keyboardShortcut("g", modifiers: .command)

                    Button("Previous Search Match") {
                        stepSearchMatch(delta: -1)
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
            showEditionSheet = false
            showSearchPanel = true
        }
        if focusSearchField {
            searchFocusTrigger &+= 1
        }
    }

    /// Another archive empties the search. The menu that would take the emptied panel with it may be gone by then. A panel
    /// that held nothing stays, as one opened by its shortcut without a menu does.
    private func takeArchive() {
        let heldText = !TaiyakuBookPolicy.isSearchEmpty(searchController.query)
        searchController.updateArchive(archive)
        guard heldText, !bridge.showHUD, TaiyakuBookPolicy.isSearchEmpty(searchController.query) else { return }
        withAnimation(.easeOut(duration: 0.14)) {
            showSearchPanel = false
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
        bridge.controller?.beginTurn()
        bridge.controller?.returnToSearchStart()
        searchController.clearActiveMatch()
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

    private func applySearchJump(
        _ jump: (locator: EPUBSearchLocator, query: String, shouldRecordBackStack: Bool)?,
        dismissCompactSheet: Bool,
        began: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard let jump else { return }
        searchChoiceCount &+= 1
        endOfVolume.disarm()
        bridge.controller?.beginTurn(at: began)
        bridge.controller?.navigateToSearchLocator(
            jump.locator,
            query: jump.query,
            recordBackStack: jump.shouldRecordBackStack
        )
        if dismissCompactSheet {
            closeSearchSheet()
        }
    }

    private func selectSearchMatch(at index: Int) {
        applySearchJump(
            searchController.selectMatch(at: index),
            dismissCompactSheet: true
        )
    }

    private func stepSearchMatch(delta: Int) {
        applySearchJump(
            searchController.stepMatch(
                delta: delta,
                currentChapter: bridge.snapshot.chapterIndex,
                currentProgress: bridge.snapshot.chapterProgress
            ),
            dismissCompactSheet: false
        )
    }

    private func submitSearch() {
        let submittedQuery = searchController.query
        let began = ProcessInfo.processInfo.systemUptime
        Task { @MainActor in
            let normalized = EPUBSearchQueryRules.normalizeQueryWhitespace(submittedQuery)
            if searchController.isSearching || searchController.results?.query != normalized {
                await searchController.runSearchImmediately(query: submittedQuery)
            }
            guard showSearchPanel,
                  EPUBSearchQueryRules.normalizeQueryWhitespace(searchController.query) == normalized,
                  searchController.results?.query == normalized
            else {
                return
            }
            applySearchJump(
                searchController.stepMatch(
                    delta: 1,
                    currentChapter: bridge.snapshot.chapterIndex,
                    currentProgress: bridge.snapshot.chapterProgress
                ),
                dismissCompactSheet: true,
                began: began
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
            theme: preferences.theme
        )
    }

    // MARK: - Top HUD Bar

    private var offerIsInTopBar: Bool {
        bridge.showHUD && !offerRoom.fitsBetweenBars(top: topHUDHeight, bottom: bottomHUDHeight)
    }

    private var topHUD: some View {
        let isCompact = horizontalSizeClass == .compact
        let controlSpacing: CGFloat = isCompact ? 6 : 10
        let buttonDiameter: CGFloat = isCompact ? 36 : 40
        let iconFontSize: CGFloat = isCompact ? 14 : 15

        return TaiyakuGlassGroup(spacing: controlSpacing) {
            HStack(spacing: controlSpacing) {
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

                    Spacer(minLength: isCompact ? 4 : 8)
                }

                if bridge.snapshot.canGoBack {
                    Button {
                        bridge.controller?.beginTurn()
                        bridge.controller?.navigateBack()
                        searchController.clearActiveMatch()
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

                if editions.count > 1 {
                    Button {
                        showEditionSheet = true
                    } label: {
                        Image(systemName: "books.vertical")
                            .font(.system(size: iconFontSize, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: buttonDiameter, height: buttonDiameter)
                            .contentShape(Circle())
                    }
                    .taiyakuGlassSurface(in: Circle(), role: .regularChrome, interactive: true)
                    .accessibilityLabel("Switch Edition")
                }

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

    private var titleCapsule: some View {
        ReaderTitleCapsule(
            title: bridge.snapshot.bookTitle,
            chapterTitle: bridge.snapshot.chapterTitle,
            // An archive without a table of contents gets one entry per file, so every book has chapters.
            keepsChapterRoom: true,
            isCompact: horizontalSizeClass == .compact
        )
    }

    // MARK: - Bottom HUD Bar

    private var bottomHUD: some View {
        let isPadLayout = usesSidePanel
        return ReaderBottomBar(
            title: scrubChapterLabel,
            readout: scrubPositionReadout,
            isRegularWidth: isPadLayout
        ) {
            HStack(spacing: 10) {
                ReaderChapterButton(direction: .previous, isEnabled: bridge.snapshot.chapterIndex > 0) {
                    searchController.clearActiveMatch()
                    bridge.controller?.beginTurn()
                    bridge.controller?.turnToPreviousChapter(landAtEnd: false)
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
                                searchController.clearActiveMatch()
                                bridge.controller?.beginTurn()
                                bridge.controller?.scrubToBookProgress(newValue)
                            }
                        }
                    ),
                    in: 0.0...1.0,
                    onEditingChanged: { editing in
                        if editing {
                            endOfVolume.disarm()
                            bridge.beginScrubbing()
                            searchController.clearActiveMatch()
                        } else {
                            let committed = bridge.scrubProgress
                            endOfVolume.disarm()
                            bridge.commitScrubbing(to: committed)
                            searchController.clearActiveMatch()
                            bridge.controller?.beginTurn(at: bridge.scrubBegan)
                            bridge.controller?.scrubToBookProgress(committed)
                        }
                    }
                )
                .tint(TaiyakuTheme.accent)
                .accessibilityLabel("Book Progress")
                .takesTaps()

                ReaderChapterButton(direction: .next, isEnabled: bridge.snapshot.chapterIndex < max(0, bridge.snapshot.chapterCount - 1)) {
                    searchController.clearActiveMatch()
                    bridge.controller?.beginTurn()
                    bridge.controller?.turnToNextChapter()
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
            let loc = archive.location(forBookProgress: displayedHUDProgress)
            return archive.chapterTitle(forSpineIndex: loc.chapterIndex)
                ?? "Chapter \(loc.chapterIndex + 1) of \(archive.spine.count)"
        }
        return bridge.snapshot.chapterTitle
            ?? "Chapter \(bridge.snapshot.chapterIndex + 1) of \(bridge.snapshot.chapterCount)"
    }

    private var scrubPositionReadout: String {
        let progress = displayedHUDProgress
        let displayedLoc = isScrubbingOrPendingCommit
            ? archive.location(forBookProgress: progress)
            : nil
        let displayedChapterIndex = displayedLoc?.chapterIndex ?? bridge.snapshot.chapterIndex
        let displayedPageInChapter: Int
        if let displayedLoc,
           displayedLoc.chapterIndex == bridge.snapshot.chapterIndex,
           preferences.layoutMode == .paged,
           bridge.snapshot.pagesInChapter > 1
        {
            displayedPageInChapter = BookScrubCoordinator.pageIndex(
                forProgress: displayedLoc.chapterProgress,
                pagesInChapter: bridge.snapshot.pagesInChapter
            )
        } else {
            displayedPageInChapter = bridge.snapshot.pageInChapter
        }
        return BookProgressDisplayResolver.scrubPositionReadout(
            isPaged: preferences.layoutMode == .paged,
            isScrubbingOrPending: isScrubbingOrPendingCommit,
            displayedBookProgress: progress,
            displayedChapterIndex: displayedChapterIndex,
            snapshotChapterIndex: bridge.snapshot.chapterIndex,
            pageInChapter: displayedPageInChapter,
            pagesInChapter: bridge.snapshot.pagesInChapter
        )
    }
}

// MARK: - Appearance Sheet (`Aa`)

@MainActor
private struct BookAppearanceSheet: View {
    @Binding var preferences: BookReaderPreferences
    let isJapaneseBook: Bool
    let isVerticalActive: Bool
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private let themeColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    var body: some View {
        NavigationStack {
            List {
                // 1. Background Color Swatches
                Section("Theme & Background") {
                    LazyVGrid(columns: themeColumns, spacing: 10) {
                        ForEach(mainActor: BookTheme.allCases) { theme in
                            themeSwatch(theme)
                        }
                    }
                    .padding(.vertical, 6)
                }

                // 2. Font & Size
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

                    Toggle("Show Furigana", isOn: $preferences.showFurigana)
                }

                // 3. Page Transitions & Layout
                Section {
                    Picker("Layout", selection: $preferences.layoutMode) {
                        ForEach(BookLayoutMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    if isJapaneseBook {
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
                        .disabled(preferences.layoutMode == .scroll)

                    Toggle("Override Publisher Colors", isOn: $preferences.overridePublisherColors)

                    Toggle("Show Chapter and Progress", isOn: $preferences.showsReadingLine)
                } header: {
                    Text("Page Turns & Layout")
                } footer: {
                    if isJapaneseBook && preferences.writingDirection == .auto {
                        Text(
                            isVerticalActive
                                ? "Auto uses Vertical layout for this Japanese book."
                                : "Auto uses Horizontal layout based on this book’s layout metadata."
                        )
                    }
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

// MARK: - Font Picker View

@MainActor
struct BookFontPickerView: View {
    @Binding var selectedFont: BookFontFamily
    var onClose: (() -> Void)? = nil

    private let serifFonts: [BookFontFamily] = [
        .iowanOldStyle, .palatino, .baskerville, .charter, .georgia, .newYork,
    ]
    private let sansFonts: [BookFontFamily] = [
        .sanFrancisco, .avenirNext, .verdana,
    ]
    private let cjkAndMonoFonts: [BookFontFamily] = [
        .hiraginoMincho, .hiraginoSans, .sfMono,
    ]

    var body: some View {
        List {
            Section {
                fontRow(.publisher, sample: "Uses the book’s own typography")
            } header: {
                Text("Default")
            }

            Section("Serif") {
                ForEach(serifFonts) { font in
                    fontRow(font, sample: "The quick brown fox jumps over the lazy dog.")
                }
            }

            Section("Sans-Serif") {
                ForEach(sansFonts) { font in
                    fontRow(font, sample: "The quick brown fox jumps over the lazy dog.")
                }
            }

            Section("Japanese & Monospace") {
                ForEach(cjkAndMonoFonts) { font in
                    let sample = (font == .sfMono)
                        ? "let page = reader.turnNext()"
                        : "親譲りの無鉄砲で小供の時から損ばかりしている。"
                    fontRow(font, sample: sample)
                }
            }
        }
        .navigationTitle("Font")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        onClose()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private func fontRow(_ font: BookFontFamily, sample: String) -> some View {
        Button {
            selectedFont = font
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(font.displayName)
                        .font(previewFont(for: font, size: 17))
                        .foregroundStyle(.primary)
                    Text(sample)
                        .font(previewFont(for: font, size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if selectedFont == font {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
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

@MainActor
func previewFont(for font: BookFontFamily, size: CGFloat) -> Font {
    if let customName = font.previewFontName {
        return .custom(customName, size: size)
    }
    switch font {
    case .newYork:
        return .system(size: size, design: .serif)
    case .sfMono:
        return .system(size: size, design: .monospaced)
    case .sanFrancisco, .publisher:
        return .system(size: size, design: .default)
    default:
        return .system(size: size)
    }
}

// MARK: - Table of Contents Sheet

@MainActor
private struct BookTOCSheet: View {
    let title: String
    let items: [EPUBTOCItem]
    let currentSpineIndex: Int
    let onSelect: (EPUBTOCItem) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(items) { item in
                let isCurrent = item.spineIndex == currentSpineIndex
                Button {
                    onSelect(item)
                } label: {
                    HStack(spacing: 8) {
                        Text(item.title)
                            .font(item.level == 0 ? .subheadline.weight(isCurrent ? .semibold : .regular) : .footnote)
                            .foregroundStyle(isCurrent ? TaiyakuTheme.accent : .primary)
                            .padding(.leading, CGFloat(min(item.level, 4) * 16))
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

// MARK: - Edition Switcher Sheet

@MainActor
private struct BookEditionSwitcherSheet: View {
    let editions: [Edition]
    let activeEditionKey: String
    var unavailableMessage: String? = nil
    let onSelect: (Edition) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(editions) { edition in
                        Button {
                            onSelect(edition)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(edition.label)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(edition.downloadState.isCompleted ? "Downloaded" : "Streams on demand")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                if edition.key == activeEditionKey {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(TaiyakuTheme.accent)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } footer: {
                    if let unavailableMessage, !unavailableMessage.isEmpty {
                        Text(unavailableMessage)
                    }
                }
            }
            .navigationTitle("Switch Edition")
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

struct ConditionalBookSystemChrome: ViewModifier {
    let enabled: Bool
    let isChromeVisible: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .statusBarHidden(!isChromeVisible)
                .persistentSystemOverlays(isChromeVisible ? .visible : .hidden)
        } else {
            content
        }
    }
}
#endif
