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

    /// Cancels and removes tracked tasks whose keys satisfy `predicate`.
    public mutating func cancelAll(where predicate: (Key) -> Bool) {
        let matchingKeys = entries.keys.filter(predicate)
        for key in matchingKeys {
            entries.removeValue(forKey: key)?.task.cancel()
        }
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
            case .single, .doubleSpread, .compare:
                return readingDirection == .rtl ? .forward : .backward
            }
        case .rightArrow:
            switch layoutMode {
            case .vertical:
                return .forward
            case .single, .doubleSpread, .compare:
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
        currentPageIndex: Int
    ) -> String? {
        guard !hasRenderedAnyPage,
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
    public let preferredLayoutMode: PageLayoutMode
    public let layoutMode: PageLayoutMode
    public let companionEditionKey: String?
    public let companionEditionLabel: String?
    public let isCompareAvailable: Bool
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
        preferredLayoutMode: PageLayoutMode? = nil,
        layoutMode: PageLayoutMode = .single,
        companionEditionKey: String? = nil,
        companionEditionLabel: String? = nil,
        isCompareAvailable: Bool = false,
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
        self.preferredLayoutMode = preferredLayoutMode ?? layoutMode
        self.layoutMode = layoutMode
        self.companionEditionKey = companionEditionKey
        self.companionEditionLabel = companionEditionLabel
        self.isCompareAvailable = isCompareAvailable
        self.regroupBreakpoints = resolvedBreakpoints
        self.regroupOffset = resolvedBreakpoints.contains(0)
        self.slots = slots
        self.landscapePages = landscapePages
    }
}

/// What makes a page the reader's in vertical mode, besides being at the middle of the screen.
private enum VerticalHold {
    case none
    /// A jump or a step put the reader here, and they have not scrolled since, or not away from the bottom of the
    /// strip.
    case landing(VerticalStripPlace)
    /// The reader has begun to scroll, and the page they were on still has its claim.
    case page
}

/// Flow layout subclass that lets horizontal batch updates compensate `contentOffset` atomically
/// so the preserved visible cell never leaves the viewport during an RTL slot count change.
@MainActor
private final class MangaReaderFlowLayout: UICollectionViewFlowLayout {
    var pendingBatchUpdateContentOffset: CGPoint?

    override func targetContentOffset(forProposedContentOffset proposedContentOffset: CGPoint) -> CGPoint {
        if let target = pendingBatchUpdateContentOffset {
            return target
        }
        return super.targetContentOffset(forProposedContentOffset: proposedContentOffset)
    }

    /// Where the pages stood before a change of size, while they are laid out for the new one.
    ///
    /// A turn of the device animates that change, and a page beside the one being read has to move along with it.
    /// UIKit's own attributes would fade it where it stands at one of the sizes, over the page being read.
    var framesBeforeResize: [IndexPath: CGRect] = [:]

    override func initialLayoutAttributesForAppearingItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard let start = framesBeforeResize[indexPath],
              let attributes = layoutAttributesForItem(at: indexPath)?.copy() as? UICollectionViewLayoutAttributes,
              attributes.size.width > 0, attributes.size.height > 0
        else { return super.initialLayoutAttributesForAppearingItem(at: indexPath) }
        attributes.center = CGPoint(x: start.midX, y: start.midY)
        // Scaled rather than resized: a new cell has laid its page out for the new size already.
        attributes.transform = CGAffineTransform(
            scaleX: start.width / attributes.size.width,
            y: start.height / attributes.size.height
        )
        return attributes
    }

    override func finalLayoutAttributesForDisappearingItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard framesBeforeResize[indexPath] != nil else {
            return super.finalLayoutAttributesForDisappearingItem(at: indexPath)
        }
        return layoutAttributesForItem(at: indexPath)
    }
}

/// High-frame-rate UIKit manga reader supporting RTL/LTR horizontal paging, 2-page spreads
/// with regroup offset, continuous vertical scroll, ±3 background prefetching, and
/// decode-gated edition hot-swapping across mixed local/remote providers.
@MainActor
public final class MangaReaderViewController: UIViewController {
    private struct PageRetryKey: Hashable {
        let token: UUID
        let side: MangaPageSide
    }

    private let volume: Volume
    private var editions: [Edition]
    private var workDetail: TaiyakuWorkDetail?
    private var providerFactory: @MainActor (Edition) -> (any PageProvider)?
    private var editionMapper: EditionPageMapper
    private let prefetchCache: PagePrefetchCache

    private let flowLayout = MangaReaderFlowLayout()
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

    private var currentEdition: Edition {
        didSet {
            guard currentEdition.key != oldValue.key else { return }
            linedUpPage = nil
            noteChangeOfPlace()
        }
    }
    private var currentProvider: (any PageProvider)?
    private var currentPageIndex: Int {
        didSet {
            if currentPageIndex != oldValue { noteChangeOfPlace() }
        }
    }
    private var readingDirection: ReadingDirection
    private var preferredLayoutMode: PageLayoutMode
    private var layoutMode: PageLayoutMode {
        didSet {
            guard layoutMode != oldValue else { return }
            flipAnchor = nil
            linedUpPage = nil
            companionInView = nil
        }
    }
    private var viewportWidth: Double
    private var lastSyncedViewWidth: CGFloat = 0
    private var preferredCompanionEditionKey: String?
    private var companionEdition: Edition?
    private var companionProvider: (any PageProvider)?
    private let defaultRegroupOffset: Bool
    private var regroupBreakpointsByEdition: [String: Set<Int>]
    private var landscapePagesByEdition: [String: Set<Int>] = [:]
    private var pageAspectRatios: [String: [Int: CGFloat]] = [:]
    private var slots: [PageSlot] = [] {
        didSet { shownCompareTable = nil }
    }
    /// The compare table that `rebuildSlots()` made `slots` from, or `nil` when `slots` holds anything else.
    private var shownCompareTable: CompareTable?
    private(set) var slotRebuildCount = 0

    private var isSwappingEdition = false
    private var swapTask: Task<Void, Never>?
    private var cellLoadTasks = CellLoadTaskTracker<IndexPath>()
    private var pageRetryTasks = CellLoadTaskTracker<PageRetryKey>()
    private var lastLayoutSize: CGSize = .zero
    private var hasPerformedInitialScroll = false
    private var isAwaitingInitialScrollPosition = true
    private var suppressedInitialIndexPaths: Set<IndexPath> = []
    private var hasReportedFirstContentReady = false
    private var settledInitialSlotPages: Set<Int> = []
    /// Pages whose last load for a cell failed, or took too long. The other half of their pair does not wait for
    /// them again until they have loaded, since that can take a whole timeout.
    private var unreliablePages: Set<PageCacheKey> = []
    /// Read once, as the view loads.
    var notificationCenter: NotificationCenter = .default
    /// Over the pages turned to while they load. Without it an instant turn shows the black behind them, and the
    /// whole view flashes.
    private(set) var turnCover: TurnCoverView? {
        didSet {
            for cell in mangaCellsInView { cell.isCovered = turnCover != nil }
        }
    }
    private var isAppInBackground = false
    private var isProgrammaticScroll = false
    private var isUserScrollSessionActive = false
    private var isAnimatingHorizontalScroll = false
    private var hasPendingDoubleSpreadRelayout = false
    private var deferredDoubleSpreadRelayoutTask: Task<Void, Never>?
    private var isPreservingZoomDuringSlotUpdate = false
    private var verticalHold: VerticalHold = .none
    /// Set while an animated jump or step is on its way, when the offset is not yet where the reader is.
    private var isAnimatingToVerticalPlace = false
    private var needsVerticalRelayout = false
    private var verticalPlaceBeforeResize: VerticalStripPlace?
    /// The first page the reader came to by its top edge. Those before it they came to from below.
    private var firstVerticalItemFromAbove = 0
    /// Items the vertical strip is laid out for without knowing their height.
    private var itemsWithGuessedHeight: Set<Int> = []
    /// Set when a step has reached a page with the heights ahead still guessed, so that whether it also
    /// reached the end of the volume is not known yet.
    private var isEndOfVolumeOpen = false
    /// Set when loading, not the reader, changed which page is theirs. Their next movement saves it.
    private var isCurrentPageUnsaved = false
    private var turnClock = ReaderTurnClock()
    private var singlePageCompletion = SinglePageComicCompletionTracker()
    /// When the gesture that led to the current page began, which the page is reported with. The report can
    /// wait for loading, or for a later gesture that turns no page.
    private var currentPageBegan: TimeInterval = 0
    private let touchDownRecorder = TouchDownRecorder()
    private var dragStartWasAtEnd = false
    private var dragStartWasAtStart = false
    private var lastDragTouchPointInView: CGPoint?
    private struct PendingPrefetchRequest {
        let centerPage: Int
        let priorityPages: [Int]
        let pageCount: Int
        let editionKey: String
        let provider: any PageProvider
        let additionalPages: [Int]
        let companion: ComparePrefetchWindow?
    }

    private var isReportingPagesOnScreen = false
    private var latestPrefetchRequest: PendingPrefetchRequest?
    private var isDispatchingPrefetch = false
    private var pendingLandAtEnd: Bool
    private var initialLoadTracker = InitialPageLoadFailureTracker()

    // Lining up two editions: docs/superpowers/specs/2026-12-21-page-matching-design.md.

    /// The page read before the flips in Single that led here, or `nil` when the page in view is the one read.
    private(set) var flipAnchor: PagePlace?
    /// The page last flipped to, where it was given a correction as it appeared. It keeps that one for as long as it
    /// is on screen, since a page there must not move: not when its measurement lands late, and not when the reader
    /// turns away and back before it has slid off, or while the turn cover still shows it.
    private var linedUpPage: LinedUpPage?
    /// The page beside the one read in Compare Editions, as it was drawn when it appeared, plain or lined up. It stays
    /// so until it has left the screen, however often its cell is filled again: a page on screen must not move.
    private var companionInView: ComparedPage?
    /// The editions the cells of Compare Editions were last filled from.
    private var comparedEditions: ComparedEditions?
    /// By edition key, for measuring only. Kept until the editions or their detail change.
    private var measuringProviders: [String: any PageProvider] = [:]
    private var lastChangeOfPlace: ContinuousClock.Instant?
    /// The longest a flip in Single waits for its pages to be measured.
    var waitCap: Duration = .milliseconds(500)
    /// A flip sooner than this after a turn or another flip does not wait.
    var rapidPress: Duration = .milliseconds(350)
    /// How long the reader stays at a place before the pages about it are measured.
    var rest: Duration = .milliseconds(150)
    private(set) var restAtPlace: Task<Void, Never>?
    private var earlierMeasurements: Task<Void, Never>?
    /// Measures the pages to line up, or `nil` to draw every page as it comes.
    public var pageMeasurer: PageMeasurer? {
        didSet {
            #if DEBUG
            if let divertMeasurer {
                divertMeasurer(pageMeasurer)
                pageMeasurer = oldValue
                return
            }
            #endif
            guard pageMeasurer !== oldValue else { return }
            loadEarlierMeasurements()
            measureAheadOnceAtRest()
        }
    }

    #if DEBUG
    /// Takes whatever is set as `pageMeasurer` while `PaintBench` has the reader measure with its own. SwiftUI sets the
    /// app's at every change of state, in the middle of a flip too.
    var divertMeasurer: ((PageMeasurer?) -> Void)?
    #endif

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
    /// Reports the page on screen, with the system uptime at which the gesture that turned to it began.
    public var onProgressChange: ((_ progress: ReadingProgress, _ began: TimeInterval) -> Void)?
    public var onCompanionEditionChange: (@MainActor (_ editionKey: String) -> Void)?
    public var onRegroupBreakpointsChange: ((_ editionKey: String, _ breakpoints: Set<Int>) -> Void)?
    public var onLandscapePagesChange: ((_ editionKey: String, _ landscapePages: Set<Int>) -> Void)?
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

    /// Active page prefetch cache, exposed so the HUD filmstrip reuses pages already held by the reader.
    public var activePrefetchCache: PagePrefetchCache {
        prefetchCache
    }

    public init(
        volume: Volume,
        editions: [Edition],
        initialEditionKey: String? = nil,
        initialPage: Int = 0,
        landAtEnd: Bool = false,
        preferences: ReaderPreferences = .default,
        initialRegroupBreakpointsByEdition: [String: Set<Int>] = [:],
        initialLandscapePagesByEdition: [String: Set<Int>] = [:],
        workDetail: TaiyakuWorkDetail? = nil,
        providerFactory: @escaping @MainActor (Edition) -> (any PageProvider)?,
        editionMapper: EditionPageMapper? = nil,
        prefetchCache: PagePrefetchCache? = nil,
        initialCompanionEditionKey: String? = nil,
        initialViewportWidth: Double = 1024.0,
        onCompanionEditionChange: (@MainActor (_ editionKey: String) -> Void)? = nil,
        pageMeasurer: PageMeasurer? = nil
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
        self.onCompanionEditionChange = onCompanionEditionChange
        self.pageMeasurer = pageMeasurer

        let selectedEdition = editions.first(where: { $0.key == initialEditionKey })
            ?? editions.first(where: { $0.isDefault })
            ?? editions.first
            ?? Edition(id: volume.id, key: "default", label: volume.title, pageCount: 0, isDefault: true)

        // Preserve 0 (unmeasured) so callers like SwiftUI fall back to single until layout measures width;
        // direct UIKit callers that omit the parameter still get the 1024.0 default above.
        let sanitizedViewportWidth = (initialViewportWidth.isFinite && initialViewportWidth > 0)
            ? initialViewportWidth
            : 0
        self.currentEdition = selectedEdition
        self.readingDirection = preferences.readingDirection
        self.preferredLayoutMode = preferences.layoutMode
        self.viewportWidth = sanitizedViewportWidth
        self.layoutMode = MangaComparePolicy.effectiveLayoutMode(
            preferred: preferences.layoutMode,
            editions: editions,
            viewportWidth: sanitizedViewportWidth
        )
        self.preferredCompanionEditionKey = initialCompanionEditionKey
        self.defaultRegroupOffset = preferences.regroupPagesDefault
        self.regroupBreakpointsByEdition = initialRegroupBreakpointsByEdition.mapValues {
            Set($0.filter { $0 >= 0 })
        }
        self.instantPageTurns = preferences.instantPageTurns
        self.landscapePagesByEdition = SpreadLayoutCalculator.mergedLandscapePagesByEdition(
            editions: editions,
            persistedByEdition: initialLandscapePagesByEdition,
            workDetail: workDetail
        )

        let provider = providerFactory(selectedEdition)
        self.currentProvider = provider
        let resolvedCompanion = MangaComparePolicy.resolvedCompanionEdition(
            activeEditionKey: selectedEdition.key,
            preferredCompanionKey: initialCompanionEditionKey,
            editions: editions
        )
        self.companionEdition = resolvedCompanion
        self.companionProvider = (self.layoutMode == .compare) ? resolvedCompanion.flatMap { providerFactory($0) } : nil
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
        let isCompareAvailable = MangaComparePolicy.isAvailable(editions: editions)
        return ReaderSnapshot(
            editionKey: currentEdition.key,
            editionLabel: currentEdition.label,
            currentPageIndex: currentPageIndex,
            totalPages: activePageCount,
            isSwappingEdition: isSwappingEdition,
            readingDirection: readingDirection,
            preferredLayoutMode: preferredLayoutMode,
            layoutMode: layoutMode,
            companionEditionKey: isCompareAvailable ? companionEdition?.key : nil,
            companionEditionLabel: isCompareAvailable ? companionEdition?.label : nil,
            isCompareAvailable: isCompareAvailable,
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

        view.addGestureRecognizer(touchDownRecorder)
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
        let stripHandler: PagePrefetchCache.StripHandler = { [weak self] key, image in
            Task { @MainActor in
                self?.showStrip(image, editionKey: key.editionKey, pageIndex: key.pageIndex)
            }
        }
        Task {
            await cache.setDimensionsHandler(dimensionsHandler)
            await cache.setStripHandler(stripHandler)
        }

        notificationCenter.addObserver(
            self,
            selector: #selector(handleReturnToApp),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )

        notificationCenter.addObserver(
            self,
            selector: #selector(handleLeavingApp),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )

        loadEarlierMeasurements()
        updateEmptyStateVisibility()
        emitState()
    }

    /// A suspended app loads nothing, so a page's wait for its partner begins again on the way back, and so does
    /// measuring: a fetch cut short would count as one that failed.
    @objc private func handleLeavingApp() {
        isAppInBackground = true
        for cell in mangaCellsInView { cell.isInView = false }
        stopMeasuring()
    }

    @objc private func handleReturnToApp() {
        isAppInBackground = false
        for cell in mangaCellsInView { cell.isInView = true }
        measureAheadOnceAtRest()
        let cache = prefetchCache
        Task { await cache.retryAfterAppWasAway() }
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if isActiveSession {
            becomeFirstResponder()
        }
        reportPagesOnScreen()
    }

    public override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        // The last moment the offset still means something: taking the new size, the collection view
        // clamps it against a strip laid out for the old one.
        if hasPerformedInitialScroll,
           view.bounds.size != lastLayoutSize,
           collectionView.bounds.size == lastLayoutSize
        {
            flowLayout.framesBeforeResize = framesOfPages
            if layoutMode == .vertical {
                verticalPlaceBeforeResize = verticalPlaceToKeep
            }
        }
    }

    private var framesOfPages: [IndexPath: CGRect] {
        let strip = CGRect(origin: .zero, size: flowLayout.collectionViewContentSize)
        let pages = flowLayout.layoutAttributesForElements(in: strip) ?? []
        return Dictionary(pages.map { ($0.indexPath, $0.frame) }, uniquingKeysWith: { first, _ in first })
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        defer { flowLayout.framesBeforeResize = [:] }
        // Only sync viewport width when view bounds actually change so explicit
        // setViewportWidth(_:) calls are not overwritten during unrelated layouts.
        let viewWidth = view.bounds.width
        if viewWidth > 0, viewWidth != lastSyncedViewWidth {
            lastSyncedViewWidth = viewWidth
            viewportWidth = Double(viewWidth)
            let nextMode = resolveEffectiveLayoutMode()
            if nextMode != layoutMode {
                applyEffectiveLayoutModeTransition(
                    to: nextMode,
                    reloadIfLoaded: hasPerformedInitialScroll
                )
                if !hasPerformedInitialScroll {
                    suppressedInitialIndexPaths.removeAll()
                    collectionView.reloadData()
                    emitState()
                }
            }
        }

        let boundsSize = collectionView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }

        if boundsSize != lastLayoutSize {
            removeTurnCover()
            lastLayoutSize = boundsSize
            needsVerticalRelayout = false
            isUserScrollSessionActive = false
            isAnimatingHorizontalScroll = false
            isProgrammaticScroll = true
            defer { isProgrammaticScroll = false }

            // A zoomed cell keeps its page at the size it was fitted to, even once it is zoomed out again.
            for case let cell as MangaPageCell in collectionView.visibleCells {
                cell.resetZoom(animated: false)
            }
            // The collection view's own invalidation for the new size can still be waiting here, whatever the
            // offset. It keeps the sizes of the items, and would swallow the one that does not.
            flowLayout.prepare()
            flowLayout.invalidateLayout()
            if hasPerformedInitialScroll {
                // The offset moves before the cells are laid out: at the new size, other pages stand at the old one,
                // and the page being read would lose its cell. A turn of the device animates all of this, and would
                // slide the old cell out and a new one in along the strip between the two offsets.
                if layoutMode == .vertical, let place = verticalPlaceBeforeResize {
                    scrollVertically(to: place, animated: false)
                } else {
                    scrollToSlotContaining(pageIndex: currentPageIndex, animated: false)
                }
            }
            collectionView.layoutIfNeeded()
            // Changes of the slots below must not start from them.
            flowLayout.framesBeforeResize = [:]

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
                flushPendingDoubleSpreadRelayoutIfNeeded()
            }
        } else if needsVerticalRelayout {
            needsVerticalRelayout = false
            if layoutMode == .vertical {
                relayoutVerticalStrip()
            }
        }
        settleEndOfVolume()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed || isMovingFromParent {
            recordSinglePageCompletionIfNeeded()
        }
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || isMovingFromParent {
            recordSinglePageCompletionIfNeeded()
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
        onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval) -> Void)?,
        onRegroupBreakpointsChange: (@MainActor (_ editionKey: String, _ breakpoints: Set<Int>) -> Void)? = nil,
        onLandscapePagesChange: (@MainActor (_ editionKey: String, _ landscapePages: Set<Int>) -> Void)? = nil,
        initialCompanionEditionKey: String? = nil,
        initialViewportWidth: Double? = nil,
        onCompanionEditionChange: (@MainActor (_ editionKey: String) -> Void)? = nil
    ) {
        let previousMode = layoutMode
        let previousCompanionKey = companionEdition?.key
        let previousCompanionProviderWasNil = (companionProvider == nil)
        let previousSlots = slots
        let isDetailNew = workDetail != self.workDetail
        // SwiftUI passes the configuration again at every change of state, and mostly the same one.
        if isDetailNew || editions != self.editions { measuringProviders = [:] }

        self.editions = editions
        self.workDetail = workDetail
        self.providerFactory = providerFactory
        if isDetailNew {
            loadEarlierMeasurements()
            measureAheadOnceAtRest()
        }
        self.editionMapper = editionMapper ?? ReaderEditionMapping.makeMapper(
            detail: workDetail,
            editions: editions
        )
        self.onProgressChange = onProgressChange
        self.onRegroupBreakpointsChange = onRegroupBreakpointsChange
        self.onLandscapePagesChange = onLandscapePagesChange
        if preferredCompanionEditionKey == nil, let initialCompanionEditionKey {
            preferredCompanionEditionKey = initialCompanionEditionKey
        }
        if let initialViewportWidth, initialViewportWidth.isFinite, initialViewportWidth > 0 {
            viewportWidth = initialViewportWidth
        }
        if let onCompanionEditionChange {
            self.onCompanionEditionChange = onCompanionEditionChange
        }

        var activeLandscapeUpdated = false
        let seededByEdition = SpreadLayoutCalculator.mergedLandscapePagesByEdition(
            editions: editions,
            workDetail: workDetail
        )
        for (key, seededPages) in seededByEdition {
            let existing = landscapePagesByEdition[key] ?? []
            let merged = existing.union(seededPages)
            if merged.count != existing.count {
                landscapePagesByEdition[key] = merged
                if key == currentEdition.key {
                    activeLandscapeUpdated = true
                }
            }
        }

        if let refreshedEdition = editions.first(where: { $0.key == currentEdition.key }) {
            currentEdition = refreshedEdition
        }

        let nextMode = resolveEffectiveLayoutMode()
        layoutMode = nextMode
        if nextMode != previousMode {
            isUserScrollSessionActive = false
            isAnimatingHorizontalScroll = false
            clearPendingDoubleSpreadRelayout()
            if isViewLoaded {
                configureFlowLayout(for: nextMode)
            }
        }
        refreshCompanionState()

        var didResolveActiveProvider = false
        if currentProvider == nil, let resolvedProvider = providerFactory(currentEdition) {
            didResolveActiveProvider = true
            clearPendingDoubleSpreadRelayout()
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
        }

        let companionChanged = (previousCompanionKey != companionEdition?.key)
            || (layoutMode == .compare && previousCompanionProviderWasNil && companionProvider != nil)
        let shouldCheckCompareSlots = (layoutMode == .compare || previousMode != nextMode || companionChanged)
        if didResolveActiveProvider || shouldCheckCompareSlots {
            // SwiftUI passes the configuration again at every change of state, and the compare table resolves the
            // whole alignment once for each page. The table in place stands while all it was built from does.
            if shownCompareTable == nil || shownCompareTable != currentCompareTable {
                rebuildSlots()
            }
        }

        if didResolveActiveProvider
            || previousMode != nextMode
            || companionChanged
            || (shouldCheckCompareSlots && slots != previousSlots)
        {
            updateEmptyStateVisibility()
            if isViewLoaded {
                reloadKeepingCurrentPage()
            }
            prefetchAroundCurrentPage()
            emitState()
        } else if activeLandscapeUpdated {
            if layoutMode == .doubleSpread {
                handleDoubleSpreadLandscapeDiscovery()
            }
            emitState()
        }
    }

    /// Re-evaluates compare mode eligibility for a new viewport width without overwriting
    /// `preferredLayoutMode`.
    public func setViewportWidth(_ width: Double) {
        guard width.isFinite, width > 0, width != viewportWidth else { return }
        viewportWidth = width
        let nextMode = resolveEffectiveLayoutMode()
        guard nextMode != layoutMode else { return }
        applyEffectiveLayoutModeTransition(to: nextMode, reloadIfLoaded: true)
    }

    /// Selects the companion comic edition for compare mode, notifies persistence, and rebuilds
    /// compare slots around the current active page.
    public func setCompanionEdition(to editionKey: String) {
        guard editionKey != currentEdition.key,
              editions.contains(where: { $0.key == editionKey && $0.mediaKind == .comic }),
              preferredCompanionEditionKey != editionKey
        else {
            return
        }
        preferredCompanionEditionKey = editionKey
        refreshCompanionState(forceReloadProvider: true)
        onCompanionEditionChange?(editionKey)
        if layoutMode == .compare {
            rebuildSlots()
            if isViewLoaded {
                reloadKeepingCurrentPage()
            }
            prefetchAroundCurrentPage()
        }
        emitState()
    }

    /// Swaps the active and companion editions, moving the new active edition to its aligned
    /// counterpart (or proportional fallback via `EditionMapper.targetPage`) and transferring
    /// progress ownership to the newly active edition.
    public func swapActiveAndCompanion() {
        let target = companionEdition ?? MangaComparePolicy.resolvedCompanionEdition(
            activeEditionKey: currentEdition.key,
            preferredCompanionKey: preferredCompanionEditionKey,
            editions: editions
        )
        guard let targetCompanion = target, targetCompanion.key != currentEdition.key else {
            return
        }

        let candidateProvider = (targetCompanion.key == companionEdition?.key ? companionProvider : nil)
            ?? providerFactory(targetCompanion)
        guard let newActiveProvider = candidateProvider else {
            onNotice?("'\(targetCompanion.label)' is not available offline.")
            return
        }

        let total = newActiveProvider.pageCount
        guard total > 0 else {
            onNotice?("'\(targetCompanion.label)' has no readable pages.")
            return
        }

        let rawTargetPage: Int
        if let workDetail {
            rawTargetPage = EditionMapper.targetPage(
                fromEdition: currentEdition.key,
                pageIndex: currentPageIndex,
                toEdition: targetCompanion.key,
                detail: workDetail
            )
        } else {
            rawTargetPage = editionMapper(currentEdition.key, currentPageIndex, targetCompanion.key)
        }
        let targetPage = min(max(rawTargetPage, 0), total - 1)

        swapTask?.cancel()
        swapTask = nil
        isSwappingEdition = false
        clearPendingDoubleSpreadRelayout()
        isUserScrollSessionActive = false
        isAnimatingHorizontalScroll = false
        cancelCellLoadTasks()

        let oldActive = currentEdition
        let oldActiveProvider = currentProvider
        currentEdition = targetCompanion
        currentProvider = newActiveProvider
        preferredCompanionEditionKey = oldActive.key
        companionEdition = oldActive
        companionProvider = (layoutMode == .compare) ? oldActiveProvider : nil
        singlePageCompletion.resetForEditionChange()
        currentPageIndex = targetPage
        pendingLandAtEnd = false
        isEndOfVolumeOpen = false
        isCurrentPageUnsaved = false
        rebuildSlots()
        updateEmptyStateVisibility()
        if isViewLoaded {
            reloadKeepingCurrentPage()
        }
        prefetchAroundCurrentPage()
        onCompanionEditionChange?(oldActive.key)
        emitState()
        emitProgress()
    }

    /// Applies a remote-reconciled edition and page index, before user interaction or once the reader
    /// accepts it, without emitting a progress write back to the server.
    public func applyReconciledPosition(editionKey: String, pageIndex: Int, landAtEnd: Bool = false) {
        var persistedCompanionKey: String?
        if editionKey != currentEdition.key,
           let targetEdition = editions.first(where: { $0.key == editionKey })
        {
            let oldActive = currentEdition
            let oldActiveProvider = currentProvider
            cancelCellLoadTasks()
            currentEdition = targetEdition
            currentProvider = providerFactory(targetEdition)
            singlePageCompletion.resetForEditionChange()
            if targetEdition.key == companionEdition?.key {
                preferredCompanionEditionKey = oldActive.key
                companionEdition = oldActive
                companionProvider = (layoutMode == .compare) ? oldActiveProvider : nil
                persistedCompanionKey = oldActive.key
            } else {
                refreshCompanionState()
            }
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
        clearPendingDoubleSpreadRelayout()
        isUserScrollSessionActive = false
        isAnimatingHorizontalScroll = false
        isCurrentPageUnsaved = false
        rebuildSlots()
        updateEmptyStateVisibility()
        reloadKeepingCurrentPage()
        prefetchAroundCurrentPage()
        if let persistedCompanionKey {
            onCompanionEditionChange?(persistedCompanionKey)
        }
        emitState()
    }

    /// Whether `pageIndex` is already on screen, alone, beside the current page in a spread, or near it in the
    /// vertical strip.
    public func isShowing(editionKey: String, pageIndex: Int) -> Bool {
        guard editionKey == currentEdition.key,
              let slot = SpreadLayoutCalculator.slotIndex(forPage: pageIndex, in: slots)
        else {
            return false
        }
        let readerSlot = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots)
        if slot == readerSlot { return true }
        guard layoutMode == .vertical, let readerSlot, let span = verticalSpan(of: slot) else { return false }
        return VerticalStripCalculator.isInView(span, viewport: verticalDestination)
            && VerticalStripCalculator.isDistanceKnown(from: readerSlot, to: slot, span: verticalSpan)
    }

    /// Whether a gesture has moved the page since the reader appeared. One that stays inside a page is not
    /// reported as progress.
    public var hasBeenScrolled: Bool {
        turnClock.began > 0
    }

    /// Records completion for a one-page comic once its sole page has displayed on screen and no progress
    /// has yet been emitted for the current edition.
    public func recordSinglePageCompletionIfNeeded() {
        guard singlePageCompletion.shouldRecordCompletion(pageCount: activePageCount) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if turnClock.began <= 0 {
            turnClock.begin(at: now, now: now)
        }
        currentPageBegan = turnClock.began
        currentPageIndex = 0
        isEndOfVolumeOpen = false
        emitProgress()
    }

    /// Cancels all in-flight edition swaps, cell loads, and cached decode/prefetch tasks, for a reader that has
    /// closed. It loads nothing from then on.
    public func cancelAllWork() {
        latestPrefetchRequest = nil
        clearPendingDoubleSpreadRelayout()
        isUserScrollSessionActive = false
        isAnimatingHorizontalScroll = false
        swapTask?.cancel()
        swapTask = nil
        cancelCellLoadTasks()
        stopMeasuring()
        earlierMeasurements?.cancel()
        removeTurnCover()
        prefetchCache.close()
    }

    /// Takes the next page change as the work of a control outside the page, such as the filmstrip, used
    /// from the system uptime `began`.
    public func beginTurn(at began: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        turnClock.begin(at: began, now: ProcessInfo.processInfo.systemUptime)
    }

    public func jumpToPage(_ pageIndex: Int, animated: Bool = false) {
        pendingLandAtEnd = false
        isUserScrollSessionActive = false
        isAnimatingHorizontalScroll = false
        flushPendingDoubleSpreadRelayoutIfNeeded()
        let total = activePageCount
        guard total > 0 else { return }
        let clamped = min(max(pageIndex, 0), total - 1)
        saveUnsavedPage(beforeGoingTo: clamped)
        let isTurn = clamped != currentPageIndex
        let pagesInView = self.pagesInView
        let needsSaving = isTurn || isCurrentPageUnsaved
        let wasEndOfVolumeOpen = isEndOfVolumeOpen
        if isTurn {
            currentPageBegan = turnClock.began
        }
        currentPageIndex = clamped
        scrollToSlotContaining(pageIndex: clamped, animated: animated)
        cover(with: animated ? nil : pagesInView)
        if !isTurn {
            // The finish that a step left open is still to be saved.
            isEndOfVolumeOpen = wasEndOfVolumeOpen
        }
        prefetchAroundCurrentPage()
        emitState()
        if needsSaving {
            emitProgress()
        }
    }

    /// Goes to a slot picked as a whole, such as a card of the filmstrip. The reader's own slot leaves them on
    /// their page, which can be the second of a pair.
    public func jumpToSlot(_ slot: PageSlot, animated: Bool = false) {
        jumpToPage(slot.settledPage(from: currentPageIndex), animated: animated)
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
        isUserScrollSessionActive = false
        isAnimatingHorizontalScroll = false
        flushPendingDoubleSpreadRelayoutIfNeeded()
        guard !slots.isEmpty else { return }
        let currentSlot = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots) ?? 0
        if layoutMode == .vertical,
           stepVertically(.forward, from: currentSlot, animated: animated, anchor: anchor, interaction: interaction)
        {
            return
        }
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
        isUserScrollSessionActive = false
        isAnimatingHorizontalScroll = false
        flushPendingDoubleSpreadRelayoutIfNeeded()
        guard !slots.isEmpty else { return }
        let currentSlot = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots) ?? 0
        if layoutMode == .vertical,
           stepVertically(.backward, from: currentSlot, animated: animated, anchor: anchor, interaction: interaction)
        {
            return
        }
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
        isUserScrollSessionActive = false
        isAnimatingHorizontalScroll = false
        if layoutMode == .doubleSpread, hasPendingDoubleSpreadRelayout {
            clearPendingDoubleSpreadRelayout()
            rebuildSlots()
        }
        // A strip runs downwards in either direction. Laid out again, it would go back to the top of the
        // page, and would forget that the end of the volume has still to be settled.
        if layoutMode != .vertical {
            reloadKeepingCurrentPage()
        }
        emitState()
    }

    public func setLayoutMode(_ mode: PageLayoutMode) {
        let nextEffective = MangaComparePolicy.effectiveLayoutMode(
            preferred: mode,
            editions: editions,
            viewportWidth: viewportWidth
        )
        guard preferredLayoutMode != mode || layoutMode != nextEffective else { return }
        preferredLayoutMode = mode
        if nextEffective != layoutMode {
            applyEffectiveLayoutModeTransition(to: nextEffective, reloadIfLoaded: true)
        } else {
            emitState()
        }
    }

    public func setRegroupBreakpoints(_ breakpoints: Set<Int>) {
        let cleaned = Set(breakpoints.filter { $0 >= 0 })
        let editionKey = currentEdition.key
        guard currentRegroupBreakpoints != cleaned || regroupBreakpointsByEdition[editionKey] == nil else {
            return
        }
        regroupBreakpointsByEdition[editionKey] = cleaned
        if layoutMode == .doubleSpread {
            clearPendingDoubleSpreadRelayout()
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

        // Before anything that takes time of its own, as opening the other edition's archive can.
        let patienceAtPress = isPressRapid ? .zero : waitCap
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

        swapTask?.cancel()
        isSwappingEdition = true
        emitState()

        let seededLandscape = SpreadLayoutCalculator.mergedLandscapePages(
            for: targetEdition.key,
            editions: editions,
            persistedByEdition: landscapePagesByEdition,
            workDetail: workDetail
        )

        swapTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var candidateLandscape = seededLandscape
                var patience = patienceAtPress
                var targetPage: Int
                var primaryImage: UIImage
                // The outgoing edition can be read on while this one loads. Once the page is in, a reader
                // who has moved is followed to the page for where they are now.
                repeat {
                    targetPage = self.mappedPage(inEdition: targetEdition.key, pageCount: targetPageCount)
                    primaryImage = try await self.decodeSwapTarget(
                        targetPage,
                        edition: targetEdition,
                        provider: targetProvider,
                        landscapePages: &candidateLandscape
                    )
                    let target = PagePlace(editionKey: targetEdition.key, page: targetPage)
                    self.noteShape(of: primaryImage, at: target)
                    try await self.waitForMeasurement(
                        of: target,
                        provider: targetProvider,
                        patience: &patience
                    )
                    try await self.waitForScrollingToEnd()
                } while self.mappedPage(inEdition: targetEdition.key, pageCount: targetPageCount) != targetPage

                let mergedLandscape = self.landscapePagesByEdition[targetEdition.key, default: []]
                    .union(candidateLandscape)
                let finalBreakpoints = self.regroupBreakpoints(forEditionKey: targetEdition.key)
                let nextCompanion = targetEdition.key == self.companionEdition?.key
                    ? self.currentEdition
                    : MangaComparePolicy.resolvedCompanionEdition(
                        activeEditionKey: targetEdition.key,
                        preferredCompanionKey: self.preferredCompanionEditionKey,
                        editions: self.editions
                    )
                let finalSlots = self.makeSlots(
                    forEdition: targetEdition,
                    pageCount: targetPageCount,
                    landscapePages: mergedLandscape,
                    breakpoints: finalBreakpoints,
                    companion: nextCompanion
                )

                self.commitEditionSwap(
                    edition: targetEdition,
                    provider: targetProvider,
                    targetPage: targetPage,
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

    private func mappedPage(inEdition editionKey: String, pageCount: Int) -> Int {
        let mapped = editionMapper(currentEdition.key, currentPageIndex, editionKey)
        return min(max(mapped, 0), pageCount - 1)
    }

    /// Decodes what the incoming edition shows first, adding the landscape pages it finds.
    private func decodeSwapTarget(
        _ targetPage: Int,
        edition: Edition,
        provider: any PageProvider,
        landscapePages: inout Set<Int>
    ) async throws -> UIImage {
        let primaryImage = try await prefetchCache.image(
            for: targetPage,
            editionKey: edition.key,
            provider: provider,
            priority: .userInitiated
        )
        try Task.checkCancellation()

        if SpreadLayoutCalculator.isLandscape(
            width: Int(primaryImage.size.width),
            height: Int(primaryImage.size.height)
        ) {
            landscapePages.insert(targetPage)
        }

        let candidateCompanion = edition.key == companionEdition?.key
            ? currentEdition
            : MangaComparePolicy.resolvedCompanionEdition(
                activeEditionKey: edition.key,
                preferredCompanionKey: preferredCompanionEditionKey,
                editions: editions
            )
        let candidateSlots = makeSlots(
            forEdition: edition,
            pageCount: provider.pageCount,
            landscapePages: landscapePages,
            breakpoints: regroupBreakpoints(forEditionKey: edition.key),
            companion: candidateCompanion
        )

        // If the destination slot is a dual-page pair, decode the companion page before
        // committing the swap so both halves appear together without a half-blank flash.
        if let targetSlotIndex = SpreadLayoutCalculator.slotIndex(forPage: targetPage, in: candidateSlots),
           case let .pair(leading, trailing) = candidateSlots[targetSlotIndex]
        {
            let companion = leading == targetPage ? trailing : leading
            let companionImage = try? await Self.loadImage(
                forPage: companion,
                editionKey: edition.key,
                provider: provider,
                cache: prefetchCache,
                blocksPrefetches: true
            ).get()
            try Task.checkCancellation()
            noteLoad(ofPage: companion, editionKey: edition.key, hasSucceeded: companionImage != nil)
            if let companionImage, SpreadLayoutCalculator.isLandscape(
                width: Int(companionImage.size.width),
                height: Int(companionImage.size.height)
            ) {
                landscapePages.insert(companion)
            }
        }
        return primaryImage
    }

    private func noteLoad(ofPage page: Int, editionKey: String, hasSucceeded: Bool) {
        let key = PageCacheKey(editionKey: editionKey, pageIndex: page)
        if hasSucceeded {
            unreliablePages.remove(key)
        } else {
            unreliablePages.insert(key)
        }
    }

    /// Returns once no finger or fling moves the pages. A swipe counts as a page turn only when it
    /// ends, so replacing the pages before that would undo it.
    private func waitForScrollingToEnd() async throws {
        while collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating {
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    private func commitEditionSwap(
        edition: Edition,
        provider: any PageProvider,
        targetPage: Int,
        landscapePages: Set<Int>,
        slots: [PageSlot],
        primaryAspectRatio: CGFloat?
    ) {
        let pagesInView = self.pagesInView
        let anchor = pageRead
        clearPendingDoubleSpreadRelayout()
        isUserScrollSessionActive = false
        isAnimatingHorizontalScroll = false
        cancelCellLoadTasks()
        let previousEdition = currentEdition
        let previousProvider = currentProvider
        // The page read stays in this edition however many flips follow, and is measured against each.
        if pageMeasurer != nil { measuringProviders[previousEdition.key] = previousProvider }
        let swappedWithCompanion = (edition.key == companionEdition?.key)
        let previousLandscape = landscapePagesByEdition[edition.key, default: []]
        currentEdition = edition
        currentProvider = provider
        if swappedWithCompanion {
            preferredCompanionEditionKey = previousEdition.key
            companionEdition = previousEdition
            companionProvider = (layoutMode == .compare) ? previousProvider : nil
        } else {
            refreshCompanionState()
        }
        singlePageCompletion.resetForEditionChange()
        landscapePagesByEdition[edition.key] = landscapePages
        if landscapePages != previousLandscape {
            onLandscapePagesChange?(edition.key, landscapePages)
        }
        self.slots = slots
        currentPageIndex = targetPage
        isSwappingEdition = false

        if let ratio = primaryAspectRatio {
            pageAspectRatios[edition.key, default: [:]][targetPage] = ratio
        }
        // After the change of place, which ends the flips before it. A flip back to the edition read ends them too,
        // and can show another page than the one read: a page with no counterpart lands near where one would be.
        if layoutMode == .single, anchor.editionKey != edition.key {
            flipAnchor = anchor
            linedUpPage = correction(anchor: anchor, shown: PagePlace(editionKey: edition.key, page: targetPage))
                .map { LinedUpPage(page: targetPage, anchor: anchor, correction: $0) }
        }

        updateEmptyStateVisibility()
        // A shorter edition makes UIKit clamp the old offset, which must not pass for the reader scrolling.
        performProgrammaticScroll {
            UIView.performWithoutAnimation {
                collectionView.reloadData()
                collectionView.layoutIfNeeded()
                scrollToSlotContaining(pageIndex: targetPage, animated: false)
            }
        }
        cover(with: pagesInView)

        prefetchAroundCurrentPage()
        if swappedWithCompanion {
            onCompanionEditionChange?(previousEdition.key)
        }
        emitState()
        emitProgress()
    }

    private func configureFlowLayout(for mode: PageLayoutMode) {
        flowLayout.minimumInteritemSpacing = 0
        flowLayout.sectionInset = .zero
        switch mode {
        case .single, .doubleSpread, .compare:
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

    private var activePaneSide: MangaPageSide {
        MangaComparePolicy.sideOrder(readingDirection: readingDirection).leftIsCompanion ? .right : .left
    }

    private var companionPaneSide: MangaPageSide {
        MangaComparePolicy.sideOrder(readingDirection: readingDirection).leftIsCompanion ? .left : .right
    }

    private func resolveEffectiveLayoutMode() -> PageLayoutMode {
        MangaComparePolicy.effectiveLayoutMode(
            preferred: preferredLayoutMode,
            editions: editions,
            viewportWidth: viewportWidth
        )
    }

    private func refreshCompanionState(forceReloadProvider: Bool = false) {
        let resolved = MangaComparePolicy.resolvedCompanionEdition(
            activeEditionKey: currentEdition.key,
            preferredCompanionKey: preferredCompanionEditionKey,
            editions: editions
        )
        if layoutMode == .compare {
            let companionChanged = resolved?.key != companionEdition?.key
            companionEdition = resolved
            if forceReloadProvider || companionChanged || companionProvider == nil {
                companionProvider = resolved.flatMap { providerFactory($0) }
            }
        } else {
            companionEdition = resolved
            companionProvider = nil
        }
    }

    private func applyEffectiveLayoutModeTransition(to nextMode: PageLayoutMode, reloadIfLoaded: Bool) {
        // Before the mode changes, which decides where to look for them.
        let pagesInView = self.pagesInView
        layoutMode = nextMode
        isUserScrollSessionActive = false
        isAnimatingHorizontalScroll = false
        clearPendingDoubleSpreadRelayout()
        if isViewLoaded {
            configureFlowLayout(for: nextMode)
        }
        refreshCompanionState()
        rebuildSlots()
        // A step that reaches the last pages before their heights are known leaves the finish for the end of the
        // strip. Outside the strip, all of the last slot is on screen. A reader who closes the volume, or taps on
        // at the end of the last one, makes no movement that would save the finish later.
        let hasReachedEnd = isEndOfVolumeOpen && slots.last?.contains(page: currentPageIndex) == true
        if reloadIfLoaded {
            if isViewLoaded {
                reloadKeepingCurrentPage(pagesInView: pagesInView)
            }
            prefetchAroundCurrentPage()
            emitState()
        }
        if hasReachedEnd {
            emitProgress()
        }
    }

    private func makeSlots(
        forEdition edition: Edition,
        pageCount: Int,
        landscapePages: Set<Int>,
        breakpoints: Set<Int>,
        companion: Edition?
    ) -> [PageSlot] {
        if layoutMode == .compare, let companion {
            return compareTable(active: edition, pageCount: pageCount, companion: companion).slots
        }
        return SpreadLayoutCalculator.buildSlots(
            pageCount: pageCount,
            landscapePages: landscapePages,
            mode: layoutMode,
            regroupBreakpoints: breakpoints
        )
    }

    private func rebuildSlots() {
        slots = makeSlots(
            forEdition: currentEdition,
            pageCount: activePageCount,
            landscapePages: currentLandscapePages,
            breakpoints: currentRegroupBreakpoints,
            companion: companionEdition
        )
        shownCompareTable = currentCompareTable
        slotRebuildCount += 1
    }

    /// The compare table `rebuildSlots()` would build, or `nil` when it would build another kind of slot.
    private var currentCompareTable: CompareTable? {
        guard layoutMode == .compare, let companion = companionEdition else { return nil }
        return compareTable(active: currentEdition, pageCount: activePageCount, companion: companion)
    }

    private func compareTable(active: Edition, pageCount: Int, companion: Edition) -> CompareTable {
        CompareTable(
            activeKey: active.key,
            activeLabel: active.label,
            activePageCount: pageCount,
            companionKey: companion.key,
            companionLabel: companion.label,
            workDetail: workDetail
        )
    }

    private func reloadKeepingCurrentPage() {
        reloadKeepingCurrentPage(pagesInView: pagesInView)
    }

    private func reloadKeepingCurrentPage(pagesInView: PagesInView?) {
        isUserScrollSessionActive = false
        isAnimatingHorizontalScroll = false
        suppressedInitialIndexPaths.removeAll()
        cancelCellLoadTasks()
        settledInitialSlotPages.removeAll()
        performProgrammaticScroll {
            UIView.performWithoutAnimation {
                flowLayout.invalidateLayout()
                collectionView.reloadData()
                collectionView.layoutIfNeeded()
                scrollToSlotContaining(pageIndex: currentPageIndex, animated: false)
            }
        }
        cover(with: pagesInView)
    }

    /// Runs `body` with scroll events ignored. Calls nest: an inner one must not end the outer one's cover.
    private func performProgrammaticScroll(_ body: () -> Void) {
        let wasProgrammatic = isProgrammaticScroll
        isProgrammaticScroll = true
        defer { isProgrammaticScroll = wasProgrammatic }
        body()
    }

    private func navigateToSlot(_ slotIndex: Int, animated: Bool) {
        guard slots.indices.contains(slotIndex) else { return }
        let page = slots[slotIndex].primaryPageIndex
        let pagesInView = self.pagesInView
        saveUnsavedPage(beforeGoingTo: page)
        currentPageIndex = page
        currentPageBegan = turnClock.began
        let displayIdx = SpreadLayoutCalculator.displayIndex(
            forSlot: slotIndex,
            slotCount: slots.count,
            direction: readingDirection,
            mode: layoutMode
        )
        scrollToDisplayIndex(displayIdx, animated: animated)
        cover(with: animated ? nil : pagesInView)
        prefetchAroundCurrentPage()
        emitState()
        emitProgress()
    }

    // MARK: - Keeping pages in view

    private var mangaCellsInView: [MangaPageCell] {
        collectionView.visibleCells.compactMap { $0 as? MangaPageCell }
    }

    /// The cell the reader is looking at, which holds its own pages whatever the slots have become.
    private var cellInView: MangaPageCell? {
        guard layoutMode != .vertical else {
            return collectionView.visibleCells.lazy.compactMap { $0 as? MangaPageCell }
                .first { $0.pages.contains(self.currentPageIndex) }
        }
        let offset = collectionView.contentOffset.x
        // In the middle of a slide, the one that fills most of the view.
        return collectionView.visibleCells.min { abs($0.frame.minX - offset) < abs($1.frame.minX - offset) } as? MangaPageCell
    }

    /// What `cellInView` holds, for a turn cover to keep in view.
    private struct PagesInView {
        let contents: MangaPageCell.Contents
        /// Whose pages they are in Compare Editions. The cells can be filled from others before the cover goes up.
        let comparedEditions: ComparedEditions?
    }

    private var pagesInView: PagesInView? {
        cellInView?.contents.map { PagesInView(contents: $0, comparedEditions: comparedEditions) }
    }

    private var cellOfCurrentSlot: MangaPageCell? {
        guard layoutMode != .vertical,
              let slotIndex = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots)
        else { return nil }
        let displayIndex = SpreadLayoutCalculator.displayIndex(
            forSlot: slotIndex,
            slotCount: slots.count,
            direction: readingDirection,
            mode: layoutMode
        )
        return collectionView.cellForItem(at: IndexPath(item: displayIndex, section: 0)) as? MangaPageCell
    }

    /// Called after every change that puts other pages in view at once, with `pagesInView` as it was before it.
    /// Keeps that over the new pages until they have something to show. A cover there already stays, since the
    /// pages under it were never in view.
    private func cover(with pages: PagesInView?) {
        guard pages != nil || turnCover != nil else { return }
        guard layoutMode != .vertical, !isAnimatingHorizontalScroll, currentProvider != nil, !slots.isEmpty else {
            removeTurnCover()
            return
        }
        performProgrammaticScroll { collectionView.layoutIfNeeded() }
        if turnCover == nil, let pages, cellOfCurrentSlot?.showsSomething != true {
            let cover = TurnCoverView(
                frame: collectionView.frame,
                contents: pages.contents,
                comparedEditions: pages.comparedEditions
            )
            view.insertSubview(cover, aboveSubview: collectionView)
            turnCover = cover
        }
        removeTurnCoverIfLoaded()
    }

    private func removeTurnCoverIfLoaded() {
        guard turnCover != nil, cellOfCurrentSlot?.showsSomething == true else { return }
        removeTurnCover()
    }

    private func removeTurnCover() {
        turnCover?.removeFromSuperview()
        turnCover = nil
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
        isEndOfVolumeOpen = false

        switch layoutMode {
        case .single, .doubleSpread, .compare:
            verticalHold = .none
            isAnimatingToVerticalPlace = false
            isAnimatingHorizontalScroll = false
            let pageWidth = collectionView.bounds.width
            guard pageWidth > 0 else { return }
            let targetOffset = CGPoint(x: CGFloat(displayIndex) * pageWidth, y: 0)
            // UIKit reports no end for an animation that has nowhere to go.
            let animates = animated && abs(collectionView.contentOffset.x - targetOffset.x) > 0.5
            performProgrammaticScroll {
                collectionView.setContentOffset(targetOffset, animated: animates)
            }
            // Set last, because starting a scroll reports the end of the one it replaces.
            isAnimatingHorizontalScroll = animates
        case .vertical:
            isAnimatingHorizontalScroll = false
            scrollVertically(to: .start(item: displayIndex), animated: animated)
        }
    }

    // MARK: - Vertical Strip

    /// Moves one step through the strip. Returns `false` before the strip has a layout to step through.
    private func stepVertically(
        _ direction: MangaNavigationStep,
        from slotIndex: Int,
        animated: Bool,
        anchor: VolumeBoundaryAnchor?,
        interaction: VolumeBoundaryInteraction
    ) -> Bool {
        guard let step = VerticalStripCalculator.step(
            direction,
            from: slotIndex,
            itemCount: slots.count,
            viewport: verticalDestination,
            span: verticalSpan
        ) else {
            return false
        }

        switch step {
        case .boundary:
            notifyBoundary(direction == .forward ? .next : .previous, anchor: anchor, interaction: interaction)
        case let .move(place, item):
            let page = slots[item].primaryPageIndex
            saveUnsavedPage(beforeGoingTo: page)
            let needsSaving = page != currentPageIndex || isCurrentPageUnsaved
            if page != currentPageIndex {
                currentPageBegan = turnClock.began
            }
            currentPageIndex = page
            scrollVertically(to: place, animated: animated)
            if needsSaving {
                isEndOfVolumeOpen = direction == .forward && !isVerticalEndKnown(from: item)
                prefetchAroundCurrentPage()
                emitState()
                emitProgress()
            }
            settleEndOfVolume()
        }
        return true
    }

    /// Completes the volume a step reached the end of, once the heights that say so are known.
    private func settleEndOfVolume() {
        guard isEndOfVolumeOpen,
              layoutMode == .vertical,
              let item = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots),
              isVerticalEndKnown(from: item)
        else { return }
        let lastItem = slots.count - 1
        // A last page that failed has nothing further down to get to.
        let hasLastFailed = item == lastItem && verticalSpan(of: item)?.isGuess == true
        guard verticalDestination.isAtBottom || hasLastFailed else {
            // On the last page the end is still to come. From any other the step just was not the last.
            isEndOfVolumeOpen = item == lastItem
            return
        }
        isEndOfVolumeOpen = false
        if item != lastItem {
            currentPageIndex = slots[lastItem].primaryPageIndex
            prefetchAroundCurrentPage()
            emitState()
        }
        emitProgress()
    }

    private func isVerticalEndKnown(from item: Int) -> Bool {
        VerticalStripCalculator.isEndKnown(from: item, itemCount: slots.count, span: verticalSpan)
    }

    private func scrollVertically(to place: VerticalStripPlace, animated: Bool) {
        verticalHold = .landing(place)
        firstVerticalItemFromAbove = place.firstItemFromAbove
        verticalPlaceBeforeResize = nil
        isAnimatingToVerticalPlace = false
        guard let offsetY = verticalOffset(for: place) else { return }
        // UIKit reports no end for an animation that has nowhere to go.
        let animates = animated && abs(offsetY - collectionView.contentOffset.y) >= 1
        performProgrammaticScroll {
            collectionView.setContentOffset(
                CGPoint(x: collectionView.contentOffset.x, y: offsetY),
                animated: animates
            )
        }
        // Set last, because starting a scroll reports the end of the one it replaces.
        isAnimatingToVerticalPlace = animates
    }

    /// Lays the strip out again after heights are learned, around the page that stays where it is.
    private func relayoutVerticalStrip() {
        // Moving the offset ends an animation, so one under way is started again towards the new offset.
        let wasAnimating = isAnimatingToVerticalPlace
        guard let onScreen = verticalItemsOnScreen else {
            flowLayout.invalidateLayout()
            return
        }
        let readerItem = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots)
        let isReaderPageShown = readerItem.flatMap(verticalSpan)?.isGuess == false
        let fixedItem = VerticalStripCalculator.fixedItem(
            readerItem: readerItem,
            firstItemFromAbove: firstVerticalItemFromAbove,
            onScreen: onScreen,
            isShown: { verticalSpan(of: $0)?.isGuess == false }
        )
        let keptEdge: VerticalStripEdge = fixedItem <= onScreen.upperBound ? .top : .bottom
        let keptItem = min(fixedItem, onScreen.upperBound)
        guard let span = verticalSpan(of: keptItem) else {
            flowLayout.invalidateLayout()
            return
        }
        let viewport = verticalViewport
        performProgrammaticScroll {
            UIView.performWithoutAnimation {
                flowLayout.invalidateLayout()
                // The offset moves before the cells are laid out: in between, the old offset shows other
                // pages, and the reader's cell would be dropped and its load cancelled.
                if !wasAnimating, !isReaderPageShown,
                   case let .landing(place) = verticalHold,
                   let offsetY = verticalOffset(for: place)
                {
                    collectionView.contentOffset.y = offsetY
                } else if let newSpan = verticalSpan(of: keptItem) {
                    collectionView.contentOffset.y = CGFloat(VerticalStripCalculator.offsetY(
                        keeping: keptEdge,
                        of: span,
                        movedTo: newSpan,
                        viewport: viewport,
                        newContentHeight: verticalViewport.contentHeight
                    ))
                }
                collectionView.layoutIfNeeded()
            }
        }
        if case let .landing(place) = verticalHold {
            if wasAnimating {
                scrollVertically(to: place, animated: true)
                return
            }
            if let offsetY = verticalOffset(for: place), abs(collectionView.contentOffset.y - offsetY) < 0.5 {
                return
            }
            if isStillAtBottom { return }
            // The strip was too short for the place before. Now that it is not, a page being read stays.
            verticalHold = .page
        }
        guard let readerItem, readerItem != verticalCenterItem else { return }
        // A page that turned out short may not reach the middle any more, and is still the reader's.
        verticalHold = .page
        if let onScreen = verticalItemsOnScreen, !onScreen.contains(readerItem), let item = settledVerticalItem() {
            // A page above theirs, which was empty, has taken its place on screen. Steps and turns of the
            // device go from the page on screen, but only the reader's own movement saves a position.
            currentPageIndex = slots[item].primaryPageIndex
            isCurrentPageUnsaved = true
            prefetchAroundCurrentPage()
            emitState()
        }
    }

    /// Where the reader is in their page, in terms a change of size leaves alone.
    private var verticalPlaceToKeep: VerticalStripPlace? {
        guard let item = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots) else { return nil }
        var held: VerticalStripPlace?
        var offsetY = collectionView.contentOffset.y
        if case let .landing(place) = verticalHold {
            held = place
            offsetY = verticalOffset(for: place) ?? offsetY
        }
        return VerticalStripCalculator.place(
            in: item,
            held: held,
            offsetY: Double(offsetY),
            span: verticalSpan(of: item).flatMap { $0.isGuess ? nil : $0 },
            isFromBelow: item < firstVerticalItemFromAbove
        )
    }

    private var verticalViewport: VerticalStripViewport {
        VerticalStripViewport(
            offsetY: Double(collectionView.contentOffset.y),
            height: Double(collectionView.bounds.height),
            contentHeight: Double(flowLayout.collectionViewContentSize.height)
        )
    }

    /// What will be on screen once a jump or a step has arrived. Steps count from there, or a quick
    /// second one would repeat the first.
    private var verticalDestination: VerticalStripViewport {
        var viewport = verticalViewport
        if case let .landing(place) = verticalHold, let offsetY = verticalOffset(for: place) {
            viewport.offsetY = Double(offsetY)
        }
        return viewport
    }

    /// Whether the reader is at the bottom of the strip because a jump or a step put them there. The strip can end
    /// before their page gets to the top, with the last page on screen as well, and a touch that leaves them at
    /// the bottom is no turn to that one. Pulling on as far as leads to the next volume is, as a step on is.
    private var isStillAtBottom: Bool {
        guard case .landing = verticalHold else { return false }
        let viewport = verticalViewport
        return verticalDestination.isAtBottom && viewport.isAtBottom && !viewport.isPulledPastEnd
    }

    /// The pages on screen by more than the sliver that counts as read to its edge.
    private var verticalItemsOnScreen: ClosedRange<Int>? {
        let screen = collectionView.bounds.insetBy(dx: 0, dy: CGFloat(VerticalStripCalculator.edgeTolerance))
        guard !screen.isEmpty, !screen.isNull else { return nil }
        let items = (flowLayout.layoutAttributesForElements(in: screen) ?? [])
            .filter { $0.frame.intersects(screen) }
            .map(\.indexPath.item)
        guard let first = items.min(), let last = items.max() else { return nil }
        return first...last
    }

    private func verticalSpan(of item: Int) -> VerticalStripSpan? {
        guard collectionView.numberOfSections > 0,
              item >= 0, item < collectionView.numberOfItems(inSection: 0),
              let frame = collectionView.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame,
              frame.height > 0
        else {
            return nil
        }
        let isGuess = itemsWithGuessedHeight.contains(item)
        return VerticalStripSpan(
            minY: Double(frame.minY),
            height: Double(frame.height),
            isGuess: isGuess,
            hasFailed: isGuess && isErrorOnScreen(of: item)
        )
    }

    /// Asked of the cells in view. One kept for later can still hold an error, and loads its page anew when
    /// it is shown.
    private func isErrorOnScreen(of item: Int) -> Bool {
        collectionView.visibleCells.contains { cell in
            guard let cell = cell as? MangaPageCell else { return false }
            return cell.showsError && cell.pages == slots[item].pageIndices
        }
    }

    private func verticalOffset(for place: VerticalStripPlace) -> CGFloat? {
        guard let span = verticalSpan(of: place.item) else { return nil }
        return CGFloat(VerticalStripCalculator.offsetY(for: place, span: span, viewport: verticalViewport))
    }

    /// The page at the middle of the screen, or the one above when the middle falls between two pages.
    private var verticalCenterItem: Int? {
        let center = CGPoint(x: collectionView.bounds.midX, y: collectionView.bounds.midY)
        let aboveGap = CGPoint(x: center.x, y: center.y - flowLayout.minimumLineSpacing)
        return (collectionView.indexPathForItem(at: center) ?? collectionView.indexPathForItem(at: aboveGap))?.item
    }

    /// Resolves the reader's page after a scroll, or `nil` when the scroll was not the reader's.
    private func settledVerticalItem() -> Int? {
        guard !isAnimatingToVerticalPlace else { return nil }
        if case let .landing(place) = verticalHold,
           let offsetY = verticalOffset(for: place),
           abs(collectionView.contentOffset.y - offsetY) < 0.5
        {
            return nil
        }
        if isStillAtBottom {
            return SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots)
        }
        if let onScreen = verticalItemsOnScreen {
            firstVerticalItemFromAbove = VerticalStripCalculator.firstItemFromAbove(
                firstVerticalItemFromAbove,
                onScreen: onScreen
            )
        }
        guard let centerItem = verticalCenterItem else { return nil }
        let heldItem: Int?
        if case .none = verticalHold {
            heldItem = nil
        } else {
            heldItem = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots)
        }
        let settled = VerticalStripCalculator.readerItem(
            centerItem: centerItem,
            heldItem: heldItem,
            heldSpan: heldItem.flatMap(verticalSpan),
            itemCount: slots.count,
            viewport: verticalViewport
        )
        verticalHold = settled.isHeld ? .page : .none
        return settled.item
    }

    private func handleTap(normalizedX: CGFloat, anchor: VolumeBoundaryAnchor? = nil) {
        let animated = PageTurnAnimationPolicy.shouldAnimatePageTurn(instantPageTurns: instantPageTurns)
        let x = Double(normalizedX)
        if x < ReaderTapZone.leadingEdgeThreshold || x > ReaderTapZone.trailingEdgeThreshold {
            beginTurn(at: touchDownRecorder.tapBegan)
        }
        if x < ReaderTapZone.leadingEdgeThreshold {
            switch layoutMode {
            case .vertical:
                stepBackward(animated: animated, anchor: anchor, interaction: .tap)
            case .single, .doubleSpread, .compare:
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
            case .single, .doubleSpread, .compare:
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
        if direction == .next {
            recordSinglePageCompletionIfNeeded()
        }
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
        #if DEBUG
        if PaintBench.isRequested {
            Task { await PaintBench(controller: self).run() }
        }
        #endif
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
        turnClock.pressKey(now: ProcessInfo.processInfo.systemUptime)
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
        let ownSlotPages: [Int]
        var additionalPages = additionalPages
        if let slotIdx = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots) {
            ownSlotPages = slots[slotIdx].pageIndices
            if layoutMode == .doubleSpread, !prefetchCache.holdsStrips {
                // First, since the cache takes only as many as it has room for.
                additionalPages.insert(
                    contentsOf: SpreadLayoutCalculator.pagesOfNextTwoSlots(after: slotIdx, in: slots),
                    at: 0
                )
            }
        } else {
            ownSlotPages = [currentPageIndex]
        }
        let mergedAdditional: [Int]
        if let pending = latestPrefetchRequest,
           pending.editionKey == currentEdition.key,
           pending.centerPage == currentPageIndex,
           pending.companion?.editionKey == companionEdition?.key
        {
            mergedAdditional = pending.additionalPages + additionalPages
        } else {
            mergedAdditional = additionalPages
        }
        let compareWindow = makeComparePrefetchWindow(
            centerPage: currentPageIndex,
            additionalActivePages: mergedAdditional
        )
        latestPrefetchRequest = PendingPrefetchRequest(
            centerPage: currentPageIndex,
            priorityPages: ownSlotPages,
            pageCount: activePageCount,
            editionKey: currentEdition.key,
            provider: provider,
            additionalPages: mergedAdditional,
            companion: compareWindow
        )
        if !isDispatchingPrefetch {
            isDispatchingPrefetch = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isDispatchingPrefetch = false }
                while let request = self.latestPrefetchRequest {
                    self.latestPrefetchRequest = nil
                    await self.prefetchCache.prefetch(
                        around: request.centerPage,
                        pageCount: request.pageCount,
                        editionKey: request.editionKey,
                        provider: request.provider,
                        additionalPages: request.additionalPages,
                        priorityPages: request.priorityPages,
                        companion: request.companion
                    )
                }
            }
        }
        reportPagesOnScreen()
        measureAheadOnceAtRest()
    }

    private func makeComparePrefetchWindow(
        centerPage: Int,
        additionalActivePages: [Int] = []
    ) -> ComparePrefetchWindow? {
        guard layoutMode == .compare,
              let compEdition = companionEdition,
              let compProvider = companionProvider,
              compEdition.key != currentEdition.key,
              !slots.isEmpty
        else {
            return nil
        }

        var orderedActiveSlots: [Int] = []
        if let centerSlot = SpreadLayoutCalculator.slotIndex(forPage: centerPage, in: slots) {
            orderedActiveSlots.append(centerSlot)
            for distance in 1...3 {
                let forward = centerSlot + distance
                if forward < slots.count {
                    orderedActiveSlots.append(forward)
                }
                let backward = centerSlot - distance
                if backward >= 0 {
                    orderedActiveSlots.append(backward)
                }
            }
        }
        for page in additionalActivePages {
            if let slotIdx = SpreadLayoutCalculator.slotIndex(forPage: page, in: slots) {
                orderedActiveSlots.append(slotIdx)
            }
        }

        var seen = Set<Int>()
        var companionPages: [Int] = []
        for slotIdx in orderedActiveSlots {
            guard slots.indices.contains(slotIdx),
                  case let .compare(_, companion) = slots[slotIdx],
                  case let .aligned(companionPage, _) = companion,
                  companionPage >= 0,
                  companionPage < compProvider.pageCount,
                  seen.insert(companionPage).inserted
            else {
                continue
            }
            companionPages.append(companionPage)
        }

        return ComparePrefetchWindow(
            editionKey: compEdition.key,
            pageIndices: companionPages,
            provider: compProvider
        )
    }

    /// Tells the cache what the reader is looking at, so that the strips there are the first to be made
    /// wide enough to read. Cells come and go several at a time, so it waits for them to settle.
    private func reportPagesOnScreen() {
        guard !isReportingPagesOnScreen else { return }
        isReportingPagesOnScreen = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isReportingPagesOnScreen = false
            // A cell can come into view with its pages, and then no load ends that would uncover it.
            self.removeTurnCoverIfLoaded()
            // Out of the window nobody is reading, and `viewDidAppear` reports again.
            guard let provider = self.currentProvider,
                  self.activePageCount > 0,
                  self.viewIfLoaded?.window != nil
            else { return }
            await self.prefetchCache.setPagesOnScreen(
                self.pagesOnScreen,
                pageCount: self.activePageCount,
                editionKey: self.currentEdition.key,
                provider: provider
            )
        }
    }

    /// The pages of the reader's own slot, and then the others in view.
    private var pagesOnScreen: [Int] {
        let ownSlot = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots)
        let visibleSlots = collectionView.indexPathsForVisibleItems
            .filter { $0.item < slots.count }
            .map(slotIndex(at:))
            .sorted()
        let shownSlots = [ownSlot].compactMap { $0 } + visibleSlots.filter { $0 != ownSlot }
        return shownSlots.flatMap { slots[$0].pageIndices }
    }

    private func slotIndex(at indexPath: IndexPath) -> Int {
        SpreadLayoutCalculator.slotIndex(
            forDisplayIndex: indexPath.item,
            slotCount: slots.count,
            direction: readingDirection,
            mode: layoutMode
        )
    }

    /// Shows a strip at reading width in place of the narrow one, or of the spinner if it came first.
    private func showStrip(_ image: UIImage, editionKey: String, pageIndex: Int) {
        guard layoutMode != .compare, editionKey == currentEdition.key else { return }
        for case let cell as MangaPageCell in collectionView.visibleCells where cell.pages.contains(pageIndex) {
            if cell.image(forPage: pageIndex) == nil {
                cell.applyImage(image, forPage: pageIndex, expectedToken: cell.configurationToken)
                recordDecodedImageMetrics(image, editionKey: editionKey, pageIndex: pageIndex)
            } else {
                cell.replaceImage(image, forPage: pageIndex)
            }
        }
        removeTurnCoverIfLoaded()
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
        // The first one stays. A page fitted to whole pixels and its original differ by a fraction, which
        // would move everything below a strip.
        pageAspectRatios[editionKey, default: [:]][pageIndex] = previousRatio ?? ratio
        if editionKey == currentEdition.key, layoutMode == .vertical, previousRatio == nil {
            // Pages that load together settle in one pass. Laying out for each would push the next page
            // off screen, and cancel its load, just before it arrived.
            needsVerticalRelayout = true
            view.setNeedsLayout()
        }

        if SpreadLayoutCalculator.isLandscape(width: width, height: height) {
            let inserted = landscapePagesByEdition[editionKey, default: []].insert(pageIndex).inserted
            if inserted {
                let updatedPages = landscapePagesByEdition[editionKey] ?? []
                onLandscapePagesChange?(editionKey, updatedPages)
                if editionKey == currentEdition.key {
                    if layoutMode == .doubleSpread {
                        handleDoubleSpreadLandscapeDiscovery()
                    }
                    emitState()
                }
            }
        }
    }

    private var isHorizontalScrollInteractionActive: Bool {
        collectionView.isTracking
            || collectionView.isDragging
            || collectionView.isDecelerating
            || isUserScrollSessionActive
            || isAnimatingHorizontalScroll
    }

    private func handleDoubleSpreadLandscapeDiscovery() {
        guard layoutMode == .doubleSpread else { return }
        if isHorizontalScrollInteractionActive {
            scheduleDeferredDoubleSpreadRelayout()
            return
        }
        applyDoubleSpreadLandscapeRelayout()
    }

    private func scheduleDeferredDoubleSpreadRelayout() {
        hasPendingDoubleSpreadRelayout = true
        guard deferredDoubleSpreadRelayoutTask == nil else { return }
        deferredDoubleSpreadRelayoutTask = Task { @MainActor [weak self] in
            defer { self?.deferredDoubleSpreadRelayoutTask = nil }
            while let self, !Task.isCancelled, self.hasPendingDoubleSpreadRelayout {
                if !self.isHorizontalScrollInteractionActive {
                    self.flushPendingDoubleSpreadRelayoutIfNeeded()
                    return
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    private func clearPendingDoubleSpreadRelayout() {
        hasPendingDoubleSpreadRelayout = false
        deferredDoubleSpreadRelayoutTask?.cancel()
        deferredDoubleSpreadRelayoutTask = nil
    }

    private func flushPendingDoubleSpreadRelayoutIfNeeded() {
        guard hasPendingDoubleSpreadRelayout, !isHorizontalScrollInteractionActive else { return }
        clearPendingDoubleSpreadRelayout()
        guard layoutMode == .doubleSpread else { return }
        applyDoubleSpreadLandscapeRelayout()
        emitState()
    }

    /// Applies a double-spread slot rebuild after discovering a landscape page. When the current
    /// slot's pages did not change, updates surrounding items via `performBatchUpdates` with RTL
    /// offset compensation so the visible cell keeps its zoom scale and scroll offset intact.
    private func applyDoubleSpreadLandscapeRelayout() {
        let oldSlots = slots
        let newSlots = SpreadLayoutCalculator.buildSlots(
            pageCount: activePageCount,
            landscapePages: currentLandscapePages,
            mode: layoutMode,
            regroupBreakpoints: currentRegroupBreakpoints
        )
        guard newSlots != oldSlots else { return }

        guard isViewLoaded,
              hasPerformedInitialScroll,
              currentProvider != nil,
              collectionView.bounds.width > 0,
              collectionView.numberOfItems(inSection: 0) == oldSlots.count,
              let diff = SpreadLayoutCalculator.anchorPreservingDisplayDiff(
                  from: oldSlots,
                  to: newSlots,
                  anchorPage: currentPageIndex,
                  direction: readingDirection,
                  mode: layoutMode
              )
        else {
            slots = newSlots
            if isViewLoaded {
                reloadKeepingCurrentPage()
            }
            return
        }

        guard diff.hasChanges else {
            slots = newSlots
            return
        }

        let oldAnchorPath = IndexPath(item: diff.oldAnchorDisplayIndex, section: 0)
        let newAnchorPath = IndexPath(item: diff.newAnchorDisplayIndex, section: 0)
        let anchorCell = collectionView.cellForItem(at: oldAnchorPath) as? MangaPageCell
        let savedZoomState = anchorCell?.currentZoomState
        let activeLoadingAnchorPages = anchorCell?.pagesWithoutImage.filter {
            anchorCell?.isLoading(forPage: $0) == true
        } ?? []

        let pageWidth = collectionView.bounds.width
        let maxNewOffsetX = max(0, CGFloat(max(newSlots.count - 1, 0)) * pageWidth)
        let compensatedOffsetX = min(
            max(CGFloat(diff.newAnchorDisplayIndex) * pageWidth, 0),
            maxNewOffsetX
        )
        let targetOffset = CGPoint(x: compensatedOffsetX, y: collectionView.contentOffset.y)

        if oldAnchorPath == newAnchorPath {
            cellLoadTasks.cancelAll { $0 != oldAnchorPath }
        } else {
            cellLoadTasks.cancelAll()
        }

        let deletes = diff.deletedDisplayIndices.map { IndexPath(item: $0, section: 0) }
        let inserts = diff.insertedDisplayIndices.map { IndexPath(item: $0, section: 0) }

        isPreservingZoomDuringSlotUpdate = true
        flowLayout.pendingBatchUpdateContentOffset = targetOffset
        defer {
            flowLayout.pendingBatchUpdateContentOffset = nil
            isPreservingZoomDuringSlotUpdate = false
        }

        performProgrammaticScroll {
            UIView.performWithoutAnimation {
                slots = newSlots
                collectionView.performBatchUpdates({
                    if !deletes.isEmpty {
                        collectionView.deleteItems(at: deletes)
                    }
                    if !inserts.isEmpty {
                        collectionView.insertItems(at: inserts)
                    }
                })
                if abs(collectionView.contentOffset.x - targetOffset.x) > 0.5 {
                    collectionView.contentOffset = targetOffset
                }
                collectionView.layoutIfNeeded()
                if let savedZoomState,
                   savedZoomState.zoomScale > 1.001,
                   let refreshedCell = collectionView.cellForItem(at: newAnchorPath) as? MangaPageCell,
                   abs(refreshedCell.currentZoomState.zoomScale - savedZoomState.zoomScale) > 0.001
                       || abs(refreshedCell.currentZoomState.contentOffset.x - savedZoomState.contentOffset.x) > 0.5
                       || abs(refreshedCell.currentZoomState.contentOffset.y - savedZoomState.contentOffset.y) > 0.5
                {
                    refreshedCell.restoreZoomState(savedZoomState)
                }
            }
        }

        if oldAnchorPath != newAnchorPath,
           !activeLoadingAnchorPages.isEmpty,
           let refreshedCell = collectionView.cellForItem(at: newAnchorPath) as? MangaPageCell
        {
            for page in activeLoadingAnchorPages where refreshedCell.image(forPage: page) == nil {
                retryPage(page, in: refreshedCell)
            }
        }
        removeTurnCoverIfLoaded()
    }

    private static func aspectRatio(for image: UIImage) -> CGFloat? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        return image.size.width / image.size.height
    }

    /// Whether the pages can be moving because the reader moves them. After a size change they are still laid
    /// out for the old one, and their offsets mean nothing.
    private var canReaderBeScrolling: Bool {
        !isProgrammaticScroll && collectionView.bounds.size == lastLayoutSize
    }

    private func updateSettledPageFromScroll() {
        guard canReaderBeScrolling, !slots.isEmpty else { return }

        let resolvedSlotIndex: Int?
        switch layoutMode {
        case .single, .doubleSpread, .compare:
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
            resolvedSlotIndex = settledVerticalItem()
        }

        guard let slotIdx = resolvedSlotIndex, slots.indices.contains(slotIdx) else { return }
        let newPage = slots[slotIdx].settledPage(from: currentPageIndex)
        guard newPage != currentPageIndex || isCurrentPageUnsaved else {
            settleEndOfVolume()
            return
        }
        saveUnsavedPage(beforeGoingTo: newPage)
        if newPage != currentPageIndex {
            currentPageBegan = turnClock.began
        }
        currentPageIndex = newPage
        isEndOfVolumeOpen = false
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
        pageRetryTasks.cancelAll()
    }

    private func emitState() {
        onStateChange?(currentSnapshot)
    }

    /// Saves the page that loading put on screen, when the reader goes on to another. That can be the page saved
    /// last, and a turn back to it would look like no turn at all without the one in between.
    private func saveUnsavedPage(beforeGoingTo page: Int) {
        guard isCurrentPageUnsaved, page != currentPageIndex else { return }
        emitProgress()
    }

    private func emitProgress() {
        isCurrentPageUnsaved = false
        let total = activePageCount
        guard total > 0 else { return }
        singlePageCompletion.markProgressEmitted()
        let completed = !isEndOfVolumeOpen && SpreadLayoutCalculator.isCompleted(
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
        onProgressChange?(progress, currentPageBegan)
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
        showPages(in: cell, at: indexPath)
        return cell
    }

    /// The narrow page comes first. Only a cell on screen may hold a strip at reading width, since one
    /// kept for later or for reuse would hold it long after the cache has let go.
    private func imageAtHand(forPage page: Int, in cell: MangaPageCell) -> UIImage? {
        cell.image(forPage: page)
            ?? prefetchCache.cachedPage(editionKey: currentEdition.key, pageIndex: page)
            ?? prefetchCache.cachedStrip(editionKey: currentEdition.key, pageIndex: page)
    }

    private func showStripsAtHand(in cell: MangaPageCell) {
        guard layoutMode != .compare else { return }
        for page in cell.pages {
            if let strip = prefetchCache.cachedStrip(editionKey: currentEdition.key, pageIndex: page) {
                cell.replaceImage(strip, forPage: page)
            }
        }
    }

    /// Fills the cell with the images at hand and starts loading the rest.
    private func showPages(in cell: MangaPageCell, at indexPath: IndexPath) {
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
            cell.onRetryPage = nil
            cell.onRetrySide = nil
            cell.configure(
                slot: slot,
                readingDirection: readingDirection,
                leadingImage: nil,
                trailingImage: nil
            )
            return
        }

        if case let .compare(activePage, companion) = slot {
            showComparePages(
                activePage: activePage,
                companion: companion,
                slot: slot,
                in: cell,
                at: indexPath
            )
            return
        }

        let leadingImage: UIImage?
        let trailingImage: UIImage?
        var cachedHitsToInspect: [(Int, UIImage)] = []
        switch slot {
        case let .single(page):
            leadingImage = imageAtHand(forPage: page, in: cell)
            trailingImage = nil
            if let leadingImage {
                settledInitialSlotPages.insert(page)
                if pageAspectRatios[editionKey]?[page] == nil {
                    cachedHitsToInspect.append((page, leadingImage))
                }
            }
        case let .pair(leading, trailing):
            leadingImage = imageAtHand(forPage: leading, in: cell)
            trailingImage = imageAtHand(forPage: trailing, in: cell)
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
        case .compare:
            return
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

        for (page, image) in zip(slot.pageIndices, [leadingImage, trailingImage]) where image != nil {
            // The prefetch may have loaded it since it failed.
            noteLoad(ofPage: page, editionKey: editionKey, hasSucceeded: true)
        }
        let token = cell.configure(
            slot: slot,
            readingDirection: readingDirection,
            leadingImage: leadingImage,
            trailingImage: trailingImage,
            unreliablePages: Set(slot.pageIndices.filter {
                unreliablePages.contains(PageCacheKey(editionKey: editionKey, pageIndex: $0))
            })
        )
        if leadingImage != nil || trailingImage != nil {
            initialLoadTracker.markPageRendered()
            if case let .single(page) = slot, leadingImage != nil, editionKey == currentEdition.key {
                singlePageCompletion.markPageDisplayed(pageIndex: page, pageCount: activePageCount)
            }
        }
        cell.onSingleTapPoint = { [weak self, weak cell] normalizedX, locationInCell in
            guard let self else { return }
            let anchor = cell.flatMap { self.normalizedAnchor(forPointInView: $0.convert(locationInCell, to: self.view)) }
            self.handleTap(normalizedX: normalizedX, anchor: anchor)
        }
        cell.onRetrySide = nil
        cell.onStopWaitingForPartner = { [weak self] latePages in
            for page in latePages {
                self?.noteLoad(ofPage: page, editionKey: editionKey, hasSucceeded: false)
            }
            self?.removeTurnCoverIfLoaded()
        }
        cell.onRetryPage = { [weak self, weak cell] page in
            guard let self, let cell else { return }
            self.retryPage(page, in: cell)
        }

        // Asked of the cell, not the cache: a page decoded since the cell was filled is in the cache, and
        // would be taken for one the cell shows.
        let missingPages = cell.pagesWithoutImage

        cellLoadTasks.cancel(for: indexPath)
        // A cell laid out as the reader closes would show the refused load as an error.
        if !missingPages.isEmpty, !prefetchCache.isClosed, let provider = currentProvider {
            let cache = prefetchCache
            let isCurrentSlot = slot.pageIndices.contains(currentPageIndex)
            let loadTask = Task { @MainActor [weak self, weak cell] in
                defer {
                    self?.cellLoadTasks.completeIfMatching(for: indexPath, token: token)
                }
                await withTaskGroup(of: (Int, Result<UIImage, Error>).self) { group in
                    for page in missingPages {
                        group.addTask {
                            await (page, Self.loadImage(
                                forPage: page,
                                editionKey: editionKey,
                                provider: provider,
                                cache: cache,
                                blocksPrefetches: isCurrentSlot
                            ))
                        }
                    }

                    for await (page, result) in group {
                        guard !Task.isCancelled else { return }
                        switch result {
                        case let .success(image):
                            self?.noteLoad(ofPage: page, editionKey: editionKey, hasSucceeded: true)
                            self?.initialLoadTracker.markPageRendered()
                            if let self, self.currentEdition.key == editionKey {
                                self.singlePageCompletion.markPageDisplayed(
                                    pageIndex: page,
                                    pageCount: self.activePageCount
                                )
                            }
                            self?.settledInitialSlotPages.insert(page)
                            cell?.applyImage(image, forPage: page, expectedToken: token)
                            // The strip may have come in while the narrow page was on its way.
                            if let self, let cell, cell.configurationToken == token,
                               self.collectionView.visibleCells.contains(cell)
                            {
                                self.showStripsAtHand(in: cell)
                            }
                            self?.recordDecodedImageMetrics(image, editionKey: editionKey, pageIndex: page)
                            self?.notifyFirstContentReadyIfNeeded()
                        case .failure:
                            self?.noteLoad(ofPage: page, editionKey: editionKey, hasSucceeded: false)
                            cell?.showError("Unable to load page \(page + 1).", forPage: page, expectedToken: token)
                            self?.settleEndOfVolume()
                            if let self,
                               let onInitialPageLoadFailure = self.onInitialPageLoadFailure,
                               let failureMessage = self.initialLoadTracker.failureMessageIfInitialLoad(
                                   failedPage: page,
                                   currentPageIndex: self.currentPageIndex
                               )
                            {
                                onInitialPageLoadFailure(failureMessage)
                            } else if let self, !self.initialLoadTracker.didReportInitialLoadFailure {
                                self.settledInitialSlotPages.insert(page)
                                self.notifyFirstContentReadyIfNeeded()
                            }
                        }
                        self?.removeTurnCoverIfLoaded()
                    }
                }
            }
            cellLoadTasks.register(for: indexPath, token: token, task: loadTask)
        }
    }

    private func showComparePages(
        activePage: Int,
        companion: CompareCompanionSlot,
        slot: PageSlot,
        in cell: MangaPageCell,
        at indexPath: IndexPath
    ) {
        struct SideLoadRequest {
            let side: MangaPageSide
            let editionKey: String
            let pageIndex: Int
            let provider: any PageProvider
            let isActive: Bool
        }

        let activeEditionKey = currentEdition.key
        let activeSide = activePaneSide
        let companionSide = companionPaneSide
        let activeImage = cell.image(forSide: activeSide)
            ?? prefetchCache.cachedPage(editionKey: activeEditionKey, pageIndex: activePage)

        let compEdition = companionEdition
        let alignedCompanionPage: Int?
        let companionImage: UIImage?
        if case let .aligned(pageIndex, _) = companion, let compEdition {
            alignedCompanionPage = pageIndex
            companionImage = cell.image(forSide: companionSide)
                ?? prefetchCache.cachedPage(editionKey: compEdition.key, pageIndex: pageIndex)
        } else {
            alignedCompanionPage = nil
            companionImage = nil
        }

        var cachedHitsToInspect: [(String, Int, UIImage)] = []
        if let activeImage {
            settledInitialSlotPages.insert(activePage)
            if pageAspectRatios[activeEditionKey]?[activePage] == nil {
                cachedHitsToInspect.append((activeEditionKey, activePage, activeImage))
            }
        }
        if let companionImage,
           let compEdition,
           let alignedCompanionPage,
           pageAspectRatios[compEdition.key]?[alignedCompanionPage] == nil
        {
            cachedHitsToInspect.append((compEdition.key, alignedCompanionPage, companionImage))
        }
        if !cachedHitsToInspect.isEmpty || activeImage != nil {
            Task { @MainActor [weak self] in
                for (key, page, image) in cachedHitsToInspect {
                    self?.recordDecodedImageMetrics(image, editionKey: key, pageIndex: page)
                }
                self?.notifyFirstContentReadyIfNeeded()
            }
        }

        comparedEditions = compEdition.map { ComparedEditions(read: activeEditionKey, companion: $0.key) }
        var corrections: [MangaPageSide: PageCorrection] = [:]
        if let companionImage, let compEdition, let alignedCompanionPage {
            let read = PagePlace(editionKey: activeEditionKey, page: activePage)
            let shown = PagePlace(editionKey: compEdition.key, page: alignedCompanionPage)
            if let activeImage { noteShape(of: activeImage, at: read) }
            noteShape(of: companionImage, at: shown)
            corrections[companionSide] = companionCorrection(shown, beside: read)
        }
        let token = cell.configure(
            slot: slot,
            readingDirection: readingDirection,
            leadingImage: activeImage,
            trailingImage: companionImage,
            corrections: corrections
        )
        if activeImage != nil {
            initialLoadTracker.markPageRendered()
            singlePageCompletion.markPageDisplayed(pageIndex: activePage, pageCount: activePageCount)
        }

        cell.onSingleTapPoint = { [weak self, weak cell] normalizedX, locationInCell in
            guard let self else { return }
            let anchor = cell.flatMap { self.normalizedAnchor(forPointInView: $0.convert(locationInCell, to: self.view)) }
            self.handleTap(normalizedX: normalizedX, anchor: anchor)
        }
        cell.onRetryPage = nil
        cell.onStopWaitingForPartner = nil
        cell.onRetrySide = { [weak self, weak cell] side in
            guard let self, let cell else { return }
            self.retryCompareSide(side, in: cell)
        }

        var sideRequests: [SideLoadRequest] = []
        if cell.image(forSide: activeSide) == nil, !prefetchCache.isClosed, let activeProvider = currentProvider {
            sideRequests.append(SideLoadRequest(
                side: activeSide,
                editionKey: activeEditionKey,
                pageIndex: activePage,
                provider: activeProvider,
                isActive: true
            ))
        }

        if let alignedCompanionPage,
           let compEdition,
           cell.image(forSide: companionSide) == nil,
           !prefetchCache.isClosed
        {
            if let compProvider = companionProvider {
                sideRequests.append(SideLoadRequest(
                    side: companionSide,
                    editionKey: compEdition.key,
                    pageIndex: alignedCompanionPage,
                    provider: compProvider,
                    isActive: false
                ))
            } else {
                cell.showError(
                    "'\(compEdition.label)' is not available offline.",
                    forSide: companionSide,
                    token: token
                )
            }
        }

        cellLoadTasks.cancel(for: indexPath)
        guard !sideRequests.isEmpty else { return }

        let cache = prefetchCache
        let isCurrentSlot = activePage == currentPageIndex
        let loadTask = Task { @MainActor [weak self, weak cell] in
            defer {
                self?.cellLoadTasks.completeIfMatching(for: indexPath, token: token)
            }
            await withTaskGroup(of: (MangaPageSide, String, Int, Bool, Result<UIImage, Error>).self) { group in
                for request in sideRequests {
                    group.addTask {
                        let result = await Self.loadImage(
                            forPage: request.pageIndex,
                            editionKey: request.editionKey,
                            provider: request.provider,
                            cache: cache,
                            blocksPrefetches: isCurrentSlot
                        )
                        return (request.side, request.editionKey, request.pageIndex, request.isActive, result)
                    }
                }

                for await (side, editionKey, page, isActive, result) in group {
                    guard !Task.isCancelled else { return }
                    defer { self?.removeTurnCoverIfLoaded() }
                    switch result {
                    case let .success(image):
                        // Before the correction is chosen, since a wide page has none.
                        self?.recordDecodedImageMetrics(image, editionKey: editionKey, pageIndex: page)
                        let correction = isActive ? nil : self?.companionCorrection(
                            PagePlace(editionKey: editionKey, page: page),
                            beside: PagePlace(editionKey: activeEditionKey, page: activePage)
                        )
                        cell?.setImage(image, forSide: side, token: token, correction: correction)
                        if isActive {
                            self?.initialLoadTracker.markPageRendered()
                            if let self, self.currentEdition.key == editionKey {
                                self.singlePageCompletion.markPageDisplayed(
                                    pageIndex: page,
                                    pageCount: self.activePageCount
                                )
                            }
                            self?.settledInitialSlotPages.insert(page)
                            self?.notifyFirstContentReadyIfNeeded()
                        }
                    case .failure:
                        cell?.showError("Unable to load page \(page + 1).", forSide: side, token: token)
                        guard isActive else { continue }
                        if let self,
                           let onInitialPageLoadFailure = self.onInitialPageLoadFailure,
                           let failureMessage = self.initialLoadTracker.failureMessageIfInitialLoad(
                               failedPage: page,
                               currentPageIndex: self.currentPageIndex
                           )
                        {
                            onInitialPageLoadFailure(failureMessage)
                        } else if let self, !self.initialLoadTracker.didReportInitialLoadFailure {
                            self.settledInitialSlotPages.insert(page)
                            self.notifyFirstContentReadyIfNeeded()
                        }
                    }
                }
            }
        }
        cellLoadTasks.register(for: indexPath, token: token, task: loadTask)
    }

    private func retryCompareSide(_ side: MangaPageSide, in cell: MangaPageCell) {
        let cellToken = cell.configurationToken
        guard let indexPath = collectionView.indexPath(for: cell) else { return }
        let idx = slotIndex(at: indexPath)
        guard slots.indices.contains(idx),
              case let .compare(activePage, companion) = slots[idx],
              cell.image(forSide: side) == nil,
              !prefetchCache.isClosed
        else {
            return
        }

        let isActive = (side == activePaneSide)
        let activeEditionKey = currentEdition.key
        let editionKey: String
        let page: Int
        let provider: any PageProvider
        if isActive {
            guard let activeProvider = currentProvider else { return }
            editionKey = currentEdition.key
            page = activePage
            provider = activeProvider
        } else {
            guard case let .aligned(companionPage, _) = companion,
                  let compEdition = companionEdition
            else {
                return
            }
            guard let resolvedProvider = companionProvider ?? providerFactory(compEdition) else {
                cell.showError(
                    "'\(compEdition.label)' is not available offline.",
                    forSide: side,
                    token: cellToken
                )
                return
            }
            if companionProvider == nil {
                companionProvider = resolvedProvider
                prefetchAroundCurrentPage()
            }
            editionKey = compEdition.key
            page = companionPage
            provider = resolvedProvider
        }

        let cache = prefetchCache
        let isCurrentSlot = activePage == currentPageIndex
        let retryKey = PageRetryKey(token: cellToken, side: side)
        let attemptToken = UUID()

        cell.setLoading(forSide: side, token: cellToken)

        let retryTask = Task { @MainActor [weak self, weak cell] in
            defer {
                self?.pageRetryTasks.completeIfMatching(for: retryKey, token: attemptToken)
            }
            let result = await Self.loadImage(
                forPage: page,
                editionKey: editionKey,
                provider: provider,
                cache: cache,
                blocksPrefetches: isCurrentSlot
            )
            guard !Task.isCancelled else { return }
            switch result {
            case let .success(image):
                // Before the correction is chosen, since a wide page has none.
                self?.recordDecodedImageMetrics(image, editionKey: editionKey, pageIndex: page)
                let correction = isActive ? nil : self?.companionCorrection(
                    PagePlace(editionKey: editionKey, page: page),
                    beside: PagePlace(editionKey: activeEditionKey, page: activePage)
                )
                cell?.setImage(image, forSide: side, token: cellToken, correction: correction)
                if isActive {
                    self?.initialLoadTracker.markPageRendered()
                    if let self, self.currentEdition.key == editionKey {
                        self.singlePageCompletion.markPageDisplayed(
                            pageIndex: page,
                            pageCount: self.activePageCount
                        )
                    }
                    self?.settledInitialSlotPages.insert(page)
                    self?.notifyFirstContentReadyIfNeeded()
                }
            case .failure:
                cell?.showError("Unable to load page \(page + 1).", forSide: side, token: cellToken)
            }
            self?.removeTurnCoverIfLoaded()
        }
        pageRetryTasks.register(for: retryKey, token: attemptToken, task: retryTask)
    }

    /// Reloads only `page` inside `cell` without disturbing a loaded sibling half or active zoom.
    private func retryPage(_ page: Int, in cell: MangaPageCell) {
        let cellToken = cell.configurationToken
        guard cell.pages.contains(page),
              cell.image(forPage: page) == nil,
              !prefetchCache.isClosed,
              let provider = currentProvider
        else {
            return
        }

        let side: MangaPageSide
        if let indexPath = collectionView.indexPath(for: cell),
           slots.indices.contains(slotIndex(at: indexPath))
        {
            switch slots[slotIndex(at: indexPath)] {
            case .single:
                side = .left
            case let .pair(leading, trailing):
                if page == leading {
                    side = readingDirection == .rtl ? .right : .left
                } else if page == trailing {
                    side = readingDirection == .rtl ? .left : .right
                } else {
                    return
                }
            case .compare:
                return
            }
        } else {
            side = .left
        }

        let editionKey = currentEdition.key
        let cache = prefetchCache
        let isCurrentSlot = cell.pages.contains(currentPageIndex)
        let retryKey = PageRetryKey(token: cellToken, side: side)
        let attemptToken = UUID()

        cell.showLoading(forPage: page, expectedToken: cellToken)

        let retryTask = Task { @MainActor [weak self, weak cell] in
            defer {
                self?.pageRetryTasks.completeIfMatching(for: retryKey, token: attemptToken)
            }
            let result = await Self.loadImage(
                forPage: page,
                editionKey: editionKey,
                provider: provider,
                cache: cache,
                blocksPrefetches: isCurrentSlot
            )
            guard !Task.isCancelled else { return }
            switch result {
            case let .success(image):
                self?.noteLoad(ofPage: page, editionKey: editionKey, hasSucceeded: true)
                self?.initialLoadTracker.markPageRendered()
                self?.settledInitialSlotPages.insert(page)
                cell?.applyImage(image, forPage: page, expectedToken: cellToken)
                if let self, let cell, cell.configurationToken == cellToken,
                   self.collectionView.visibleCells.contains(cell)
                {
                    self.showStripsAtHand(in: cell)
                }
                self?.recordDecodedImageMetrics(image, editionKey: editionKey, pageIndex: page)
                self?.notifyFirstContentReadyIfNeeded()
            case .failure:
                self?.noteLoad(ofPage: page, editionKey: editionKey, hasSucceeded: false)
                cell?.showError("Unable to load page \(page + 1).", forPage: page, expectedToken: cellToken)
                self?.settleEndOfVolume()
            }
            self?.removeTurnCoverIfLoaded()
        }
        pageRetryTasks.register(for: retryKey, token: attemptToken, task: retryTask)
    }

    /// Loads a page for a cell on screen. A load can be cancelled while the cell still waits for it, so
    /// one cancelled by anything but the caller is asked for once more, and then counts as failed.
    private nonisolated static func loadImage(
        forPage page: Int,
        editionKey: String,
        provider: any PageProvider,
        cache: PagePrefetchCache,
        blocksPrefetches: Bool
    ) async -> Result<UIImage, Error> {
        var canRetry = true
        while true {
            do {
                return .success(try await cache.image(
                    for: page,
                    editionKey: editionKey,
                    provider: provider,
                    priority: blocksPrefetches ? .userInitiated : .utility,
                    blocksPrefetches: blocksPrefetches
                ))
            } catch {
                let wasCancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                guard wasCancelled, canRetry, !Task.isCancelled else { return .failure(error) }
                canRetry = false
            }
        }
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
        case .single, .doubleSpread, .compare:
            return boundsSize

        case .vertical:
            let slotIndex = SpreadLayoutCalculator.slotIndex(
                forDisplayIndex: indexPath.item,
                slotCount: slots.count,
                direction: readingDirection,
                mode: layoutMode
            )
            let pageIndex = slots.indices.contains(slotIndex) ? slots[slotIndex].primaryPageIndex : indexPath.item
            itemsWithGuessedHeight.remove(indexPath.item)
            if let ratio = pageAspectRatios[currentEdition.key]?[pageIndex], ratio > 0 {
                return CGSize(width: boundsSize.width, height: max(boundsSize.width / ratio, 120))
            }
            if let cached = prefetchCache.cachedImage(editionKey: currentEdition.key, pageIndex: pageIndex),
               let ratio = Self.aspectRatio(for: cached), ratio > 0
            {
                return CGSize(width: boundsSize.width, height: max(boundsSize.width / ratio, 120))
            }
            itemsWithGuessedHeight.insert(indexPath.item)
            return CGSize(width: boundsSize.width, height: boundsSize.width * 1.45)
        }
    }

    /// The collection view keeps some cells that leave the screen and shows them again without asking
    /// for them, so a load cancelled on the way out is started again here.
    public func collectionView(
        _ collectionView: UICollectionView,
        willDisplay cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        guard let mangaCell = cell as? MangaPageCell else { return }
        mangaCell.isInView = !isAppInBackground
        mangaCell.isCovered = turnCover != nil
        guard !isAwaitingInitialScrollPosition else { return }
        reportPagesOnScreen()
        if cellNeedsReloadOnWillDisplay(mangaCell, at: indexPath),
           cellLoadTasks.activeToken(for: indexPath) != mangaCell.configurationToken
        {
            showPages(in: mangaCell, at: indexPath)
        }
        updateCorrection(of: mangaCell, at: indexPath)
        showStripsAtHand(in: mangaCell)
    }

    private func cellNeedsReloadOnWillDisplay(_ cell: MangaPageCell, at indexPath: IndexPath) -> Bool {
        let idx = slotIndex(at: indexPath)
        guard slots.indices.contains(idx) else { return false }
        switch slots[idx] {
        case .single, .pair:
            return !cell.pagesWithoutImage.isEmpty
        case let .compare(_, companion):
            if cell.image(forSide: activePaneSide) == nil, !cell.showsError(forSide: activePaneSide) {
                return true
            }
            if case .aligned = companion,
               companionProvider != nil,
               cell.image(forSide: companionPaneSide) == nil,
               !cell.showsError(forSide: companionPaneSide)
            {
                return true
            }
            return false
        }
    }

    public func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        if let mangaCell = cell as? MangaPageCell {
            // The report can come late, once the cell is in view again for another slot.
            mangaCell.isInView = !isAppInBackground && collectionView.visibleCells.contains(mangaCell)
            cellLoadTasks.cancelIfMatching(for: indexPath, token: mangaCell.configurationToken)
            if !isPreservingZoomDuringSlotUpdate {
                let token = mangaCell.configurationToken
                pageRetryTasks.cancelAll { $0.token == token }
                mangaCell.resetZoom(animated: false)
            }
            if layoutMode != .compare {
                for page in mangaCell.pages {
                    if let narrow = prefetchCache.cachedPage(editionKey: currentEdition.key, pageIndex: page) {
                        mangaCell.replaceImage(narrow, forPage: page)
                    }
                }
            }
        }
        reportPagesOnScreen()
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if scrollView === collectionView {
            isUserScrollSessionActive = true
            isAnimatingHorizontalScroll = false
            // The pages under it have to follow the finger.
            removeTurnCover()
        }
        pendingLandAtEnd = false
        isAnimatingToVerticalPlace = false
        lastDragTouchPointInView = nil
        recordDragTouchLocation(from: scrollView)
        beginTurn(at: touchDownRecorder.dragBegan(scrollView.panGestureRecognizer))
        guard scrollView === collectionView,
              currentProvider != nil,
              !slots.isEmpty
        else {
            dragStartWasAtEnd = false
            dragStartWasAtStart = false
            return
        }

        switch layoutMode {
        case .single, .doubleSpread, .compare:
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
        case .single, .doubleSpread, .compare:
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
        if canReaderBeScrolling {
            turnClock.scroll(
                now: ProcessInfo.processInfo.systemUptime,
                isDriven: isAnimatingToVerticalPlace || scrollView.isDragging || scrollView.isDecelerating
            )
        }
        if layoutMode == .vertical {
            updateSettledPageFromScroll()
        }
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        lastDragTouchPointInView = nil
        if !decelerate {
            if scrollView === collectionView {
                isUserScrollSessionActive = false
            }
            updateSettledPageFromScroll()
            flushPendingDoubleSpreadRelayoutIfNeeded()
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if scrollView === collectionView {
            isUserScrollSessionActive = false
        }
        updateSettledPageFromScroll()
        flushPendingDoubleSpreadRelayoutIfNeeded()
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        isAnimatingToVerticalPlace = false
        if scrollView === collectionView {
            isAnimatingHorizontalScroll = false
        }
        updateSettledPageFromScroll()
        flushPendingDoubleSpreadRelayoutIfNeeded()
    }
}

// MARK: - Lining up two editions

/// The page read is drawn as it always is, and the other edition's page is drawn to line up with it:
/// docs/superpowers/specs/2026-12-21-page-matching-design.md.
extension MangaReaderViewController {
    struct PagePlace: Equatable {
        let editionKey: String
        let page: Int
    }

    /// A page of the edition in view, drawn to line up with `anchor`.
    private struct LinedUpPage {
        let page: Int
        let anchor: PagePlace
        let correction: PageCorrection
    }

    /// The keys of two editions beside each other in Compare Editions.
    struct ComparedEditions {
        let read: String
        let companion: String
    }

    /// The page beside `read` in Compare Editions.
    private struct ComparedPage {
        let read: PagePlace
        let companion: PagePlace
        let correction: PageCorrection?
    }

    /// A place to measure ahead at: the page the reader is on, and the edition a flip or a comparison shows it in.
    private struct PlaceToMeasure: Equatable {
        let read: PagePlace
        let otherEdition: String
    }

    /// What a flip lines another edition's page up with.
    private var pageRead: PagePlace {
        flipAnchor ?? PagePlace(editionKey: currentEdition.key, page: currentPageIndex)
    }

    private var isPressRapid: Bool {
        lastChangeOfPlace.map { $0.duration(to: .now) < rapidPress } ?? false
    }

    /// Whatever brought the reader to another page, that page is now the one read. Only a page still on screen as its
    /// flip drew it still stands for the one read before the flip.
    private func noteChangeOfPlace() {
        lastChangeOfPlace = .now
        flipAnchor = linedUpPage.flatMap { isOnScreenLinedUp($0) ? $0.anchor : nil }
        companionInView = companionAlreadyOnScreen
    }

    /// What the reader sees: the turn cover's pages alone, while it hides the cells.
    private var cellsOnScreen: [MangaPageCell] {
        turnCover.map { [$0.pagesView] } ?? mangaCellsInView
    }

    /// A page swiped to is on screen before it is the reader's. So is one turned back to before it has slid away, or
    /// while the turn cover still shows it.
    private var companionAlreadyOnScreen: ComparedPage? {
        let editions = if let turnCover { turnCover.comparedEditions } else { comparedEditions }
        guard let editions,
              let companion = cellsOnScreen.first(where: { $0.pages == [currentPageIndex] })?.companion
        else { return nil }
        return ComparedPage(
            read: PagePlace(editionKey: editions.read, page: currentPageIndex),
            companion: PagePlace(editionKey: editions.companion, page: companion.page),
            correction: companion.correction
        )
    }

    private func isOnScreenLinedUp(_ linedUp: LinedUpPage) -> Bool {
        linedUp.page == currentPageIndex && cellsOnScreen.contains {
            $0.pages == [linedUp.page] && $0.correction(forSide: .left) == linedUp.correction
        }
    }

    /// `nil` unless both are whole pages of one Taiyaku work, aligned with each other.
    private func matchPair(anchor: PagePlace, shown: PagePlace) -> PageMatchPair? {
        guard let pair = wholePages(anchor, shown), counterpart(of: anchor, in: shown.editionKey) == shown else {
            return nil
        }
        return pair
    }

    /// The page aligned with this one in another edition. Resolves the alignment of the whole volume, so it is asked
    /// once for a pair.
    private func counterpart(of place: PagePlace, in editionKey: String) -> PagePlace? {
        guard let workDetail,
              case let .aligned(page) = EditionMapper.correspondence(
                  fromEdition: place.editionKey,
                  pageIndex: place.page,
                  toEdition: editionKey,
                  detail: workDetail
              )
        else { return nil }
        return PagePlace(editionKey: editionKey, page: page)
    }

    /// `nil` unless both are whole pages of one Taiyaku work. Whether they are aligned is the caller's to know.
    private func wholePages(_ anchor: PagePlace, _ shown: PagePlace) -> PageMatchPair? {
        guard let workDetail,
              anchor.editionKey != shown.editionKey,
              let a = wholePage(at: anchor, in: workDetail),
              let b = wholePage(at: shown, in: workDetail)
        else { return nil }
        return PageMatchPair(a: a, b: b)
    }

    /// `nil` for a joined spread or a wide page, which no single page lines up with.
    private func wholePage(at place: PagePlace, in detail: TaiyakuWorkDetail) -> PageRef? {
        guard landscapePagesByEdition[place.editionKey]?.contains(place.page) != true,
              (pageAspectRatios[place.editionKey]?[place.page] ?? 0) < PageMatch.landscapeAspect
        else { return nil }
        return detail.editions[place.editionKey]?.pageRef(forPage: place.page)
    }

    /// Whether a page is a wide one has to be known before it is lined up with another, and the page cache's own report
    /// of its size can come later.
    private func noteShape(of image: UIImage, at place: PagePlace) {
        pageAspectRatios[place.editionKey, default: [:]][place.page]
            = pageAspectRatios[place.editionKey]?[place.page] ?? Self.aspectRatio(for: image)
    }

    /// `pair` is of these two pages. `nil` for an edition that cannot be read now.
    func matchJob(for pair: PageMatchPair, anchor: PagePlace, shown: PagePlace) -> PageMatchJob? {
        guard let a = pageSource(at: anchor), let b = pageSource(at: shown) else { return nil }
        return PageMatchJob(pair: pair, a: a, b: b)
    }

    private func pageSource(at place: PagePlace) -> PageMatchJob.PageSource? {
        guard let provider = measuringProvider(forEdition: place.editionKey) else { return nil }
        // The measurer outlives the reader, whose decoded pages must not wait for a job to end.
        return PageMatchJob.PageSource(pageIndex: place.page, provider: provider) { [weak prefetchCache] in
            prefetchCache?.cachedPage(editionKey: place.editionKey, pageIndex: place.page)?.cgImage
        }
    }

    /// The one the reader reads the edition with, where it has one. Any is kept for when the reader has gone on to
    /// another edition, since making one can open an archive.
    private func measuringProvider(forEdition key: String) -> (any PageProvider)? {
        let inUse: (any PageProvider)? = switch key {
        case currentEdition.key: currentProvider
        case companionEdition?.key: companionProvider
        default: nil
        }
        let provider = inUse
            ?? measuringProviders[key]
            ?? editions.first { $0.key == key }.flatMap { providerFactory($0) }
        measuringProviders[key] = provider
        return provider
    }

    /// How to draw `shown` so that its art lands on `anchor`'s, by what is known now. `nil` to draw it as it comes.
    func correction(anchor: PagePlace, shown: PagePlace) -> PageCorrection? {
        guard let pageMeasurer,
              let pair = matchPair(anchor: anchor, shown: shown),
              let fit = pageMeasurer.cache.fit(for: pair),
              let aspect = pageAspectRatios[anchor.editionKey]?[anchor.page].map({ Double($0) }) ?? fit.aspectA
        else { return nil }
        return PageCorrection(fit: fit, anchorAspect: aspect)
    }

    /// Gives the pages a flip is about to line up time to be measured, out of the `patience` that is left. The cap
    /// is the whole flip's, however many pages the reader turns meanwhile. While the app is away nothing is measured,
    /// and a flip whose page still comes in does not wait.
    private func waitForMeasurement(
        of target: PagePlace,
        provider: any PageProvider,
        patience: inout Duration
    ) async throws {
        guard let pageMeasurer,
              !isAppInBackground,
              layoutMode == .single,
              patience > .zero,
              let pair = matchPair(anchor: pageRead, shown: target),
              pageMeasurer.cache.measurement(for: pair) == nil
        else { return }
        // The flip has made one for its edition already, and a second could open the archive again.
        measuringProviders[target.editionKey] = provider
        guard let job = matchJob(for: pair, anchor: pageRead, shown: target) else { return }
        let began = ContinuousClock.now
        await pageMeasurer.ensure(job, for: self, upTo: patience)
        patience -= began.duration(to: .now)
        // The wait ends at once when the flip is taken back, and the flip must not go on then.
        try Task.checkCancellation()
    }

    /// For a companion as it appears. The one beside the page being read is given what it was given first.
    private func companionCorrection(_ companion: PagePlace, beside read: PagePlace) -> PageCorrection? {
        if let companionInView, companionInView.read == read, companionInView.companion == companion {
            return companionInView.correction
        }
        let correction = correction(anchor: read, shown: companion)
        if read == PagePlace(editionKey: currentEdition.key, page: currentPageIndex) {
            companionInView = ComparedPage(read: read, companion: companion, correction: correction)
        }
        return correction
    }

    private func corrections(of cell: MangaPageCell, for slot: PageSlot) -> [MangaPageSide: PageCorrection] {
        switch slot {
        case .single:
            // Only the page flipped to is lined up, and only until it has left the screen.
            guard flipAnchor != nil, slot == .single(currentPageIndex), let linedUpPage else { return [:] }
            return [.left: linedUpPage.correction]
        case let .compare(activePage, _):
            // One yet to load is given its correction as it arrives.
            guard let companionEdition, let companion = cell.companion else { return [:] }
            let correction = companionCorrection(
                PagePlace(editionKey: companionEdition.key, page: companion.page),
                beside: PagePlace(editionKey: currentEdition.key, page: activePage)
            )
            return correction.map { [companionPaneSide: $0] } ?? [:]
        case .pair:
            return [:]
        }
    }

    /// For every cell about to appear, rather than as it is filled: the collection view shows a cell it kept without
    /// asking for it, and the page in it may have been left and come back to since.
    private func updateCorrection(of cell: MangaPageCell, at indexPath: IndexPath) {
        let slot = slotIndex(at: indexPath)
        guard slots.indices.contains(slot) else { return }
        let corrections = corrections(of: cell, for: slots[slot])
        // A window that turns fills cells inside its own animation, and a page would slide to where it belongs.
        UIView.performWithoutAnimation {
            for side in [MangaPageSide.left, .right] where cell.correction(forSide: side) != corrections[side] {
                cell.setCorrection(corrections[side], forSide: side)
            }
        }
    }

    /// `nil` where no page is lined up with another or there is none to read, while the app is away, and once the reader
    /// has closed.
    private var placeToMeasure: PlaceToMeasure? {
        guard pageMeasurer != nil,
              !prefetchCache.isClosed,
              !isAppInBackground,
              currentProvider != nil,
              activePageCount > 0,
              layoutMode == .single || layoutMode == .compare,
              let companionEdition
        else { return nil }
        return PlaceToMeasure(
            read: PagePlace(editionKey: currentEdition.key, page: currentPageIndex),
            otherEdition: companionEdition.key
        )
    }

    /// Whether the page being read is in view, or cannot be had. A companion that is in before it does not count.
    private var hasReadPageSettled: Bool {
        guard let cell = cellOfCurrentSlot else { return false }
        return cell.image(forPage: currentPageIndex) != nil || cell.showsError(forPage: currentPageIndex)
    }

    /// Begins the rest anew at every change of place, so that turning quickly measures nothing. It also lasts until the
    /// page is in view, since the reader waits for that one.
    private func measureAheadOnceAtRest() {
        restAtPlace?.cancel()
        restAtPlace = nil
        guard placeToMeasure != nil else { return }
        restAtPlace = Task { [weak self, rest] in
            try? await Task.sleep(for: rest)
            while !Task.isCancelled, let self, !hasReadPageSettled {
                try? await Task.sleep(for: .milliseconds(30))
            }
            guard !Task.isCancelled else { return }
            self?.measureAhead()
        }
    }

    private func measureAhead() {
        guard let pageMeasurer, let place = placeToMeasure else { return }
        var jobs: [PageMatchJob] = []
        // The order the reader is likely to need them in.
        for offset in [0, 1, 2, -1] {
            let read = PagePlace(editionKey: place.read.editionKey, page: place.read.page + offset)
            // Before the other edition is opened, which a place that is all measured has no need of.
            guard let other = counterpart(of: read, in: place.otherEdition),
                  let pair = wholePages(read, other),
                  pageMeasurer.cache.measurement(for: pair) == nil
            else { continue }
            // An edition that cannot be read now has none of its pages to give.
            guard let job = matchJob(for: pair, anchor: read, shown: other) else { return }
            jobs.append(job)
        }
        guard !jobs.isEmpty else { return }
        // The measurer outlives the reader.
        pageMeasurer.ahead(jobs, for: self) { [weak self] in self?.placeToMeasure != place }
    }

    /// For a reader that closes, and while the app is away.
    private func stopMeasuring() {
        restAtPlace?.cancel()
        pageMeasurer?.stop(for: self)
    }

    /// A flip takes a typical correction from memory, so what earlier sessions measured is read before the first one,
    /// and that of the files it is most likely to need before the rest.
    private func loadEarlierMeasurements() {
        earlierMeasurements?.cancel()
        guard isViewLoaded, !prefetchCache.isClosed, let cache = pageMeasurer?.cache, let workDetail else { return }
        let files = Set(workDetail.editions.values.flatMap { $0.members.map(\.sha256) })
        let read = PagePlace(editionKey: currentEdition.key, page: currentPageIndex)
        let first = companionEdition
            .flatMap { counterpart(of: read, in: $0.key) }
            .flatMap { wholePages(read, $0) }
            .map { PageMatchFiles($0) }
        earlierMeasurements = Task { await cache.load(among: files, first: first) }
    }
}

#if DEBUG
extension MangaReaderViewController {
    /// Whether the current slot's cell shows every page it has, `page` of this edition among them, with no turn
    /// cover over it. A page that failed to load is not shown.
    func hasPainted(editionKey: String, page: Int) -> Bool {
        guard turnCover == nil,
              currentEdition.key == editionKey,
              let cell = cellOfCurrentSlot,
              cell.pages.contains(page)
        else { return false }
        return !cell.showsError && !cell.isLoading(forSide: .left) && !cell.isLoading(forSide: .right)
    }

    /// Whether the two pages that a flip to `editionKey` would line up are measured. A flip back to the page read has
    /// no such two.
    func hasMeasuredFlip(to editionKey: String) -> Bool {
        let page = editionMapper(currentEdition.key, currentPageIndex, editionKey)
        guard let cache = pageMeasurer?.cache,
              let pair = matchPair(anchor: pageRead, shown: PagePlace(editionKey: editionKey, page: page))
        else { return false }
        return cache.measurement(for: pair) != nil
    }

    /// Whether the page in view in Single is drawn lined up with another edition's.
    var isPageLinedUp: Bool {
        cellOfCurrentSlot?.correction(forSide: .left) != nil
    }
}
#endif
#endif
