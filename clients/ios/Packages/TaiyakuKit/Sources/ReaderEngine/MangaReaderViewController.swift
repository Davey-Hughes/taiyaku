import CoreModels
import Foundation

/// Tracks in-flight cell page-load tasks keyed by item identifier and configuration token so a
/// stale `didEndDisplaying` callback or late task completion never cancels or removes a reused
/// cell's newer load task.
public struct CellLoadTaskTracker<Key: Hashable> {
    private struct Entry {
        let token: UUID
        let task: Task<Void, Never>
    }

    private var entries: [Key: Entry] = [:]

    public init() {}

    public var count: Int {
        entries.count
    }

    public func activeToken(for key: Key) -> UUID? {
        entries[key]?.token
    }

    /// Registers `task` for `(key, token)`, canceling any previously registered task for `key`.
    public mutating func register(for key: Key, token: UUID, task: Task<Void, Never>) {
        entries[key]?.task.cancel()
        entries[key] = Entry(token: token, task: task)
    }

    /// Cancels and removes any task registered for `key`, regardless of token.
    public mutating func cancel(for key: Key) {
        entries.removeValue(forKey: key)?.task.cancel()
    }

    /// Cancels and removes the task for `key` only if its token matches `token`.
    @discardableResult
    public mutating func cancelIfMatching(for key: Key, token: UUID) -> Bool {
        guard let existing = entries[key], existing.token == token else {
            return false
        }
        entries.removeValue(forKey: key)
        existing.task.cancel()
        return true
    }

    /// Removes the completed task entry for `key` only if its token still matches `token`.
    @discardableResult
    public mutating func completeIfMatching(for key: Key, token: UUID) -> Bool {
        guard let existing = entries[key], existing.token == token else {
            return false
        }
        entries.removeValue(forKey: key)
        return true
    }

    /// Cancels and removes all tracked tasks.
    public mutating func cancelAll() {
        for entry in entries.values {
            entry.task.cancel()
        }
        entries.removeAll()
    }
}

/// Policy controlling whether programmatic page turns animate based on user preferences.
public enum PageTurnAnimationPolicy: Sendable {
    public static func shouldAnimatePageTurn(instantPageTurns: Bool) -> Bool {
        !instantPageTurns
    }
}

/// Logical hardware keyboard inputs supported by `MangaReaderViewController`.
public enum MangaNavigationKey: Sendable, Equatable {
    case leftArrow
    case rightArrow
    case space
    case pageDown
    case pageUp
}

/// Reader step direction resolved from a hardware keyboard input.
public enum MangaNavigationStep: Sendable, Equatable {
    case forward
    case backward
}

/// Pure-Swift policy mapping hardware keyboard navigation keys to forward/backward page steps
/// respecting horizontal reading direction and vertical scroll mode.
public enum MangaKeyboardNavigationPolicy: Sendable {
    public static func step(
        for key: MangaNavigationKey,
        readingDirection: ReadingDirection,
        layoutMode: PageLayoutMode
    ) -> MangaNavigationStep {
        switch key {
        case .leftArrow:
            switch layoutMode {
            case .vertical:
                return .backward
            case .single, .doubleSpread:
                return readingDirection == .rtl ? .forward : .backward
            }
        case .rightArrow:
            switch layoutMode {
            case .vertical:
                return .forward
            case .single, .doubleSpread:
                return readingDirection == .rtl ? .backward : .forward
            }
        case .space, .pageDown:
            return .forward
        case .pageUp:
            return .backward
        }
    }
}

/// Tracks whether any page has rendered in the current reader controller so an initial-load
/// failure on the active page promotes once without disrupting inline cell errors later.
public struct InitialPageLoadFailureTracker: Sendable, Equatable {
    public private(set) var hasRenderedAnyPage = false
    public private(set) var didReportInitialLoadFailure = false

    public init() {}

    public mutating func markPageRendered() {
        hasRenderedAnyPage = true
    }

    public mutating func failureMessageIfInitialLoad(
        failedPage: Int,
        currentPageIndex: Int,
        isCancellation: Bool
    ) -> String? {
        guard !isCancellation,
              !hasRenderedAnyPage,
              !didReportInitialLoadFailure,
              failedPage == currentPageIndex
        else {
            return nil
        }
        didReportInitialLoadFailure = true
        return "Unable to load page \(failedPage + 1). Check your connection or download this volume for offline reading."
    }
}

#if canImport(UIKit)
import ArchiveReader
import TaiyakuAPI
import UIKit

/// Immutable snapshot of reader state emitted to the SwiftUI HUD whenever position,
/// layout preferences, regroup breakpoints, or edition-swap status changes.
public struct ReaderSnapshot: Sendable, Equatable {
    public let editionKey: String
    public let editionLabel: String
    public let currentPageIndex: Int
    public let totalPages: Int
    public let isSwappingEdition: Bool
    public let readingDirection: ReadingDirection
    public let layoutMode: PageLayoutMode
    public let regroupOffset: Bool
    public let regroupBreakpoints: Set<Int>
    public let slots: [PageSlot]
    public let landscapePages: Set<Int>

    public init(
        editionKey: String,
        editionLabel: String,
        currentPageIndex: Int,
        totalPages: Int,
        isSwappingEdition: Bool = false,
        readingDirection: ReadingDirection = .rtl,
        layoutMode: PageLayoutMode = .single,
        regroupOffset: Bool = false,
        regroupBreakpoints: Set<Int>? = nil,
        slots: [PageSlot] = [],
        landscapePages: Set<Int> = []
    ) {
        let resolvedBreakpoints = regroupBreakpoints ?? (regroupOffset ? [0] : [])
        self.editionKey = editionKey
        self.editionLabel = editionLabel
        self.currentPageIndex = currentPageIndex
        self.totalPages = totalPages
        self.isSwappingEdition = isSwappingEdition
        self.readingDirection = readingDirection
        self.layoutMode = layoutMode
        self.regroupBreakpoints = resolvedBreakpoints
        self.regroupOffset = resolvedBreakpoints.contains(0)
        self.slots = slots
        self.landscapePages = landscapePages
    }
}

/// High-frame-rate UIKit manga reader supporting RTL/LTR horizontal paging, 2-page spreads
/// with regroup offset, continuous vertical scroll, ±3 background prefetching, and
/// decode-gated edition hot-swapping across mixed local/remote providers.
@MainActor
public final class MangaReaderViewController: UIViewController {
    private let volume: Volume
    private var editions: [Edition]
    private var workDetail: TaiyakuWorkDetail?
    private var providerFactory: @MainActor (Edition) -> (any PageProvider)?
    private var editionMapper: EditionPageMapper
    private let prefetchCache: PagePrefetchCache

    private let flowLayout = UICollectionViewFlowLayout()
    private lazy var collectionView: UICollectionView = {
        let view = UICollectionView(frame: .zero, collectionViewLayout: flowLayout)
        view.backgroundColor = .black
        view.semanticContentAttribute = .forceLeftToRight
        view.contentInsetAdjustmentBehavior = .never
        view.showsHorizontalScrollIndicator = false
        view.showsVerticalScrollIndicator = false
        view.isPrefetchingEnabled = true
        view.register(MangaPageCell.self, forCellWithReuseIdentifier: MangaPageCell.reuseIdentifier)
        view.dataSource = self
        view.delegate = self
        view.prefetchDataSource = self
        return view
    }()

    private let emptyStateLabel: UILabel = {
        let label = UILabel()
        label.textColor = .secondaryLabel
        label.font = .preferredFont(forTextStyle: .callout)
        label.textAlignment = .center
        label.numberOfLines = 0
        label.isHidden = true
        return label
    }()

    private var currentEdition: Edition
    private var currentProvider: (any PageProvider)?
    private var currentPageIndex: Int
    private var readingDirection: ReadingDirection
    private var layoutMode: PageLayoutMode
    private let defaultRegroupOffset: Bool
    private var regroupBreakpointsByEdition: [String: Set<Int>]
    private var landscapePagesByEdition: [String: Set<Int>] = [:]
    private var pageAspectRatios: [String: [Int: CGFloat]] = [:]
    private var slots: [PageSlot] = []

    private var isSwappingEdition = false
    private var swapTask: Task<Void, Never>?
    private var cellLoadTasks = CellLoadTaskTracker<IndexPath>()
    private var lastLayoutSize: CGSize = .zero
    private var hasPerformedInitialScroll = false
    private var isAwaitingInitialScrollPosition = true
    private var suppressedInitialIndexPaths: Set<IndexPath> = []
    private var hasReportedFirstContentReady = false
    private var settledInitialSlotPages: Set<Int> = []
    private var isProgrammaticScroll = false
    private var dragStartWasAtEnd = false
    private var dragStartWasAtStart = false
    private var lastDragTouchPointInView: CGPoint?
    private var pendingLandAtEnd: Bool
    private var initialLoadTracker = InitialPageLoadFailureTracker()

    public var instantPageTurns: Bool = false
    public var isActiveSession: Bool = true {
        didSet {
            guard isActiveSession != oldValue else { return }
            if isActiveSession {
                if viewIfLoaded?.window != nil {
                    becomeFirstResponder()
                }
            } else if isFirstResponder {
                resignFirstResponder()
            }
        }
    }

    public var onStateChange: ((ReaderSnapshot) -> Void)?
    public var onProgressChange: ((ReadingProgress) -> Void)?
    public var onRegroupBreakpointsChange: ((_ editionKey: String, _ breakpoints: Set<Int>) -> Void)?
    public var onToggleHUD: (() -> Void)?
    public var onNotice: ((String) -> Void)?
    public var onReachEndOfVolume: (@MainActor () -> Void)?
    public var onReachVolumeBoundary: (@MainActor (VolumeBoundaryDirection, VolumeBoundaryAnchor?, VolumeBoundaryInteraction) -> Void)?
    public var onInitialPageLoadFailure: (@MainActor (String) -> Void)?
    public var onFirstContentReady: (@MainActor () -> Void)?

    /// Active page provider for the currently displayed edition, exposed for HUD thumbnail decoding.
    public var activePageProvider: (any PageProvider)? {
        currentProvider
    }

    public init(
        volume: Volume,
        editions: [Edition],
        initialEditionKey: String? = nil,
        initialPage: Int = 0,
        landAtEnd: Bool = false,
        preferences: ReaderPreferences = .default,
        initialRegroupBreakpointsByEdition: [String: Set<Int>] = [:],
        workDetail: TaiyakuWorkDetail? = nil,
        providerFactory: @escaping @MainActor (Edition) -> (any PageProvider)?,
        editionMapper: EditionPageMapper? = nil,
        prefetchCache: PagePrefetchCache? = nil
    ) {
        self.volume = volume
        self.editions = editions
        self.workDetail = workDetail
        self.providerFactory = providerFactory
        self.editionMapper = editionMapper ?? ReaderEditionMapping.makeMapper(
            detail: workDetail,
            editions: editions
        )
        self.prefetchCache = prefetchCache ?? PagePrefetchCache(
            config: PageDecodeConfig(preferences: preferences)
        )

        let selectedEdition = editions.first(where: { $0.key == initialEditionKey })
            ?? editions.first(where: { $0.isDefault })
            ?? editions.first
            ?? Edition(id: volume.id, key: "default", label: volume.title, pageCount: 0, isDefault: true)

        self.currentEdition = selectedEdition
        self.readingDirection = preferences.readingDirection
        self.layoutMode = preferences.layoutMode
        self.defaultRegroupOffset = preferences.regroupPagesDefault
        self.regroupBreakpointsByEdition = initialRegroupBreakpointsByEdition.mapValues {
            Set($0.filter { $0 >= 0 })
        }
        self.instantPageTurns = preferences.instantPageTurns

        if let workDetail {
            for (key, sidecarEdition) in workDetail.editions where !sidecarEdition.spreads.isEmpty {
                self.landscapePagesByEdition[key] = Set(sidecarEdition.spreads)
            }
        }

        let provider = providerFactory(selectedEdition)
        self.currentProvider = provider
        let total = provider?.pageCount ?? selectedEdition.pageCount
        if landAtEnd && total > 0 {
            self.currentPageIndex = total - 1
            self.pendingLandAtEnd = provider == nil
        } else {
            self.currentPageIndex = total > 0 ? min(max(initialPage, 0), total - 1) : 0
            self.pendingLandAtEnd = landAtEnd
        }

        super.init(nibName: nil, bundle: nil)

        rebuildSlots()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public var currentSnapshot: ReaderSnapshot {
        ReaderSnapshot(
            editionKey: currentEdition.key,
            editionLabel: currentEdition.label,
            currentPageIndex: currentPageIndex,
            totalPages: activePageCount,
            isSwappingEdition: isSwappingEdition,
            readingDirection: readingDirection,
            layoutMode: layoutMode,
            regroupBreakpoints: currentRegroupBreakpoints,
            slots: slots,
            landscapePages: currentLandscapePages
        )
    }

    private var activePageCount: Int {
        currentProvider?.pageCount ?? currentEdition.pageCount
    }

    private var currentLandscapePages: Set<Int> {
        landscapePagesByEdition[currentEdition.key] ?? []
    }

    private var currentRegroupBreakpoints: Set<Int> {
        regroupBreakpoints(forEditionKey: currentEdition.key)
    }

    private func regroupBreakpoints(forEditionKey editionKey: String) -> Set<Int> {
        if let saved = regroupBreakpointsByEdition[editionKey] {
            return saved
        }
        return defaultRegroupOffset ? [0] : []
    }

    public override var canBecomeFirstResponder: Bool {
        isActiveSession
    }

    public override var keyCommands: [UIKeyCommand]? {
        guard isActiveSession else { return nil }
        return [
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(handleRightArrowKey)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(handleLeftArrowKey)),
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(handleNextPageKey)),
            UIKeyCommand(input: UIKeyCommand.inputPageDown, modifierFlags: [], action: #selector(handleNextPageKey)),
            UIKeyCommand(input: UIKeyCommand.inputPageUp, modifierFlags: [], action: #selector(handlePreviousPageKey)),
        ]
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        configureFlowLayout(for: layoutMode)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)

        emptyStateLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(emptyStateLabel)

        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            emptyStateLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            emptyStateLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            emptyStateLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])

        let emptyTap = UITapGestureRecognizer(target: self, action: #selector(handleEmptyBackgroundTap))
        emptyStateLabel.isUserInteractionEnabled = true
        emptyStateLabel.addGestureRecognizer(emptyTap)

        let cache = prefetchCache
        let dimensionsHandler: PagePrefetchCache.DimensionsHandler = { [weak self] key, width, height in
            Task { @MainActor in
                self?.recordPageDimensions(
                    width: width,
                    height: height,
                    editionKey: key.editionKey,
                    pageIndex: key.pageIndex
                )
            }
        }
        Task {
            await cache.setDimensionsHandler(dimensionsHandler)
        }

        updateEmptyStateVisibility()
        emitState()
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if isActiveSession {
            becomeFirstResponder()
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let boundsSize = collectionView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }

        if boundsSize != lastLayoutSize {
            lastLayoutSize = boundsSize
            isProgrammaticScroll = true
            defer { isProgrammaticScroll = false }

            flowLayout.invalidateLayout()
            collectionView.layoutIfNeeded()

            if !hasPerformedInitialScroll {
                hasPerformedInitialScroll = true
                isAwaitingInitialScrollPosition = false
                scrollToSlotContaining(pageIndex: currentPageIndex, animated: false)
                collectionView.layoutIfNeeded()
                let suppressed = suppressedInitialIndexPaths
                suppressedInitialIndexPaths.removeAll()
                if !suppressed.isEmpty {
                    let itemCount = collectionView.numberOfItems(inSection: 0)
                    let visiblePaths = Set(collectionView.indexPathsForVisibleItems)
                    let targetDisplayIndex: Int? = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots).map {
                        SpreadLayoutCalculator.displayIndex(
                            forSlot: $0,
                            slotCount: slots.count,
                            direction: readingDirection,
                            mode: layoutMode
                        )
                    }
                    let validToReload = Array(suppressed.filter { indexPath in
                        guard indexPath.section == 0, indexPath.item < itemCount else { return false }
                        if visiblePaths.contains(indexPath) { return true }
                        if let targetDisplayIndex, abs(indexPath.item - targetDisplayIndex) <= 1 { return true }
                        return false
                    })
                    if !validToReload.isEmpty {
                        UIView.performWithoutAnimation {
                            collectionView.reloadItems(at: validToReload)
                            collectionView.layoutIfNeeded()
                            scrollToSlotContaining(pageIndex: currentPageIndex, animated: false)
                        }
                    }
                }
                prefetchAroundCurrentPage()
                notifyFirstContentReadyIfNeeded()
            } else {
                scrollToSlotContaining(pageIndex: currentPageIndex, animated: false)
            }
        }
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || isMovingFromParent {
            cancelAllWork()
        }
    }

    // MARK: - Public Controls & Lifecycle

    /// Updates mutable external configuration forwarded from SwiftUI (`updateUIViewController`).
    public func updateConfiguration(
        editions: [Edition],
        workDetail: TaiyakuWorkDetail?,
        providerFactory: @escaping @MainActor (Edition) -> (any PageProvider)?,
        editionMapper: EditionPageMapper?,
        onProgressChange: (@MainActor (ReadingProgress) -> Void)?,
        onRegroupBreakpointsChange: (@MainActor (_ editionKey: String, _ breakpoints: Set<Int>) -> Void)? = nil
    ) {
        self.editions = editions
        self.workDetail = workDetail
        self.providerFactory = providerFactory
        self.editionMapper = editionMapper ?? ReaderEditionMapping.makeMapper(
            detail: workDetail,
            editions: editions
        )
        self.onProgressChange = onProgressChange
        self.onRegroupBreakpointsChange = onRegroupBreakpointsChange

        var activeLandscapeUpdated = false
        if let workDetail {
            for (key, sidecarEdition) in workDetail.editions where !sidecarEdition.spreads.isEmpty {
                let existing = landscapePagesByEdition[key] ?? []
                let merged = existing.union(sidecarEdition.spreads)
                if merged.count != existing.count {
                    landscapePagesByEdition[key] = merged
                    if key == currentEdition.key {
                        activeLandscapeUpdated = true
                    }
                }
            }
        }

        if let refreshedEdition = editions.first(where: { $0.key == currentEdition.key }) {
            currentEdition = refreshedEdition
        }

        if currentProvider == nil, let resolvedProvider = providerFactory(currentEdition) {
            currentProvider = resolvedProvider
            let total = resolvedProvider.pageCount
            if total > 0 {
                if pendingLandAtEnd {
                    currentPageIndex = total - 1
                    pendingLandAtEnd = false
                } else {
                    currentPageIndex = min(max(currentPageIndex, 0), total - 1)
                }
            }
            rebuildSlots()
            updateEmptyStateVisibility()
            reloadKeepingCurrentPage()
            prefetchAroundCurrentPage()
            emitState()
        } else if activeLandscapeUpdated {
            if layoutMode == .doubleSpread {
                rebuildSlots()
                reloadKeepingCurrentPage()
            }
            emitState()
        }
    }

    /// Applies a remote-reconciled edition and page index before user interaction without
    /// emitting a progress write back to the server.
    public func applyReconciledPosition(editionKey: String, pageIndex: Int, landAtEnd: Bool = false) {
        if editionKey != currentEdition.key,
           let targetEdition = editions.first(where: { $0.key == editionKey })
        {
            cancelCellLoadTasks()
            currentEdition = targetEdition
            currentProvider = providerFactory(targetEdition)
        }

        let total = activePageCount
        if landAtEnd && total > 0 {
            currentPageIndex = total - 1
            pendingLandAtEnd = currentProvider == nil
        } else {
            let clamped = total > 0 ? min(max(pageIndex, 0), total - 1) : 0
            currentPageIndex = clamped
            pendingLandAtEnd = landAtEnd
        }
        rebuildSlots()
        updateEmptyStateVisibility()
        reloadKeepingCurrentPage()
        prefetchAroundCurrentPage()
        emitState()
    }

    /// Cancels all in-flight edition swaps, cell loads, and cached decode/prefetch tasks.
    public func cancelAllWork() {
        swapTask?.cancel()
        swapTask = nil
        cancelCellLoadTasks()
        let cache = prefetchCache
        Task {
            await cache.setDimensionsHandler(nil)
            await cache.cancelAll()
        }
    }

    public func jumpToPage(_ pageIndex: Int, animated: Bool = false) {
        pendingLandAtEnd = false
        let total = activePageCount
        guard total > 0 else { return }
        let clamped = min(max(pageIndex, 0), total - 1)
        currentPageIndex = clamped
        scrollToSlotContaining(pageIndex: clamped, animated: animated)
        prefetchAroundCurrentPage()
        emitState()
        emitProgress()
    }

    public func stepForward() {
        stepForward(
            animated: PageTurnAnimationPolicy.shouldAnimatePageTurn(instantPageTurns: instantPageTurns),
            interaction: .keyboard
        )
    }

    public func stepForward(
        animated: Bool,
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap
    ) {
        pendingLandAtEnd = false
        guard !slots.isEmpty else { return }
        let currentSlot = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots) ?? 0
        if currentSlot == slots.count - 1 {
            notifyBoundary(.next, anchor: anchor, interaction: interaction)
            return
        }
        let nextSlot = min(currentSlot + 1, slots.count - 1)
        guard nextSlot != currentSlot else { return }
        navigateToSlot(nextSlot, animated: animated)
    }

    public func stepBackward() {
        stepBackward(
            animated: PageTurnAnimationPolicy.shouldAnimatePageTurn(instantPageTurns: instantPageTurns),
            interaction: .keyboard
        )
    }

    public func stepBackward(
        animated: Bool,
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap
    ) {
        pendingLandAtEnd = false
        guard !slots.isEmpty else { return }
        let currentSlot = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots) ?? 0
        if currentSlot == 0 {
            notifyBoundary(.previous, anchor: anchor, interaction: interaction)
            return
        }
        let prevSlot = max(currentSlot - 1, 0)
        guard prevSlot != currentSlot else { return }
        navigateToSlot(prevSlot, animated: animated)
    }

    public func setReadingDirection(_ direction: ReadingDirection) {
        guard readingDirection != direction else { return }
        readingDirection = direction
        reloadKeepingCurrentPage()
        emitState()
    }

    public func setLayoutMode(_ mode: PageLayoutMode) {
        guard layoutMode != mode else { return }
        layoutMode = mode
        configureFlowLayout(for: mode)
        rebuildSlots()
        reloadKeepingCurrentPage()
        prefetchAroundCurrentPage()
        emitState()
    }

    public func setRegroupBreakpoints(_ breakpoints: Set<Int>) {
        let cleaned = Set(breakpoints.filter { $0 >= 0 })
        let editionKey = currentEdition.key
        guard currentRegroupBreakpoints != cleaned || regroupBreakpointsByEdition[editionKey] == nil else {
            return
        }
        regroupBreakpointsByEdition[editionKey] = cleaned
        if layoutMode == .doubleSpread {
            rebuildSlots()
            reloadKeepingCurrentPage()
            prefetchAroundCurrentPage()
        }
        emitState()
        onRegroupBreakpointsChange?(editionKey, cleaned)
    }

    public func toggleRegroup(at pageIndex: Int? = nil) {
        let targetPage = pageIndex ?? currentPageIndex
        let next = SpreadLayoutCalculator.toggleRegroup(
            at: targetPage,
            pageCount: activePageCount,
            landscapePages: currentLandscapePages,
            currentBreakpoints: currentRegroupBreakpoints
        )
        guard next != currentRegroupBreakpoints else { return }
        setRegroupBreakpoints(next)
    }

    public func clearRegroupBreakpoint(at pageIndex: Int) {
        var updated = currentRegroupBreakpoints
        guard updated.remove(pageIndex) != nil else { return }
        let normalized = SpreadLayoutCalculator.normalizeBreakpoints(
            updated,
            pageCount: activePageCount,
            landscapePages: currentLandscapePages
        )
        setRegroupBreakpoints(normalized)
    }

    public func resetAllRegroupBreakpoints() {
        setRegroupBreakpoints([])
    }

    public func setRegroupOffset(_ regroup: Bool) {
        var updated = currentRegroupBreakpoints
        if regroup {
            updated.insert(0)
            updated.remove(1)
        } else {
            updated.remove(0)
        }
        let normalized = SpreadLayoutCalculator.normalizeBreakpoints(
            updated,
            pageCount: activePageCount,
            landscapePages: currentLandscapePages
        )
        setRegroupBreakpoints(normalized)
    }

    /// Hot-swaps to another edition while holding the outgoing page on screen until the
    /// mapped incoming target page has finished decoding (decode gate).
    public func switchEdition(to editionKey: String) {
        if editionKey == currentEdition.key {
            swapTask?.cancel()
            swapTask = nil
            if isSwappingEdition {
                isSwappingEdition = false
                emitState()
            }
            return
        }

        guard let targetEdition = editions.first(where: { $0.key == editionKey }) else {
            onNotice?("Selected edition is unavailable.")
            return
        }

        guard let targetProvider = providerFactory(targetEdition) else {
            onNotice?("'\(targetEdition.label)' is not available offline.")
            return
        }

        let targetPageCount = targetProvider.pageCount
        guard targetPageCount > 0 else {
            onNotice?("'\(targetEdition.label)' has no readable pages.")
            return
        }

        let mappedPage = editionMapper(currentEdition.key, currentPageIndex, targetEdition.key)
        let clampedTargetPage = min(max(mappedPage, 0), targetPageCount - 1)

        swapTask?.cancel()
        isSwappingEdition = true
        emitState()

        let activeMode = layoutMode
        let targetBreakpoints = regroupBreakpoints(forEditionKey: targetEdition.key)
        let seededLandscape = landscapePagesByEdition[targetEdition.key, default: []]
            .union(workDetail?.editions[targetEdition.key]?.spreads ?? [])

        swapTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let primaryImage = try await self.prefetchCache.image(
                    for: clampedTargetPage,
                    editionKey: targetEdition.key,
                    provider: targetProvider,
                    priority: .userInitiated
                )
                try Task.checkCancellation()

                var candidateLandscape = seededLandscape
                if SpreadLayoutCalculator.isLandscape(
                    width: Int(primaryImage.size.width),
                    height: Int(primaryImage.size.height)
                ) {
                    candidateLandscape.insert(clampedTargetPage)
                }

                let candidateSlots = SpreadLayoutCalculator.buildSlots(
                    pageCount: targetPageCount,
                    landscapePages: candidateLandscape,
                    mode: activeMode,
                    regroupBreakpoints: targetBreakpoints
                )

                // If the destination slot is a dual-page pair, decode the companion page before
                // committing the swap so both halves appear together without a half-blank flash.
                if let targetSlotIndex = SpreadLayoutCalculator.slotIndex(forPage: clampedTargetPage, in: candidateSlots),
                   case let .pair(leading, trailing) = candidateSlots[targetSlotIndex]
                {
                    let companion = leading == clampedTargetPage ? trailing : leading
                    if let companionImage = try? await self.prefetchCache.image(
                        for: companion,
                        editionKey: targetEdition.key,
                        provider: targetProvider,
                        priority: .userInitiated
                    ) {
                        if SpreadLayoutCalculator.isLandscape(
                            width: Int(companionImage.size.width),
                            height: Int(companionImage.size.height)
                        ) {
                            candidateLandscape.insert(companion)
                        }
                    }
                    try Task.checkCancellation()
                }

                let mergedLandscape = self.landscapePagesByEdition[targetEdition.key, default: []]
                    .union(candidateLandscape)
                let finalBreakpoints = self.regroupBreakpoints(forEditionKey: targetEdition.key)
                let finalSlots = SpreadLayoutCalculator.buildSlots(
                    pageCount: targetPageCount,
                    landscapePages: mergedLandscape,
                    mode: self.layoutMode,
                    regroupBreakpoints: finalBreakpoints
                )

                self.commitEditionSwap(
                    edition: targetEdition,
                    provider: targetProvider,
                    targetPage: clampedTargetPage,
                    landscapePages: mergedLandscape,
                    slots: finalSlots,
                    primaryAspectRatio: Self.aspectRatio(for: primaryImage)
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.isSwappingEdition = false
                self.emitState()
                self.onNotice?(
                    "Could not load '\(targetEdition.label)'. Check your connection or download it for offline reading."
                )
            }
        }
    }

    // MARK: - Private Helpers

    private func commitEditionSwap(
        edition: Edition,
        provider: any PageProvider,
        targetPage: Int,
        landscapePages: Set<Int>,
        slots: [PageSlot],
        primaryAspectRatio: CGFloat?
    ) {
        cancelCellLoadTasks()
        currentEdition = edition
        currentProvider = provider
        landscapePagesByEdition[edition.key] = landscapePages
        self.slots = slots
        currentPageIndex = targetPage
        isSwappingEdition = false

        if let ratio = primaryAspectRatio {
            pageAspectRatios[edition.key, default: [:]][targetPage] = ratio
        }

        updateEmptyStateVisibility()
        UIView.performWithoutAnimation {
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            scrollToSlotContaining(pageIndex: targetPage, animated: false)
        }

        prefetchAroundCurrentPage()
        emitState()
        emitProgress()
    }

    private func configureFlowLayout(for mode: PageLayoutMode) {
        flowLayout.minimumInteritemSpacing = 0
        flowLayout.sectionInset = .zero
        switch mode {
        case .single, .doubleSpread:
            flowLayout.scrollDirection = .horizontal
            flowLayout.minimumLineSpacing = 0
            collectionView.isPagingEnabled = true
            collectionView.alwaysBounceHorizontal = true
            collectionView.alwaysBounceVertical = false
        case .vertical:
            flowLayout.scrollDirection = .vertical
            flowLayout.minimumLineSpacing = 4
            collectionView.isPagingEnabled = false
            collectionView.alwaysBounceHorizontal = false
            collectionView.alwaysBounceVertical = true
        }
    }

    private func rebuildSlots() {
        slots = SpreadLayoutCalculator.buildSlots(
            pageCount: activePageCount,
            landscapePages: currentLandscapePages,
            mode: layoutMode,
            regroupBreakpoints: currentRegroupBreakpoints
        )
    }

    private func reloadKeepingCurrentPage() {
        cancelCellLoadTasks()
        settledInitialSlotPages.removeAll()
        isProgrammaticScroll = true
        defer { isProgrammaticScroll = false }
        UIView.performWithoutAnimation {
            flowLayout.invalidateLayout()
            collectionView.reloadData()
            collectionView.layoutIfNeeded()
            scrollToSlotContaining(pageIndex: currentPageIndex, animated: false)
        }
    }

    private func navigateToSlot(_ slotIndex: Int, animated: Bool) {
        guard slots.indices.contains(slotIndex) else { return }
        currentPageIndex = slots[slotIndex].primaryPageIndex
        let displayIdx = SpreadLayoutCalculator.displayIndex(
            forSlot: slotIndex,
            slotCount: slots.count,
            direction: readingDirection,
            mode: layoutMode
        )
        scrollToDisplayIndex(displayIdx, animated: animated)
        prefetchAroundCurrentPage()
        emitState()
        emitProgress()
    }

    private func scrollToSlotContaining(pageIndex: Int, animated: Bool) {
        guard !slots.isEmpty else { return }
        let slotIdx = SpreadLayoutCalculator.slotIndex(forPage: pageIndex, in: slots) ?? 0
        let displayIdx = SpreadLayoutCalculator.displayIndex(
            forSlot: slotIdx,
            slotCount: slots.count,
            direction: readingDirection,
            mode: layoutMode
        )
        scrollToDisplayIndex(displayIdx, animated: animated)
    }

    private func scrollToDisplayIndex(_ displayIndex: Int, animated: Bool) {
        guard displayIndex >= 0, displayIndex < slots.count else { return }
        let indexPath = IndexPath(item: displayIndex, section: 0)
        isProgrammaticScroll = true
        defer { isProgrammaticScroll = false }

        switch layoutMode {
        case .single, .doubleSpread:
            let pageWidth = collectionView.bounds.width
            guard pageWidth > 0 else { return }
            let targetOffset = CGPoint(x: CGFloat(displayIndex) * pageWidth, y: 0)
            collectionView.setContentOffset(targetOffset, animated: animated)
        case .vertical:
            collectionView.scrollToItem(at: indexPath, at: .top, animated: animated)
        }
    }

    private func handleTap(normalizedX: CGFloat, anchor: VolumeBoundaryAnchor? = nil) {
        let animated = PageTurnAnimationPolicy.shouldAnimatePageTurn(instantPageTurns: instantPageTurns)
        let x = Double(normalizedX)
        if x < ReaderTapZone.leadingEdgeThreshold {
            switch layoutMode {
            case .vertical:
                stepBackward(animated: animated, anchor: anchor, interaction: .tap)
            case .single, .doubleSpread:
                if readingDirection == .rtl {
                    stepForward(animated: animated, anchor: anchor, interaction: .tap)
                } else {
                    stepBackward(animated: animated, anchor: anchor, interaction: .tap)
                }
            }
        } else if x > ReaderTapZone.trailingEdgeThreshold {
            switch layoutMode {
            case .vertical:
                stepForward(animated: animated, anchor: anchor, interaction: .tap)
            case .single, .doubleSpread:
                if readingDirection == .rtl {
                    stepBackward(animated: animated, anchor: anchor, interaction: .tap)
                } else {
                    stepForward(animated: animated, anchor: anchor, interaction: .tap)
                }
            }
        } else {
            onToggleHUD?()
        }
    }

    private func notifyBoundary(
        _ direction: VolumeBoundaryDirection,
        anchor: VolumeBoundaryAnchor?,
        interaction: VolumeBoundaryInteraction
    ) {
        if let onReachVolumeBoundary {
            onReachVolumeBoundary(direction, anchor, interaction)
        } else if direction == .next {
            onReachEndOfVolume?()
        }
    }

    private func notifyFirstContentReadyIfNeeded() {
        guard !hasReportedFirstContentReady, hasPerformedInitialScroll else { return }
        if currentProvider == nil || activePageCount == 0 {
            fireFirstContentReadyOnce()
            return
        }
        guard let activeSlotIdx = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots),
              slots.indices.contains(activeSlotIdx)
        else {
            return
        }
        let requiredPages = slots[activeSlotIdx].pageIndices
        guard !requiredPages.isEmpty,
              requiredPages.allSatisfy({ settledInitialSlotPages.contains($0) })
        else {
            return
        }
        fireFirstContentReadyOnce()
    }

    private func fireFirstContentReadyOnce() {
        guard !hasReportedFirstContentReady else { return }
        hasReportedFirstContentReady = true
        DispatchQueue.main.async { [weak self] in
            self?.onFirstContentReady?()
        }
    }

    private func normalizedAnchor(forPointInView point: CGPoint) -> VolumeBoundaryAnchor? {
        let width = view.bounds.width
        let height = view.bounds.height
        guard width > 0, height > 0 else { return nil }
        return VolumeBoundaryAnchor(
            normalizedX: Double(point.x / width),
            normalizedY: Double(point.y / height)
        )
    }

    private func recordDragTouchLocation(from scrollView: UIScrollView) {
        let pan = scrollView.panGestureRecognizer
        guard pan.numberOfTouches > 0 else { return }
        lastDragTouchPointInView = pan.location(in: view)
    }

    private func dragReleaseAnchor(from scrollView: UIScrollView) -> VolumeBoundaryAnchor? {
        let pan = scrollView.panGestureRecognizer
        if pan.numberOfTouches > 0 {
            let point = pan.location(in: view)
            lastDragTouchPointInView = point
            return normalizedAnchor(forPointInView: point)
        }
        if let lastDragTouchPointInView {
            return normalizedAnchor(forPointInView: lastDragTouchPointInView)
        }
        guard pan.state == .changed || pan.state == .ended else {
            return nil
        }
        return normalizedAnchor(forPointInView: pan.location(in: view))
    }

    @objc private func handleEmptyBackgroundTap() {
        onToggleHUD?()
    }

    @objc private func handleLeftArrowKey() {
        performKeyboardNavigation(.leftArrow)
    }

    @objc private func handleRightArrowKey() {
        performKeyboardNavigation(.rightArrow)
    }

    @objc private func handleNextPageKey() {
        performKeyboardNavigation(.space)
    }

    @objc private func handlePreviousPageKey() {
        performKeyboardNavigation(.pageUp)
    }

    private func performKeyboardNavigation(_ key: MangaNavigationKey) {
        switch MangaKeyboardNavigationPolicy.step(
            for: key,
            readingDirection: readingDirection,
            layoutMode: layoutMode
        ) {
        case .forward:
            stepForward()
        case .backward:
            stepBackward()
        }
    }

    private func prefetchAroundCurrentPage(additionalPages: [Int] = []) {
        guard let provider = currentProvider, activePageCount > 0 else { return }
        let editionKey = currentEdition.key
        let centerPage = currentPageIndex
        let total = activePageCount
        let cache = prefetchCache
        Task {
            await cache.prefetch(
                around: centerPage,
                pageCount: total,
                editionKey: editionKey,
                provider: provider,
                additionalPages: additionalPages
            )
        }
    }

    private func recordDecodedImageMetrics(_ image: UIImage, editionKey: String, pageIndex: Int) {
        let width: Int
        let height: Int
        if let cgImage = image.cgImage {
            width = cgImage.width
            height = cgImage.height
        } else {
            width = Int((image.size.width * image.scale).rounded())
            height = Int((image.size.height * image.scale).rounded())
        }
        recordPageDimensions(width: width, height: height, editionKey: editionKey, pageIndex: pageIndex)
    }

    private func recordPageDimensions(width: Int, height: Int, editionKey: String, pageIndex: Int) {
        guard width > 0, height > 0 else { return }

        let ratio = CGFloat(width) / CGFloat(height)
        let previousRatio = pageAspectRatios[editionKey]?[pageIndex]
        pageAspectRatios[editionKey, default: [:]][pageIndex] = ratio
        if editionKey == currentEdition.key, layoutMode == .vertical, previousRatio == nil {
            flowLayout.invalidateLayout()
        }

        if SpreadLayoutCalculator.isLandscape(width: width, height: height) {
            let inserted = landscapePagesByEdition[editionKey, default: []].insert(pageIndex).inserted
            if inserted, editionKey == currentEdition.key {
                if layoutMode == .doubleSpread {
                    rebuildSlots()
                    reloadKeepingCurrentPage()
                }
                emitState()
            }
        }
    }

    private static func aspectRatio(for image: UIImage) -> CGFloat? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        return image.size.width / image.size.height
    }

    private func updateSettledPageFromScroll() {
        guard !isProgrammaticScroll, !slots.isEmpty else { return }

        let resolvedSlotIndex: Int?
        switch layoutMode {
        case .single, .doubleSpread:
            let pageWidth = collectionView.bounds.width
            guard pageWidth > 0 else { return }
            let rawDisplay = Int((collectionView.contentOffset.x / pageWidth).rounded())
            let clampedDisplay = min(max(rawDisplay, 0), slots.count - 1)
            resolvedSlotIndex = SpreadLayoutCalculator.slotIndex(
                forDisplayIndex: clampedDisplay,
                slotCount: slots.count,
                direction: readingDirection,
                mode: layoutMode
            )

        case .vertical:
            let centerPoint = CGPoint(
                x: collectionView.bounds.midX,
                y: collectionView.contentOffset.y + collectionView.bounds.height * 0.5
            )
            if let indexPath = collectionView.indexPathForItem(at: centerPoint) {
                resolvedSlotIndex = indexPath.item
            } else if let visible = collectionView.indexPathsForVisibleItems.sorted().first {
                resolvedSlotIndex = visible.item
            } else {
                resolvedSlotIndex = nil
            }
        }

        guard let slotIdx = resolvedSlotIndex, slots.indices.contains(slotIdx) else { return }
        let newPage = slots[slotIdx].primaryPageIndex
        guard newPage != currentPageIndex else { return }
        currentPageIndex = newPage
        prefetchAroundCurrentPage()
        emitState()
        emitProgress()
    }

    private func updateEmptyStateVisibility() {
        if currentProvider == nil {
            emptyStateLabel.text = "'\(currentEdition.label)' is not available offline."
            emptyStateLabel.isHidden = false
        } else if activePageCount == 0 {
            emptyStateLabel.text = "No pages found in '\(currentEdition.label)'."
            emptyStateLabel.isHidden = false
        } else {
            emptyStateLabel.isHidden = true
        }
    }

    private func cancelCellLoadTasks() {
        cellLoadTasks.cancelAll()
    }

    private func emitState() {
        onStateChange?(currentSnapshot)
    }

    private func emitProgress() {
        let total = activePageCount
        guard total > 0 else { return }
        let completed = SpreadLayoutCalculator.isCompleted(
            pageIndex: currentPageIndex,
            pageCount: total,
            in: slots
        )
        let progress = ReadingProgress(
            volumeID: volume.id,
            editionKey: currentEdition.key,
            pageIndex: currentPageIndex,
            totalPages: total,
            isCompleted: completed,
            updatedAt: Date()
        )
        onProgressChange?(progress)
    }
}

// MARK: - UICollectionViewDataSource & Prefetching

extension MangaReaderViewController: UICollectionViewDataSource, UICollectionViewDataSourcePrefetching {
    public func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        currentProvider == nil ? 0 : slots.count
    }

    public func collectionView(
        _ collectionView: UICollectionView,
        cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        guard let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: MangaPageCell.reuseIdentifier,
            for: indexPath
        ) as? MangaPageCell else {
            return UICollectionViewCell()
        }

        let slotIndex = SpreadLayoutCalculator.slotIndex(
            forDisplayIndex: indexPath.item,
            slotCount: slots.count,
            direction: readingDirection,
            mode: layoutMode
        )
        let slot = slots[slotIndex]
        let editionKey = currentEdition.key

        if isAwaitingInitialScrollPosition && !slot.pageIndices.contains(currentPageIndex) {
            suppressedInitialIndexPaths.insert(indexPath)
            cell.onSingleTapPoint = nil
            cell.configure(
                slot: slot,
                readingDirection: readingDirection,
                leadingImage: nil,
                trailingImage: nil
            )
            return cell
        }

        let leadingImage: UIImage?
        let trailingImage: UIImage?
        var cachedHitsToInspect: [(Int, UIImage)] = []
        switch slot {
        case let .single(page):
            leadingImage = prefetchCache.cachedImage(editionKey: editionKey, pageIndex: page)
            trailingImage = nil
            if let leadingImage {
                settledInitialSlotPages.insert(page)
                if pageAspectRatios[editionKey]?[page] == nil {
                    cachedHitsToInspect.append((page, leadingImage))
                }
            }
        case let .pair(leading, trailing):
            leadingImage = prefetchCache.cachedImage(editionKey: editionKey, pageIndex: leading)
            trailingImage = prefetchCache.cachedImage(editionKey: editionKey, pageIndex: trailing)
            if let leadingImage {
                settledInitialSlotPages.insert(leading)
                if pageAspectRatios[editionKey]?[leading] == nil {
                    cachedHitsToInspect.append((leading, leadingImage))
                }
            }
            if let trailingImage {
                settledInitialSlotPages.insert(trailing)
                if pageAspectRatios[editionKey]?[trailing] == nil {
                    cachedHitsToInspect.append((trailing, trailingImage))
                }
            }
        }

        // Defer metrics recording for pre-cached hits so slot rebuilds never re-enter cellForItemAt.
        if !cachedHitsToInspect.isEmpty || (leadingImage != nil || trailingImage != nil) {
            Task { @MainActor [weak self] in
                for (page, image) in cachedHitsToInspect {
                    self?.recordDecodedImageMetrics(image, editionKey: editionKey, pageIndex: page)
                }
                self?.notifyFirstContentReadyIfNeeded()
            }
        }

        let token = cell.configure(
            slot: slot,
            readingDirection: readingDirection,
            leadingImage: leadingImage,
            trailingImage: trailingImage
        )
        if leadingImage != nil || trailingImage != nil {
            initialLoadTracker.markPageRendered()
        }
        cell.onSingleTapPoint = { [weak self, weak cell] normalizedX, locationInCell in
            guard let self else { return }
            let anchor = cell.flatMap { self.normalizedAnchor(forPointInView: $0.convert(locationInCell, to: self.view)) }
            self.handleTap(normalizedX: normalizedX, anchor: anchor)
        }

        let missingPages = slot.pageIndices.filter { page in
            prefetchCache.cachedImage(editionKey: editionKey, pageIndex: page) == nil
        }

        cellLoadTasks.cancel(for: indexPath)
        if !missingPages.isEmpty, let provider = currentProvider {
            let cache = prefetchCache
            let loadTask = Task { @MainActor [weak self, weak cell] in
                defer {
                    self?.cellLoadTasks.completeIfMatching(for: indexPath, token: token)
                }
                await withTaskGroup(of: (Int, Result<UIImage, Error>).self) { group in
                    for page in missingPages {
                        group.addTask {
                            do {
                                let image = try await cache.image(
                                    for: page,
                                    editionKey: editionKey,
                                    provider: provider,
                                    priority: .userInitiated
                                )
                                return (page, .success(image))
                            } catch {
                                return (page, .failure(error))
                            }
                        }
                    }

                    for await (page, result) in group {
                        guard !Task.isCancelled else { return }
                        switch result {
                        case let .success(image):
                            self?.initialLoadTracker.markPageRendered()
                            self?.settledInitialSlotPages.insert(page)
                            cell?.applyImage(image, forPage: page, expectedToken: token)
                            self?.recordDecodedImageMetrics(image, editionKey: editionKey, pageIndex: page)
                            self?.notifyFirstContentReadyIfNeeded()
                        case let .failure(error):
                            let isCancellation = error is CancellationError
                                || (error as? URLError)?.code == .cancelled
                            if !isCancellation {
                                cell?.showError("Unable to load page \(page + 1).", expectedToken: token)
                            }
                            if let self,
                               let onInitialPageLoadFailure = self.onInitialPageLoadFailure,
                               let failureMessage = self.initialLoadTracker.failureMessageIfInitialLoad(
                                   failedPage: page,
                                   currentPageIndex: self.currentPageIndex,
                                   isCancellation: isCancellation
                               )
                            {
                                onInitialPageLoadFailure(failureMessage)
                            } else if let self, !isCancellation, !self.initialLoadTracker.didReportInitialLoadFailure {
                                self.settledInitialSlotPages.insert(page)
                                self.notifyFirstContentReadyIfNeeded()
                            }
                        }
                    }
                }
            }
            cellLoadTasks.register(for: indexPath, token: token, task: loadTask)
        }

        return cell
    }

    public func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard currentProvider != nil, !slots.isEmpty else { return }
        var extraPages: [Int] = []
        extraPages.reserveCapacity(indexPaths.count * 2)
        for indexPath in indexPaths {
            let slotIdx = SpreadLayoutCalculator.slotIndex(
                forDisplayIndex: indexPath.item,
                slotCount: slots.count,
                direction: readingDirection,
                mode: layoutMode
            )
            guard slots.indices.contains(slotIdx) else { continue }
            extraPages.append(contentsOf: slots[slotIdx].pageIndices)
        }
        guard !extraPages.isEmpty else { return }
        // Keep currentPageIndex as the sole cancellation window anchor while warming requested items.
        prefetchAroundCurrentPage(additionalPages: extraPages)
    }
}

// MARK: - UICollectionViewDelegateFlowLayout

extension MangaReaderViewController: UICollectionViewDelegateFlowLayout {
    public func collectionView(
        _ collectionView: UICollectionView,
        layout collectionViewLayout: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath
    ) -> CGSize {
        let boundsSize = collectionView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return .zero }

        switch layoutMode {
        case .single, .doubleSpread:
            return boundsSize

        case .vertical:
            let slotIndex = SpreadLayoutCalculator.slotIndex(
                forDisplayIndex: indexPath.item,
                slotCount: slots.count,
                direction: readingDirection,
                mode: layoutMode
            )
            let pageIndex = slots.indices.contains(slotIndex) ? slots[slotIndex].primaryPageIndex : indexPath.item
            if let ratio = pageAspectRatios[currentEdition.key]?[pageIndex], ratio > 0 {
                return CGSize(width: boundsSize.width, height: max(boundsSize.width / ratio, 120))
            }
            if let cached = prefetchCache.cachedImage(editionKey: currentEdition.key, pageIndex: pageIndex),
               let ratio = Self.aspectRatio(for: cached), ratio > 0
            {
                return CGSize(width: boundsSize.width, height: max(boundsSize.width / ratio, 120))
            }
            return CGSize(width: boundsSize.width, height: boundsSize.width * 1.45)
        }
    }

    public func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        if let mangaCell = cell as? MangaPageCell {
            cellLoadTasks.cancelIfMatching(for: indexPath, token: mangaCell.configurationToken)
            mangaCell.resetZoom(animated: false)
        }
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        pendingLandAtEnd = false
        lastDragTouchPointInView = nil
        recordDragTouchLocation(from: scrollView)
        guard scrollView === collectionView,
              currentProvider != nil,
              !slots.isEmpty
        else {
            dragStartWasAtEnd = false
            dragStartWasAtStart = false
            return
        }

        switch layoutMode {
        case .single, .doubleSpread:
            let currentSlot = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots) ?? 0
            dragStartWasAtEnd = ReaderEndBoundaryDetector.isAtHorizontalEnd(
                slotIndex: currentSlot,
                slotCount: slots.count
            )
            dragStartWasAtStart = ReaderEndBoundaryDetector.isAtHorizontalStart(
                slotIndex: currentSlot,
                slotCount: slots.count
            )
        case .vertical:
            guard scrollView.contentSize.height > 0 else {
                dragStartWasAtEnd = false
                dragStartWasAtStart = false
                return
            }
            dragStartWasAtEnd = ReaderEndBoundaryDetector.isAtVerticalBottom(
                contentOffsetY: Double(scrollView.contentOffset.y),
                viewportHeight: Double(scrollView.bounds.height),
                contentHeight: Double(scrollView.contentSize.height)
            )
            dragStartWasAtStart = ReaderEndBoundaryDetector.isAtVerticalTop(
                contentOffsetY: Double(scrollView.contentOffset.y),
                viewportHeight: Double(scrollView.bounds.height),
                contentHeight: Double(scrollView.contentSize.height)
            )
        }
    }

    public func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        let startedAtEnd = dragStartWasAtEnd
        let startedAtStart = dragStartWasAtStart
        dragStartWasAtEnd = false
        dragStartWasAtStart = false
        guard scrollView === collectionView,
              startedAtEnd || startedAtStart,
              currentProvider != nil,
              !slots.isEmpty
        else {
            return
        }

        let triggeredDirection: VolumeBoundaryDirection?
        switch layoutMode {
        case .single, .doubleSpread:
            guard scrollView.contentSize.width > 0 else { return }
            if ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                dragStartWasAtEnd: startedAtEnd,
                direction: readingDirection,
                contentOffsetX: Double(scrollView.contentOffset.x),
                viewportWidth: Double(scrollView.bounds.width),
                contentWidth: Double(scrollView.contentSize.width),
                velocityX: Double(velocity.x)
            ) {
                triggeredDirection = .next
            } else if ReaderEndBoundaryDetector.shouldTriggerHorizontalStart(
                dragStartWasAtStart: startedAtStart,
                direction: readingDirection,
                contentOffsetX: Double(scrollView.contentOffset.x),
                viewportWidth: Double(scrollView.bounds.width),
                contentWidth: Double(scrollView.contentSize.width),
                velocityX: Double(velocity.x)
            ) {
                triggeredDirection = .previous
            } else {
                triggeredDirection = nil
            }
        case .vertical:
            guard scrollView.contentSize.height > 0 else { return }
            if ReaderEndBoundaryDetector.shouldTriggerVerticalEnd(
                dragStartWasAtBottom: startedAtEnd,
                contentOffsetY: Double(scrollView.contentOffset.y),
                viewportHeight: Double(scrollView.bounds.height),
                contentHeight: Double(scrollView.contentSize.height)
            ) {
                triggeredDirection = .next
            } else if ReaderEndBoundaryDetector.shouldTriggerVerticalStart(
                dragStartWasAtTop: startedAtStart,
                contentOffsetY: Double(scrollView.contentOffset.y),
                viewportHeight: Double(scrollView.bounds.height),
                contentHeight: Double(scrollView.contentSize.height)
            ) {
                triggeredDirection = .previous
            } else {
                triggeredDirection = nil
            }
        }

        if let triggeredDirection {
            let releaseAnchor = dragReleaseAnchor(from: scrollView)
            Task { @MainActor [weak self] in
                self?.notifyBoundary(triggeredDirection, anchor: releaseAnchor, interaction: .swipe)
            }
        }
        lastDragTouchPointInView = nil
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView.isTracking {
            recordDragTouchLocation(from: scrollView)
        }
        if layoutMode == .vertical {
            updateSettledPageFromScroll()
        }
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        lastDragTouchPointInView = nil
        if !decelerate {
            updateSettledPageFromScroll()
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        updateSettledPageFromScroll()
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        updateSettledPageFromScroll()
    }
}
#endif
