#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Foundation
import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

/// Immutable state snapshot emitted by `BookReaderViewController` to drive the SwiftUI HUD.
public struct BookReaderSnapshot: Sendable, Equatable {
    public let bookTitle: String
    public let chapterIndex: Int
    public let chapterCount: Int
    public let chapterTitle: String?
    public let pageInChapter: Int
    public let pagesInChapter: Int
    public let chapterProgress: Double
    public let bookProgress: Double
    public let isRTL: Bool
    public fileprivate(set) var canGoBack: Bool
    public fileprivate(set) var canReturnToSearchStart: Bool
    public let activeEditionKey: String
    public let activeEditionLabel: String
    public let editions: [Edition]
    public let isVertical: Bool
    public let isJapanese: Bool

    public init(
        bookTitle: String,
        chapterIndex: Int,
        chapterCount: Int,
        chapterTitle: String?,
        pageInChapter: Int,
        pagesInChapter: Int,
        chapterProgress: Double,
        bookProgress: Double,
        isRTL: Bool,
        canGoBack: Bool,
        activeEditionKey: String,
        activeEditionLabel: String,
        editions: [Edition],
        isVertical: Bool = false,
        isJapanese: Bool = false,
        canReturnToSearchStart: Bool = false
    ) {
        self.bookTitle = bookTitle
        self.chapterIndex = chapterIndex
        self.chapterCount = chapterCount
        self.chapterTitle = chapterTitle
        self.pageInChapter = pageInChapter
        self.pagesInChapter = pagesInChapter
        self.chapterProgress = chapterProgress
        self.bookProgress = bookProgress
        self.isRTL = isRTL
        self.canGoBack = canGoBack
        self.activeEditionKey = activeEditionKey
        self.activeEditionLabel = activeEditionLabel
        self.editions = editions
        self.isVertical = isVertical
        self.isJapanese = isJapanese
        self.canReturnToSearchStart = canReturnToSearchStart
    }

    /// Whether `other` is of the same page, though other places may be saved.
    func isSamePage(as other: Self) -> Bool {
        var other = other
        (other.canGoBack, other.canReturnToSearchStart) = (canGoBack, canReturnToSearchStart)
        return other == self
    }
}

/// UIKit-backed EPUB reader engine hosting a zero-FOUC `WKWebView` with CSS multi-column
/// pagination, 120Hz `UIScrollView` swipe paging, Slide/Fade/Instant transitions, live
/// anchor-preserving typography updates, and internal link back-stack support.
@MainActor
public final class BookReaderViewController: UIViewController {
    private enum ChapterTransitionDirection {
        case forward
        case backward
        case forwardSwipe
        case backwardSwipe
        case fade
        case none
    }

    private struct PendingSearchHighlight: Equatable {
        let query: String
        let occurrenceInChapter: Int
        let fallbackUTF16Offset: Int
    }

    private final class PreloadedChapterSlot {
        let direction: BookBoundarySwipeDirection
        let chapterIndex: Int
        let webView: WKWebView
        let generation: UInt64
        var isReady: Bool
        var pageInChapter: Int
        var pagesInChapter: Int
        var chapterProgress: Double
        let metrics: BookViewportMetrics
        let preferences: BookReaderPreferences
        let isVertical: Bool
        var isDocumentRTL: Bool

        var isRTL: Bool {
            isVertical || isDocumentRTL
        }

        init(
            direction: BookBoundarySwipeDirection,
            chapterIndex: Int,
            webView: WKWebView,
            generation: UInt64,
            isReady: Bool = false,
            pageInChapter: Int = 0,
            pagesInChapter: Int = 1,
            chapterProgress: Double = 0.0,
            metrics: BookViewportMetrics,
            preferences: BookReaderPreferences,
            isVertical: Bool,
            isDocumentRTL: Bool = false
        ) {
            self.direction = direction
            self.chapterIndex = chapterIndex
            self.webView = webView
            self.generation = generation
            self.isReady = isReady
            self.pageInChapter = pageInChapter
            self.pagesInChapter = pagesInChapter
            self.chapterProgress = chapterProgress
            self.metrics = metrics
            self.preferences = preferences
            self.isVertical = isVertical
            self.isDocumentRTL = isDocumentRTL
        }
    }

    private struct UnifiedSwipeDragState {
        enum Mode {
            case none
            case inChapter(targetPage: Int, targetOffsetX: Double, minOffsetX: Double, maxOffsetX: Double)
            case chapterBoundary(direction: BookBoundarySwipeDirection, slot: PreloadedChapterSlot)
            case edgeBounce(direction: BookBoundarySwipeDirection)
        }

        let startPage: Int
        let startOffsetX: Double
        let viewportWidth: Double
        var mode: Mode = .none
        var currentShiftX: Double = 0.0
    }

    private final class UnifiedSwipeSpringAnimation {
        enum Kind {
            case inChapter(
                targetPage: Int,
                startOffsetX: Double,
                minOffsetX: Double,
                maxOffsetX: Double
            )
            case chapterBoundaryCommit(
                outgoingWebView: WKWebView,
                outgoingChapterIndex: Int,
                outgoingPage: Int,
                outgoingPages: Int,
                outgoingProgress: Double,
                outgoingHadSearchHighlight: Bool,
                outgoingIsDocumentRTL: Bool,
                direction: BookBoundarySwipeDirection,
                transitionIsRTL: Bool,
                viewportWidth: Double
            )
            case chapterBoundaryCancel(
                slot: PreloadedChapterSlot,
                direction: BookBoundarySwipeDirection,
                viewportWidth: Double
            )
            case edgeBounceReset
        }

        let kind: Kind
        let spring: BookSwipeSpringState
        /// Whether a finger has let go of the page, and not a tap turned it.
        let followsSwipe: Bool
        let startTimestamp: CFTimeInterval
        var isCompleted = false

        init(kind: Kind, spring: BookSwipeSpringState, followsSwipe: Bool, startTimestamp: CFTimeInterval) {
            self.kind = kind
            self.spring = spring
            self.followsSwipe = followsSwipe
            self.startTimestamp = startTimestamp
        }

        var pendingReuseDirection: BookBoundarySwipeDirection? {
            guard case let .chapterBoundaryCommit(_, _, outgoingPage, outgoingPages, _, outgoingHadSearchHighlight, _, direction, _, _) = kind,
                  !outgoingHadSearchHighlight
            else {
                return nil
            }
            if direction == .next && outgoingPage >= max(0, outgoingPages - 1) {
                return .previous
            }
            if direction == .previous && outgoingPage == 0 {
                return .next
            }
            return nil
        }
    }

    private final class ActiveFadeTransition {
        let outgoingWebView: WKWebView
        let outgoingChapterIndex: Int
        let outgoingPage: Int
        let outgoingPages: Int
        let outgoingProgress: Double
        let outgoingHadSearchHighlight: Bool
        let outgoingIsDocumentRTL: Bool
        let direction: BookBoundarySwipeDirection
        let animator: UIViewPropertyAnimator
        var isCompleted = false

        init(
            outgoingWebView: WKWebView,
            outgoingChapterIndex: Int,
            outgoingPage: Int,
            outgoingPages: Int,
            outgoingProgress: Double,
            outgoingHadSearchHighlight: Bool,
            outgoingIsDocumentRTL: Bool,
            direction: BookBoundarySwipeDirection,
            animator: UIViewPropertyAnimator
        ) {
            self.outgoingWebView = outgoingWebView
            self.outgoingChapterIndex = outgoingChapterIndex
            self.outgoingPage = outgoingPage
            self.outgoingPages = outgoingPages
            self.outgoingProgress = outgoingProgress
            self.outgoingHadSearchHighlight = outgoingHadSearchHighlight
            self.outgoingIsDocumentRTL = outgoingIsDocumentRTL
            self.direction = direction
            self.animator = animator
        }

        var pendingReuseDirection: BookBoundarySwipeDirection? {
            guard !outgoingHadSearchHighlight else { return nil }
            if direction == .next && outgoingPage >= max(0, outgoingPages - 1) {
                return .previous
            }
            if direction == .previous && outgoingPage == 0 {
                return .next
            }
            return nil
        }
    }

    @MainActor
    private final class WeakDisplayLinkProxy: NSObject {
        weak var target: BookReaderViewController?

        init(target: BookReaderViewController) {
            self.target = target
        }

        @objc func handleDisplayLink(_ link: CADisplayLink) {
            guard let target else {
                link.invalidate()
                return
            }
            target.stepUnifiedSwipeSpring(link)
        }
    }

    private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
        weak var target: BookReaderViewController?

        init(target: BookReaderViewController) {
            self.target = target
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            target?.handleScriptMessage(message)
        }
    }

    public var onStateChange: (@MainActor (BookReaderSnapshot) -> Void)?
    public var onToggleHUD: (@MainActor () -> Void)?
    /// Reports the place on screen, with the system uptime at which the gesture that led to it began.
    public var onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval) -> Void)?
    public var onNotice: (@MainActor (String) -> Void)?
    public var onSearchHighlightCleared: (@MainActor () -> Void)?
    public var onReachEndOfBook: (@MainActor () -> Void)?
    public var onReachVolumeBoundary: (@MainActor (VolumeBoundaryDirection, VolumeBoundaryAnchor?, VolumeBoundaryInteraction) -> Void)?
    public var onFirstContentReady: (@MainActor () -> Void)?
    public var isActiveSession: Bool = true {
        didSet {
            guard isActiveSession != oldValue else { return }
            if isActiveSession {
                if viewIfLoaded?.window != nil {
                    becomeFirstResponder()
                }
                setNeedsStatusBarAppearanceUpdate()
                setNeedsUpdateOfHomeIndicatorAutoHidden()
            } else if isFirstResponder {
                resignFirstResponder()
            }
        }
    }

    public private(set) var archive: EPUBArchive
    public private(set) var preferences: BookReaderPreferences

    private let volume: Volume
    private var editions: [Edition]
    private var activeEditionKey: String
    private var activeEditionTotalBlocks: Int

    private var webView: WKWebView!
    private let backdropView = UIView()
    private var schemeHandler: EPUBURLSchemeHandler!
    private var transitionSnapshotView: UIView?
    private var pageFlipSnapshotView: UIView?
    /// The picture of the last turned page, while it fades over the page that the turn led to.
    private weak var fadingPageFlipSnapshotView: UIView?
    private var pageFlipGeneration: UInt64 = 0
    private var nextChapterSlot: PreloadedChapterSlot?
    private var previousChapterSlot: PreloadedChapterSlot?
    private var preloadGeneration: UInt64 = 0
    private var preloadScheduleTask: Task<Void, Never>?
    private var activeSwipeDrag: UnifiedSwipeDragState?
    private var activeSwipeSpring: UnifiedSwipeSpringAnimation?
    private var activeFadeTransition: ActiveFadeTransition?
    private var activeFallbackTransition: (snapshot: UIView, animator: UIViewPropertyAnimator)?
    private var swipeDisplayLink: CADisplayLink?
    private var pagedSwipePanGesture: UIPanGestureRecognizer!
    private var isSystemChromeVisible = false
    /// Stands over the page while a docked panel moves. The view holds it until it has faded.
    private(set) weak var panelCover: BookPanelCover?
    private let panelMovement = BookPanelMovement()

    private var currentChapterIndex: Int
    private var currentPageInChapter: Int = 0
    private var currentPagesInChapter: Int = 1
    private var currentChapterProgress: Double
    private var currentScrollMaxOffset: Double?
    private var pendingTargetProgress: Double?
    private var pendingTargetFragment: String?
    private var pendingSearchHighlight: PendingSearchHighlight?
    private var inFlightReadyTarget: (progress: Double?, fragment: String?, searchHighlight: PendingSearchHighlight?)?
    private var activeSearchHighlight: (chapterIndex: Int, target: PendingSearchHighlight)?
    private var pendingTransitionDirection: ChapterTransitionDirection = .none
    private var isChapterReady: Bool = false
    private var hasLoadedInitialChapter: Bool = false
    private var hasReportedFirstContentReady: Bool = false
    private var resizeDebounceState = BookResizeDebounceState()
    private var resizeDebounceWorkItem: DispatchWorkItem?
    internal var resizeDebounceInterval: TimeInterval = 0.08
    /// How often a chapter has been given another style or size; tests read it to count the layouts.
    internal private(set) var liveStyleUpdateCount: Int = 0
    private var savedPlaces = BookWayBack<SavedPlace>()
    /// What the view holds. While a chapter loads, only what is known already may change in it.
    private var toldSnapshot: BookReaderSnapshot?
    private var progressReportGate = BookProgressReportGate()
    private var turnClock = ReaderTurnClock()
    private let touchDownRecorder = TouchDownRecorder()
    private var suppressProgressEmit = false
    private var chapterLoadGeneration: UInt64 = 0
    private var chapterReadiness = ChapterReadiness()
    private var searchHighlightGeneration: UInt64 = 0
    private var liveStyleGeneration: UInt64 = 0
    /// The `liveStyleGeneration` whose place on screen the bridge knows. What moves the reader raises the
    /// generation or clears this, and a change of style takes it along, so a place is kept for as long as
    /// the reader stays there.
    private var rememberedPlaceGeneration: UInt64?
    /// What is known of the place that Back or the search panel has led to, and the `liveStyleGeneration` there. It
    /// counts until the reader's next move, which raises the generation or clears this, or until a new layout, from
    /// which on the bridge knows the place.
    private var returnedPlace: (known: KnownPlace, generation: UInt64)?
    /// Where a step is taking a scrolling book, and the `liveStyleGeneration` of that step. What moves the reader
    /// elsewhere raises the generation.
    private var unfinishedStep: (offset: CGPoint, generation: UInt64)?
    /// The layout that the web page is busy with, by `liveStyleUpdateCount`, and the `chapterLoadGeneration` of its
    /// chapter.
    private var layoutUnderWay: (number: Int, load: UInt64)?
    /// A jump asked for while `isPlaceUnsettled`, until it is made.
    private var heldJump: (progress: Double, emitsProgress: Bool, known: KnownPlace?)?
    private var scrollDragStartWasAtBottom = false
    private var scrollDragStartWasAtTop = false
    private var lastDragTouchPointInView: CGPoint?
    private var isJapaneseBook: Bool
    private var prefersVerticalLayout: Bool
    private var isDocumentRTL: Bool = false
    private var pendingPostDragVerticalSyncFrom: Bool?
    private var layoutMetadataDetectionTask: Task<Void, Never>?
    private var scrubCoordinator = BookScrubCoordinator()
    private var sameChapterScrubThrottleWorkItem: DispatchWorkItem?
    private var tapGesturePolicy = BookTapGesturePolicy()
    private var pageTapGesture: BookPageTapGestureRecognizer?

    public init(
        volume: Volume,
        archive: EPUBArchive,
        editions: [Edition],
        activeEditionKey: String,
        initialLocator: BookLocator?,
        preferences: BookReaderPreferences
    ) {
        self.volume = volume
        self.archive = archive
        self.editions = editions
        self.activeEditionKey = activeEditionKey
        self.activeEditionTotalBlocks = editions.first(where: { $0.key == activeEditionKey })?.pageCount ?? 0
        self.preferences = preferences
        self.isJapaneseBook = archive.metadataJapaneseHint ?? false
        self.prefersVerticalLayout = archive.metadataVerticalHint ?? false

        let maxChapter = max(0, archive.spine.count - 1)
        let startChapter = min(max(initialLocator?.chapterIndex ?? 0, 0), maxChapter)
        let startFraction = Self.finiteClamp(initialLocator?.chapterProgress ?? 0.0, min: 0.0, max: 1.0, fallback: 0.0)
        self.currentChapterIndex = startChapter
        self.currentChapterProgress = startFraction
        self.pendingTargetProgress = startFraction
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public var currentSnapshot: BookReaderSnapshot {
        let activeEdition = editions.first(where: { $0.key == activeEditionKey })
        let bookProgress = archive.bookProgress(
            chapterIndex: currentChapterIndex,
            chapterProgress: currentChapterProgress
        )
        return BookReaderSnapshot(
            bookTitle: archive.metadata.title.isEmpty ? volume.title : archive.metadata.title,
            chapterIndex: currentChapterIndex,
            chapterCount: archive.spine.count,
            chapterTitle: archive.chapterTitle(forSpineIndex: currentChapterIndex),
            pageInChapter: currentPageInChapter,
            pagesInChapter: max(1, currentPagesInChapter),
            chapterProgress: currentChapterProgress,
            bookProgress: bookProgress,
            isRTL: isRTL,
            canGoBack: !savedPlaces.places.isEmpty,
            activeEditionKey: activeEditionKey,
            activeEditionLabel: activeEdition?.label ?? activeEditionKey,
            editions: editions,
            isVertical: isVerticalMode,
            isJapanese: isJapaneseBook,
            canReturnToSearchStart: savedPlaces.searchStart != nil
        )
    }

    private var isVerticalMode: Bool {
        preferences.writingDirection.resolvesToVertical(
            isJapanese: isJapaneseBook,
            prefersVertical: prefersVerticalLayout
        )
    }

    private var isRTL: Bool {
        isVerticalMode || isDocumentRTL
    }

    public override var prefersStatusBarHidden: Bool {
        !isSystemChromeVisible
    }

    public override var prefersHomeIndicatorAutoHidden: Bool {
        !isSystemChromeVisible
    }

    public func setSystemChromeVisible(_ visible: Bool) {
        guard visible != isSystemChromeVisible else { return }
        isSystemChromeVisible = visible
        if isActiveSession {
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
        }
    }

    public override var preferredStatusBarStyle: UIStatusBarStyle {
        preferences.theme.isDark ? .lightContent : .darkContent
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
        view.clipsToBounds = true
        applyThemeChrome()
        // The reading line grows with the text size, and a new size alone lays nothing out.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: Self, _) in
            controller.view.setNeedsLayout()
        }

        let initialMetrics = currentViewportMetrics()
        schemeHandler = EPUBURLSchemeHandler(
            archive: archive,
            preferences: preferences,
            metrics: initialMetrics,
            isVertical: isVerticalMode
        )

        backdropView.frame = view.bounds
        backdropView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdropView.isOpaque = true
        backdropView.isUserInteractionEnabled = false
        view.addSubview(backdropView)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePagedSwipePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delaysTouchesBegan = false
        pan.delaysTouchesEnded = false
        pan.delegate = self
        pan.isEnabled = (preferences.layoutMode == .paged)
        view.addGestureRecognizer(pan)
        pagedSwipePanGesture = pan
        view.addGestureRecognizer(touchDownRecorder)

        webView = makeConfiguredWebView(interactive: true)
        applyThemeChrome()
        installPageTapGestureOnView()
        linkTapGestureFailureDependency(to: webView)

        view.addSubview(webView)
        emitSnapshot()
        resolveBookLayoutMetadataIfNeeded()
    }

    private func makeConfiguredWebView(interactive: Bool) -> WKWebView {
        let configuration = BookWebView.makeConfiguration(
            schemeHandler: schemeHandler,
            messageHandler: WeakScriptMessageProxy(target: self)
        )

        let wv = BookWebView(frame: view.bounds, configuration: configuration)
        wv.navigationDelegate = self
        wv.isOpaque = false
        wv.allowsBackForwardNavigationGestures = false
        wv.allowsLinkPreview = false
        wv.scrollView.delegate = interactive ? self : nil
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        wv.scrollView.decelerationRate = .fast
        wv.isUserInteractionEnabled = interactive

        let rgb = preferences.theme.backgroundRGB
        let bgColor = UIColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
        wv.backgroundColor = bgColor
        wv.underPageBackgroundColor = bgColor
        wv.scrollView.backgroundColor = bgColor
        configureScrollViewMode(on: wv)
        return wv
    }

    private func installPageTapGestureOnView() {
        guard pageTapGesture == nil else { return }
        let created = BookPageTapGestureRecognizer(target: self, action: #selector(handleNativePageTap(_:)))
        created.cancelsTouchesInView = true
        created.delaysTouchesBegan = false
        created.delaysTouchesEnded = false
        created.maxTapDuration = BookTapGesturePolicy.maxTapDuration
        created.delegate = self
        created.allowableMovementProvider = { [weak self] timestamp in
            guard let self else { return 16.0 }
            return CGFloat(
                self.tapGesturePolicy.allowableMovement(
                    layoutMode: self.preferences.layoutMode,
                    pageTransition: self.preferences.pageTransition,
                    at: timestamp
                )
            )
        }
        view.addGestureRecognizer(created)
        if let pagedSwipePanGesture {
            pagedSwipePanGesture.require(toFail: created)
        }
        pageTapGesture = created
    }

    private func linkTapGestureFailureDependency(to targetWebView: WKWebView) {
        if let pageTapGesture {
            targetWebView.scrollView.panGestureRecognizer.require(toFail: pageTapGesture)
        }
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if isActiveSession {
            becomeFirstResponder()
        }
        // Entering a window at the size the view already has runs no layout pass, and the one before it ran
        // outside a window, where it neither loads a chapter nor restyles one.
        if view.window != nil {
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        panelCover?.fitPage()
        fitWebViewsToView()
        let size = panelMovement.pageSize(in: view)
        guard view.window != nil, size.width > 10, size.height > 10 else { return }

        let metrics = currentViewportMetrics()
        schemeHandler.update(metrics: metrics, isVertical: isVerticalMode)

        if !hasLoadedInitialChapter {
            hasLoadedInitialChapter = true
            resizeDebounceState.recordApplied(metrics)
            loadChapter(
                index: currentChapterIndex,
                targetProgress: pendingTargetProgress ?? 0.0,
                fragment: nil,
                transition: .none,
                recordBackStack: false,
                suppressProgressOnReady: true
            )
            return
        }

        let resizeDecision = resizeDebounceState.noteLayoutMetrics(metrics)
        if resizeDecision.shouldCapturePlace {
            rememberPlace()
        }
        if resizeDecision.shouldScheduleDebounce {
            scheduleDebouncedResizeStyleUpdate()
        }
    }

    private func scheduleDebouncedResizeStyleUpdate() {
        panelCover?.pageWillChange()
        resizeDebounceWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.resizeDebounceWorkItem = nil
            guard let metrics = self.resizeDebounceState.consumePendingFlush() else {
                self.returnToPlace()
                self.makeHeldJump()
                self.uncoverOncePainted()
                return
            }
            self.schemeHandler.update(metrics: metrics, isVertical: self.isVerticalMode)
            self.invalidatePreloadedChapters()
            self.applyLiveStyleUpdate(metrics: metrics)
            self.scheduleAdjacentChapterPreloads()
        }
        resizeDebounceWorkItem = workItem
        let delay = max(0.0, resizeDebounceInterval)
        if delay == 0 {
            workItem.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }

    /// Puts the chapters back at their places after the size has changed and changed back. UIKit pulls a page near the
    /// content's end inwards when the view grows, and does not bring it back.
    ///
    /// While the shown chapter is laid out, its place in the new layout is not known yet. The end of the layout goes
    /// to it.
    private func returnToPlace() {
        for slot in [nextChapterSlot, previousChapterSlot].compactMap({ $0 }) where slot.isReady {
            slot.webView.scrollView.setContentOffset(restingOffset(of: slot), animated: false)
        }
        guard isChapterReady, !isPlaceUnsettled, !isUserInteractingWithPages, stepUnderWay == nil else { return }
        guard preferences.layoutMode == .scroll else {
            syncScrollViewContentOffsetAfterLiveStyleUpdate()
            return
        }
        let scrollView = webView.scrollView
        let place = scrollOffset(forProgress: currentChapterProgress)
        // The web page counts in whole points and the scroll view in the screen's pixels.
        guard abs(scrollView.contentOffset.x - place.x) > 2 || abs(scrollView.contentOffset.y - place.y) > 2 else { return }
        scrollView.setContentOffset(place, animated: false)
    }

    /// Whether the web page is laid out for another size than the page has, or is being laid out anew.
    ///
    /// The layout puts the web page back where the reader stood before it, and the pages are numbered anew.
    private var isPlaceUnsettled: Bool {
        resizeDebounceState.pendingMetrics != nil || layoutUnderWay?.load == chapterLoadGeneration
    }

    /// The layout of this number is over, and the page stands at its place in it. Nothing is, if another has been asked
    /// for meanwhile.
    private func endLayout(_ number: Int) {
        guard liveStyleUpdateCount == number else { return }
        layoutUnderWay = nil
        makeHeldJump()
        uncoverOncePainted()
    }

    private func makeHeldJump() {
        guard let jump = heldJump, !isPlaceUnsettled else { return }
        heldJump = nil
        jumpWithinCurrentChapter(toProgress: jump.progress, emitProgress: jump.emitsProgress, returningTo: jump.known)
        // The layout has left its number of pages for the jump to tell, and a jump to the page that shows tells
        // nothing.
        emitSnapshot()
    }

    /// Where the chapter opens when it is loaded anew: at the place that a jump still waits to go to, or else where the
    /// reader stands.
    private var progressToKeep: Double { heldJump?.progress ?? currentChapterProgress }

    /// Whether the reader has jumped to `progressToKeep` without its having been reported.
    private var isKeptProgressUnreported: Bool { heldJump?.emitsProgress == true }

    private func cancelPendingResizeDebounce() {
        resizeDebounceWorkItem?.cancel()
        resizeDebounceWorkItem = nil
        resizeDebounceState.cancelPending()
    }

    /// Gives the web views the size of the page. The place has to be noted before that: a web view of
    /// another size lays the chapter out anew by itself, and its scroll offset then belongs to other text.
    private func fitWebViewsToView() {
        let frame = panelMovement.pageFrame(in: view)
        guard frame.width > 10, frame.height > 10 else { return }
        let isResized = webView.bounds.size != frame.size
        // Beside a panel on the left that moves, the page keeps its size and moves within the view.
        guard isResized || webView.center != CGPoint(x: frame.midX, y: frame.midY) else { return }
        if isResized {
            rememberPlace()
        }
        for webView in [webView, nextChapterSlot?.webView, previousChapterSlot?.webView] {
            webView.map(alignToPage)
        }
    }

    // MARK: - The search panel's movement

    /// Covers the page with a picture of itself and lays the text out beneath for the size that the page will end at.
    ///
    /// To be called before the view gets another size. A panel turned back on its way keeps the picture that is up.
    func dockedPanelWillMove(opens: Bool, side: BookPanelCover.Side) {
        guard hasReportedFirstContentReady, view.window != nil else { return }
        // Of one picture fading over another page, a picture of the screen would show both for as long as it stands.
        let isCoverFading = panelCover?.isFading == true
        // Before the page goes to its place, which WebKit has not painted. A page caught between two stands still there.
        let swipedPage = isMovedBySwipe && !isCoverFading ? view.snapshotView(afterScreenUpdates: false) : nil
        let showsTwoPages = endTurn() || isCoverFading
        if panelCover?.isFading != false {
            panelCover = BookPanelCover.lay(
                over: view,
                panelOn: side,
                background: view.backgroundColor ?? .systemBackground,
                picture: swipedPage ?? (showsTwoPages ? pictureOfOnePage() : nil)
            )
        }
        panelCover?.slideBegan()
        endTouchOnThePage()
        endScroll()

        panelMovement.begin(opens: opens, side: side, in: view) { [weak self] in
            self?.dockedPanelDidMove()
        }
        view.setNeedsLayout()
        view.layoutIfNeeded()
        // The size can be the one laid out already, and a layout pass then asks for nothing that would end in a page
        // that is ready.
        scheduleDebouncedResizeStyleUpdate()
    }

    private func dockedPanelDidMove() {
        // Before the cover hears of the end: a view that has come to another size has the text laid out once more.
        view.setNeedsLayout()
        view.layoutIfNeeded()
        panelCover?.slideEnded()
    }

    /// Whether the cover of a moving panel hides the page. One that fades already lets it be seen and touched.
    private var isPageCovered: Bool {
        panelCover?.isFading == false
    }

    /// Under the cover of a moving panel nobody sees a page move, and the cover could fade over the rest of it.
    private var pageTransition: BookPageTransition {
        isPageCovered ? .instant : preferences.pageTransition
    }

    /// Lets the cover of a moving panel go once WebKit has painted the page.
    ///
    /// If another chapter, layout or size has been asked for by then, or the picture of the chapter before still stands
    /// over the page, the painted page is not the one to show. This is called again when that one is there.
    private func uncoverOncePainted() {
        guard panelCover != nil, !isPlaceUnsettled else { return }
        let expectedLoadGeneration = chapterLoadGeneration
        let expectedLayout = liveStyleUpdateCount
        afterWebKitPaintCommit { [weak self] in
            guard let self, self.isChapterReady, self.transitionSnapshotView == nil,
                  self.chapterLoadGeneration == expectedLoadGeneration,
                  self.liveStyleUpdateCount == expectedLayout,
                  !self.isPlaceUnsettled
            else { return }
            self.panelCover?.pageIsReady()
        }
    }

    /// Whether a finger moves the page, or the page is still on its way after one.
    private var isMovedBySwipe: Bool {
        activeSwipeDrag != nil || activeSwipeSpring?.followsSwipe == true
    }

    /// Puts the page that a turn brings in at its place, and one held by a swipe back at its own. After a turn by tap a
    /// picture taken now shows one whole page.
    ///
    /// A turn that WebKit has not painted yet goes on: until then its picture shows the page before, and that one is
    /// whole.
    ///
    /// - Returns: Whether the screen still shows two pages.
    private func endTurn() -> Bool {
        let isTurning = activeSwipeDrag != nil
            || activeSwipeSpring != nil
            || activeFadeTransition != nil
            || activeFallbackTransition != nil
            || fadingPageFlipSnapshotView != nil
        settleActiveBoundaryAnimationImmediately()
        cancelActiveBoundarySwipeImmediately()
        fadingPageFlipSnapshotView?.removeFromSuperview()
        return isTurning
    }

    /// One whole page, for when the screen shows two.
    private func pictureOfOnePage() -> UIView? {
        // The pictures of a turn and of a load stand over text that is not painted yet or is about to go.
        if let picture = view.subviews.last(where: { $0 === transitionSnapshotView || $0 === pageFlipSnapshotView }) {
            return picture.snapshotView(afterScreenUpdates: false)
        }
        return webView.pictureOfTheTextInPlace()
    }

    /// The cover gets no touch of a finger that is down already, and its tap or drag would move the page unseen.
    private func endTouchOnThePage() {
        pageTapGesture?.dropTouch()
        pagedSwipePanGesture.dropTouch()
        webView.scrollView.panGestureRecognizer.dropTouch()
    }

    /// Where a step is taking a scrolling book right now.
    private var stepUnderWay: CGPoint? {
        unfinishedStep.flatMap { $0.generation == liveStyleGeneration ? $0.offset : nil }
    }

    /// Puts a scrolling book where a step is taking it, or stops one that runs on after a finger, and reads the place
    /// there. Either would carry the page away from the place that is about to be noted.
    private func endScroll() {
        guard preferences.layoutMode == .scroll, isChapterReady else { return }
        let scrollView = webView.scrollView
        if let step = stepUnderWay {
            scrollView.setContentOffset(step, animated: false)
        } else if scrollView.isDecelerating {
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        } else {
            return
        }
        syncMetricsFromScrollOffset()
        flushPostDragVerticalSyncIfNeeded()
    }

    // MARK: - Public Controls

    /// Applies updated theme, font, spacing, margin, layout, or transition settings live without losing position.
    public func applyPreferences(_ updated: BookReaderPreferences) {
        guard updated != preferences else { return }
        let layoutChanged = updated.layoutMode != preferences.layoutMode
        let cssAffectingChange = !BookThemeCSSGenerator.hasMatchingLayoutPreferences(updated, preferences)

        let wasVertical = isVerticalMode
        preferences = updated
        let nowVertical = isVerticalMode
        let verticalChanged = wasVertical != nowVertical

        applyThemeChrome()
        configureScrollViewMode()

        let metrics = currentViewportMetrics()
        schemeHandler.update(preferences: updated, metrics: metrics, isVertical: nowVertical)

        if cssAffectingChange && hasLoadedInitialChapter {
            invalidatePreloadedChapters()
            if layoutChanged {
                // Keep exact progress (and re-apply any active chapter highlight) when toggling
                // between Paged and Scroll modes without writing an unsolicited progress event. A jump that
                // has not been made yet is the reader's own, and is reported.
                let preservedSearch = (activeSearchHighlight?.chapterIndex == currentChapterIndex)
                    ? activeSearchHighlight?.target
                    : nil
                let preservedProgress = progressToKeep
                loadChapter(
                    index: currentChapterIndex,
                    targetProgress: preservedProgress,
                    fragment: nil,
                    transition: .none,
                    recordBackStack: false,
                    suppressProgressOnReady: !isKeptProgressUnreported
                )
                if let preservedSearch {
                    pendingTargetProgress = nil
                    pendingSearchHighlight = preservedSearch
                }
            } else if verticalChanged && !isChapterReady {
                reloadCurrentChapterPreservingPendingTarget()
            } else {
                cancelPendingResizeDebounce()
                resizeDebounceState.recordApplied(metrics)
                applyLiveStyleUpdate(metrics: metrics, wasVertical: wasVertical, withSnapshotReveal: verticalChanged)
                scheduleAdjacentChapterPreloads()
            }
        }

        if verticalChanged {
            emitSnapshot()
        }
    }

    /// Swaps to another loaded EPUB edition, preserving proportional book progress unless `targetBookProgress`
    /// is specified (for example when accepting a cross-edition server offer).
    public func switchArchive(
        _ newArchive: EPUBArchive,
        editionKey: String,
        editions updatedEditions: [Edition],
        targetBookProgress: Double? = nil,
        suppressProgressOnReady: Bool = false
    ) {
        clearSearchHighlight()
        invalidatePreloadedChapters()
        let resolvedFraction: Double
        if let targetBookProgress, targetBookProgress.isFinite {
            resolvedFraction = min(max(targetBookProgress, 0.0), 1.0)
            // Going back to the place left behind later is a fresh turn, so do not deduplicate against it.
            progressReportGate.reset()
        } else {
            resolvedFraction = archive.bookProgress(
                chapterIndex: currentChapterIndex,
                chapterProgress: progressToKeep
            )
        }
        self.archive = newArchive
        self.editions = updatedEditions
        self.activeEditionKey = editionKey
        self.activeEditionTotalBlocks = updatedEditions.first(where: { $0.key == editionKey })?.pageCount ?? 0
        self.savedPlaces.removeAll()

        self.layoutMetadataDetectionTask?.cancel()
        self.layoutMetadataDetectionTask = nil
        self.isJapaneseBook = newArchive.metadataJapaneseHint ?? false
        self.prefersVerticalLayout = newArchive.metadataVerticalHint ?? false
        self.isDocumentRTL = false
        self.configureScrollViewMode()

        let mapped = newArchive.location(forBookProgress: resolvedFraction)
        schemeHandler.update(archive: newArchive, isVertical: isVerticalMode)
        loadChapter(
            index: mapped.chapterIndex,
            targetProgress: mapped.chapterProgress,
            fragment: nil,
            transition: .none,
            recordBackStack: false,
            suppressProgressOnReady: suppressProgressOnReady
        )
        resolveBookLayoutMetadataIfNeeded()
    }

    private func resolveBookLayoutMetadataIfNeeded() {
        layoutMetadataDetectionTask?.cancel()
        layoutMetadataDetectionTask = nil

        let japaneseHint = archive.metadataJapaneseHint
        let verticalHint = archive.metadataVerticalHint
        if let japaneseHint {
            isJapaneseBook = japaneseHint
        }
        if let verticalHint {
            prefersVerticalLayout = verticalHint
        }
        if japaneseHint != nil && verticalHint != nil {
            return
        }

        let targetArchive = archive
        let targetEditionKey = activeEditionKey
        layoutMetadataDetectionTask = Task { @MainActor [weak self] in
            let detectedJapanese: Bool
            if let japaneseHint {
                detectedJapanese = japaneseHint
            } else {
                detectedJapanese = await targetArchive.detectIsJapanese()
            }
            let detectedVertical: Bool
            if let verticalHint {
                detectedVertical = verticalHint
            } else if detectedJapanese {
                detectedVertical = await targetArchive.detectPrefersVerticalWriting()
            } else {
                detectedVertical = false
            }

            guard let self,
                  !Task.isCancelled,
                  self.archive === targetArchive,
                  self.activeEditionKey == targetEditionKey
            else {
                return
            }

            let wasVertical = self.isVerticalMode
            let wasJapanese = self.isJapaneseBook
            self.isJapaneseBook = detectedJapanese
            self.prefersVerticalLayout = detectedVertical
            let nowVertical = self.isVerticalMode

            let metrics = self.currentViewportMetrics()
            if nowVertical != wasVertical {
                self.invalidatePreloadedChapters()
                self.schemeHandler.update(metrics: metrics, isVertical: nowVertical)
                self.configureScrollViewMode()
                if self.hasLoadedInitialChapter {
                    if self.isChapterReady {
                        if self.isUserInteractingWithPages {
                            if self.pendingPostDragVerticalSyncFrom == nil {
                                self.pendingPostDragVerticalSyncFrom = wasVertical
                            }
                        } else {
                            self.pendingPostDragVerticalSyncFrom = nil
                            self.applyLiveStyleUpdate(metrics: metrics, wasVertical: wasVertical, withSnapshotReveal: true)
                            self.scheduleAdjacentChapterPreloads()
                        }
                    } else {
                        self.reloadCurrentChapterPreservingPendingTarget()
                    }
                }
            }
            if detectedJapanese != wasJapanese || nowVertical != wasVertical {
                self.emitSnapshot()
            }
        }
    }

    /// Takes the next page change as the work of a control outside the page, such as the scrubber, used
    /// from the system uptime `began`.
    public func beginTurn(at began: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        turnClock.begin(at: began, now: ProcessInfo.processInfo.systemUptime)
    }

    /// Jumps to a Table of Contents item (pushing current position onto the back stack).
    public func navigateToTOCItem(_ item: EPUBTOCItem) {
        guard let targetSpine = item.spineIndex ?? archive.spineIndex(forPath: item.href) else {
            return
        }
        clearSearchHighlight()
        if targetSpine == currentChapterIndex, let fragment = item.fragment {
            pushCurrentLocationToBackStack()
            scrollToFragment(fragment)
            return
        }
        loadChapter(
            index: targetSpine,
            targetProgress: 0.0,
            fragment: item.fragment,
            transition: .none,
            recordBackStack: true
        )
    }

    /// Jumps to a full-book search match locator, highlighting the matched text transiently.
    public func navigateToSearchLocator(
        _ locator: EPUBSearchLocator,
        query: String,
        recordBackStack: Bool
    ) {
        resetScrubCoordinator()
        guard archive.spine.indices.contains(locator.spineIndex) else { return }
        let target = PendingSearchHighlight(
            query: query,
            occurrenceInChapter: locator.occurrenceInChapter,
            fallbackUTF16Offset: locator.utf16Start
        )

        // Also before the first chapter is loaded: the reader stands where the book is about to open.
        let left = placeLeftForSearch()
        savedPlaces.noteSearchStart(left)

        if !hasLoadedInitialChapter {
            currentChapterIndex = locator.spineIndex
            pendingTargetFragment = nil
            pendingTargetProgress = nil
            pendingSearchHighlight = target
            emitSnapshot()
            return
        }

        if recordBackStack {
            savedPlaces.push(left)
        }

        if locator.spineIndex == currentChapterIndex {
            if isChapterReady {
                pendingSearchHighlight = nil
                applySearchHighlightInCurrentChapter(target)
                emitSavedPlaces()
                return
            }
            searchHighlightGeneration &+= 1
            pendingTargetFragment = nil
            pendingTargetProgress = nil
            pendingSearchHighlight = target
            emitSnapshot()
            return
        }

        let estimatedProgress = locator.chapterUTF16Length > 0
            ? Double(locator.utf16Start) / Double(locator.chapterUTF16Length)
            : 0.0
        activeSearchHighlight = nil
        loadChapter(
            index: locator.spineIndex,
            targetProgress: estimatedProgress,
            fragment: nil,
            transition: .fade,
            recordBackStack: false
        )
        pendingTargetFragment = nil
        pendingTargetProgress = nil
        pendingSearchHighlight = target
        emitSavedPlaces()
    }

    /// Removes any active or pending transient search highlight from the reader.
    public func clearSearchHighlight() {
        let hadHighlight = pendingSearchHighlight != nil || activeSearchHighlight != nil
        searchHighlightGeneration &+= 1
        pendingSearchHighlight = nil
        activeSearchHighlight = nil
        removePageFlipSnapshot()
        if hasLoadedInitialChapter, webView != nil {
            let js = "window.__taiyakuReader && window.__taiyakuReader.clearSearchHighlight()"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
        if hadHighlight {
            onSearchHighlightCleared?()
        }
    }

    /// Updates the visible page or chapter live while the user drags the bottom scrubber,
    /// deferring progress persistence until `scrubToBookProgress(_:)` commits on release.
    public func previewScrubToBookProgress(_ fraction: Double) {
        if pendingSearchHighlight != nil || activeSearchHighlight != nil {
            clearSearchHighlight()
        }
        let loc = archive.location(forBookProgress: fraction)
        let target = BookScrubTarget(chapterIndex: loc.chapterIndex, chapterProgress: loc.chapterProgress)
        guard hasLoadedInitialChapter else {
            openFirst(at: target)
            return
        }
        let action = scrubCoordinator.preview(
            target: target,
            currentChapterIndex: currentChapterIndex,
            isChapterReady: isChapterReady
        )
        applyScrubAction(action)
    }

    /// Jumps to an overall book progress fraction (`0.0...1.0`) and persists reading progress,
    /// e.g. when releasing the bottom scrubber.
    public func scrubToBookProgress(_ fraction: Double) {
        clearSearchHighlight()
        let loc = archive.location(forBookProgress: fraction)
        let target = BookScrubTarget(chapterIndex: loc.chapterIndex, chapterProgress: loc.chapterProgress)
        guard hasLoadedInitialChapter else {
            openFirst(at: target)
            return
        }
        let action = scrubCoordinator.commit(
            target: target,
            currentChapterIndex: currentChapterIndex,
            isChapterReady: isChapterReady
        )
        applyScrubAction(action)
    }

    /// Has the book open there, once the reader has a size to lay a chapter out for.
    private func openFirst(at target: BookScrubTarget) {
        currentChapterIndex = target.chapterIndex
        currentChapterProgress = target.chapterProgress
        pendingTargetProgress = target.chapterProgress
        emitSnapshot()
    }

    /// Goes to a position the server already holds, without reporting it back as a new turn.
    public func applyReconciledPosition(bookProgress: Double) {
        // Going back to the place left behind is a turn like any other, so it has to be reported again.
        progressReportGate.reset()
        resetScrubCoordinator()
        previewScrubToBookProgress(bookProgress)
    }

    /// Whether `bookProgress` is already on screen, so that going there would show nothing new.
    public func isShowing(editionKey: String, bookProgress: Double) -> Bool {
        guard editionKey == activeEditionKey, isChapterReady else { return false }
        let target = archive.location(forBookProgress: bookProgress)
        guard target.chapterIndex == currentChapterIndex else { return false }
        if preferences.layoutMode == .paged {
            return BookScrubCoordinator.pageIndex(
                forProgress: target.chapterProgress,
                pagesInChapter: currentPagesInChapter
            ) == currentPageInChapter
        }
        let content = webView.scrollView.contentSize
        let viewport = webView.bounds.size
        return BookScrubCoordinator.isInView(
            progress: target.chapterProgress,
            currentProgress: currentChapterProgress,
            scrollableLength: Double(isVerticalMode ? content.width - viewport.width : content.height - viewport.height),
            viewportLength: Double(isVerticalMode ? viewport.width : viewport.height)
        )
    }

    private func applyScrubAction(_ action: BookScrubAction) {
        switch action {
        case let .jumpInCurrentChapter(progress, emitProgress):
            cancelPendingSameChapterScrubThrottle()
            jumpWithinCurrentChapter(toProgress: progress, emitProgress: emitProgress)
        case let .loadChapter(index, progress, emitProgressOnReady):
            cancelPendingSameChapterScrubThrottle()
            loadChapter(
                index: index,
                targetProgress: progress,
                fragment: nil,
                transition: .none,
                recordBackStack: false,
                suppressProgressOnReady: !emitProgressOnReady,
                preserveScrubQueue: true
            )
        case .deferUntilReady:
            cancelPendingSameChapterScrubThrottle()
        case let .throttleSameChapter(delay):
            scheduleSameChapterScrubFlush(after: delay)
        }
    }

    private func scheduleSameChapterScrubFlush(after delay: TimeInterval) {
        guard sameChapterScrubThrottleWorkItem == nil else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.sameChapterScrubThrottleWorkItem = nil
            if let followUp = self.scrubCoordinator.flushThrottledPreview(
                currentChapterIndex: self.currentChapterIndex,
                isChapterReady: self.isChapterReady
            ) {
                self.applyScrubAction(followUp)
            }
        }
        sameChapterScrubThrottleWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.0, delay), execute: workItem)
    }

    private func cancelPendingSameChapterScrubThrottle() {
        sameChapterScrubThrottleWorkItem?.cancel()
        sameChapterScrubThrottleWorkItem = nil
    }

    private func resetScrubCoordinator() {
        heldJump = nil
        cancelPendingSameChapterScrubThrottle()
        scrubCoordinator.reset()
    }

    private func flushPendingScrubIfNeeded() {
        guard isChapterReady else { return }
        if let followUp = scrubCoordinator.chapterDidBecomeReady(loadedChapterIndex: currentChapterIndex) {
            applyScrubAction(followUp)
        }
    }

    /// Advances to the next page (or next chapter if on the final page of the current chapter).
    ///
    /// Until a layout has put the page at its place, there is none to turn from, and the layout would take the reader
    /// back.
    public func turnToNextPage(
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap
    ) {
        settleActiveBoundaryAnimationImmediately()
        guard isChapterReady, !isPlaceUnsettled else { return }
        if preferences.layoutMode == .scroll {
            stepScrollOffset(forward: true, anchor: anchor, interaction: interaction)
            return
        }

        if currentPageInChapter + 1 < currentPagesInChapter {
            moveToPage(currentPageInChapter + 1)
        } else {
            turnToNextChapter(anchor: anchor, interaction: interaction)
        }
    }

    /// Moves to the previous page (or end of the previous chapter if on page 0).
    public func turnToPreviousPage(
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap
    ) {
        settleActiveBoundaryAnimationImmediately()
        guard isChapterReady, !isPlaceUnsettled else { return }
        if preferences.layoutMode == .scroll {
            stepScrollOffset(forward: false, anchor: anchor, interaction: interaction)
            return
        }

        if currentPageInChapter > 0 {
            moveToPage(currentPageInChapter - 1)
        } else {
            turnToPreviousChapter(landAtEnd: true, anchor: anchor, interaction: interaction)
        }
    }

    private func stepScrollOffset(
        forward: Bool,
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap
    ) {
        let isHorizontalAxis = isVerticalMode
        let dimension = isHorizontalAxis ? webView.bounds.width : webView.bounds.height
        let contentDimension = isHorizontalAxis ? webView.scrollView.contentSize.width : webView.scrollView.contentSize.height
        let maxOffset = max(0, contentDimension - dimension)
        let current = isHorizontalAxis ? webView.scrollView.contentOffset.x : webView.scrollView.contentOffset.y
        let increasing = (forward != isVerticalMode)

        let canStep = increasing ? (current < maxOffset - 8) : (current > 8)
        guard canStep else {
            if forward {
                turnToNextChapter(anchor: anchor, interaction: interaction)
            } else {
                turnToPreviousChapter(landAtEnd: true, anchor: anchor, interaction: interaction)
            }
            return
        }

        liveStyleGeneration &+= 1
        let step = max(120, dimension - 84)
        let targetValue = increasing ? min(maxOffset, current + step) : max(0, current - step)
        let targetOffset = isHorizontalAxis ? CGPoint(x: targetValue, y: 0) : CGPoint(x: 0, y: targetValue)
        let animated = pageTransition != .instant
        webView.scrollView.setContentOffset(targetOffset, animated: animated)
        if animated {
            unfinishedStep = (targetOffset, liveStyleGeneration)
        } else {
            syncMetricsFromScrollOffset()
        }
    }

    private func notifyVolumeBoundary(
        direction: VolumeBoundaryDirection,
        anchor: VolumeBoundaryAnchor?,
        interaction: VolumeBoundaryInteraction
    ) {
        if let onReachVolumeBoundary {
            onReachVolumeBoundary(direction, anchor, interaction)
        } else if direction == .next, let onReachEndOfBook {
            onReachEndOfBook()
        } else {
            onNotice?(direction == .next ? "End of book" : "Start of book")
        }
    }

    public func turnToNextChapter(
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap
    ) {
        settleActiveBoundaryAnimationImmediately()
        guard isChapterReady else { return }
        guard currentChapterIndex + 1 < archive.spine.count else {
            notifyVolumeBoundary(direction: .next, anchor: anchor, interaction: interaction)
            return
        }
        let hadSearchHighlight = activeSearchHighlight != nil
        clearSearchHighlight()
        if preferences.layoutMode == .paged, let slot = readyPreloadedSlot(for: .next) {
            promotePreloadedSlotWithTransition(slot, direction: .next, hadSearchHighlight: hadSearchHighlight)
            return
        }
        loadChapter(
            index: currentChapterIndex + 1,
            targetProgress: 0.0,
            fragment: nil,
            transition: .forward,
            recordBackStack: false
        )
    }

    public func turnToPreviousChapter(
        landAtEnd: Bool = false,
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap
    ) {
        settleActiveBoundaryAnimationImmediately()
        guard isChapterReady else { return }
        guard currentChapterIndex > 0 else {
            notifyVolumeBoundary(direction: .previous, anchor: anchor, interaction: interaction)
            return
        }
        let hadSearchHighlight = activeSearchHighlight != nil
        clearSearchHighlight()
        if landAtEnd, preferences.layoutMode == .paged, let slot = readyPreloadedSlot(for: .previous) {
            promotePreloadedSlotWithTransition(slot, direction: .previous, hadSearchHighlight: hadSearchHighlight)
            return
        }
        loadChapter(
            index: currentChapterIndex - 1,
            targetProgress: landAtEnd ? 1.0 : 0.0,
            fragment: nil,
            transition: .backward,
            recordBackStack: false
        )
    }

    /// Returns to the location saved before the last TOC or internal link jump.
    public func navigateBack() {
        resetScrubCoordinator()
        guard let previous = savedPlaces.pop() else { return }
        goBack(to: previous)
    }

    /// Returns to where the reader was before the first search result.
    public func returnToSearchStart() {
        guard let start = savedPlaces.returnToSearchStart() else { return }
        resetScrubCoordinator()
        goBack(to: start)
    }

    /// Lets go of the place where the search began. The places that Back leads to stay.
    public func forgetSearchStart() {
        savedPlaces.forgetSearchStart()
        // Also when another archive has taken it already, which tells nothing before it has loaded.
        emitSavedPlaces()
    }

    private func goBack(to place: SavedPlace) {
        let previous = place.location
        clearSearchHighlight()
        guard hasLoadedInitialChapter else {
            openFirst(at: BookScrubTarget(
                chapterIndex: previous.chapterIndex, chapterProgress: previous.chapterProgress
            ))
            return
        }
        if previous.chapterIndex == currentChapterIndex, isChapterReady {
            jumpWithinCurrentChapter(toProgress: previous.chapterProgress, returningTo: place.known)
            emitSnapshot()
        } else {
            loadChapter(
                index: previous.chapterIndex,
                targetProgress: previous.chapterProgress,
                fragment: nil,
                transition: .none,
                recordBackStack: false,
                returningTo: place.known
            )
            emitSavedPlaces()
        }
    }

    public func cleanup() {
        chapterLoadGeneration &+= 1
        searchHighlightGeneration &+= 1
        liveStyleGeneration &+= 1
        pendingPostDragVerticalSyncFrom = nil
        inFlightReadyTarget = nil
        resetScrubCoordinator()
        cancelPendingResizeDebounce()
        panelMovement.cancel()
        panelCover?.remove()
        tapGesturePolicy.recordDragOrReset()
        layoutMetadataDetectionTask?.cancel()
        layoutMetadataDetectionTask = nil
        invalidateSwipeDisplayLink()
        invalidatePreloadedChapters()
        removeTransitionSnapshot()
        pendingSearchHighlight = nil
        activeSearchHighlight = nil
        (webView as? BookWebView)?.removeBridge()
        webView?.stopLoading()
    }

    // MARK: - Keyboard Actions

    // Arrow keys follow the active reading progression axis (RTL for vertical Japanese and horizontal RTL books).
    @objc private func handleRightArrowKey() {
        pressKey()
        if isRTL {
            turnToPreviousPage(interaction: .keyboard)
        } else {
            turnToNextPage(interaction: .keyboard)
        }
    }

    @objc private func handleLeftArrowKey() {
        pressKey()
        if isRTL {
            turnToNextPage(interaction: .keyboard)
        } else {
            turnToPreviousPage(interaction: .keyboard)
        }
    }

    @objc private func handleNextPageKey() {
        pressKey()
        turnToNextPage(interaction: .keyboard)
    }

    @objc private func handlePreviousPageKey() {
        pressKey()
        turnToPreviousPage(interaction: .keyboard)
    }

    private func pressKey() {
        turnClock.pressKey(now: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: - Internal Rendering & Transitions

    private func currentViewportMetrics() -> BookViewportMetrics {
        let size = panelMovement.pageSize(in: view)
        let safe = view.safeAreaInsets
        return BookViewportMetrics.resolve(
            width: Double(size.width),
            height: Double(size.height),
            safeAreaTop: Double(safe.top),
            safeAreaBottom: Double(safe.bottom),
            readingLineReserve: BookViewportMetrics.readingLineReserve(
                shown: preferences.showsReadingLine,
                traits: view.traitCollection
            ),
            windowFillsScreen: BookViewportMetrics.windowFillsScreen(view),
            previous: resizeDebounceState.lastAppliedMetrics
        )
    }

    private func applyThemeChrome() {
        let rgb = preferences.theme.backgroundRGB
        let bgColor = UIColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
        view.backgroundColor = bgColor
        backdropView.backgroundColor = bgColor
        webView?.backgroundColor = bgColor
        webView?.underPageBackgroundColor = bgColor
        webView?.scrollView.backgroundColor = bgColor
        if isActiveSession {
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    private func configureScrollViewMode(on targetWebView: WKWebView? = nil) {
        let isPaged = preferences.layoutMode == .paged
        if targetWebView == nil {
            pagedSwipePanGesture?.isEnabled = isPaged
        }
        guard let scrollView = (targetWebView ?? webView)?.scrollView else { return }
        if isPaged {
            // In paged mode, our unified UIPanGestureRecognizer + 120Hz critically damped spring
            // owns all horizontal swipes so intra-chapter and chapter-boundary turns are identical.
            scrollView.isScrollEnabled = false
            scrollView.isPagingEnabled = false
            scrollView.alwaysBounceHorizontal = false
            scrollView.alwaysBounceVertical = false
            scrollView.showsHorizontalScrollIndicator = false
            scrollView.showsVerticalScrollIndicator = false
        } else {
            scrollView.isScrollEnabled = true
            scrollView.isPagingEnabled = false
            scrollView.alwaysBounceHorizontal = isVerticalMode
            scrollView.alwaysBounceVertical = !isVerticalMode
            scrollView.showsHorizontalScrollIndicator = isVerticalMode
            scrollView.showsVerticalScrollIndicator = !isVerticalMode
        }
    }

    private func loadChapter(
        index: Int,
        targetProgress: Double,
        fragment: String?,
        transition: ChapterTransitionDirection,
        recordBackStack: Bool,
        suppressProgressOnReady: Bool = false,
        preserveScrubQueue: Bool = false,
        returningTo known: KnownPlace? = nil
    ) {
        guard archive.spine.indices.contains(index) else {
            notifyFirstContentReadyOnce()
            return
        }

        panelCover?.pageWillChange()
        heldJump = nil
        if !preserveScrubQueue {
            resetScrubCoordinator()
        }
        invalidatePreloadedChapters()

        if recordBackStack && hasLoadedInitialChapter {
            pushCurrentLocationToBackStack()
        }

        // Stop residual scroll momentum before capturing snapshot / loading next chapter.
        scrollDragStartWasAtBottom = false
        scrollDragStartWasAtTop = false
        lastDragTouchPointInView = nil
        webView.scrollView.setContentOffset(webView.scrollView.contentOffset, animated: false)

        // Capture or preserve an opaque snapshot before loading so chapter changes never flash blank.
        if transitionSnapshotView == nil {
            if let existingFlip = pageFlipSnapshotView {
                pageFlipSnapshotView = nil
                pageFlipGeneration &+= 1
                transitionSnapshotView = existingFlip
            } else if isChapterReady, let snap = webView.snapshotView(afterScreenUpdates: false) {
                snap.frame = webView.frame
                snap.backgroundColor = view.backgroundColor
                snap.isOpaque = true
                snap.isUserInteractionEnabled = false
                layPagePicture(snap)
                transitionSnapshotView = snap
            }
        } else {
            removePageFlipSnapshot()
        }
        webView?.transform = .identity

        chapterLoadGeneration &+= 1
        searchHighlightGeneration &+= 1
        liveStyleGeneration &+= 1
        returnedPlace = known.map { ($0, liveStyleGeneration) }
        suppressProgressEmit = suppressProgressOnReady
        isChapterReady = false
        if index != currentChapterIndex {
            currentPageInChapter = 0
            currentPagesInChapter = 1
        }
        currentChapterIndex = index
        currentChapterProgress = Self.finiteClamp(targetProgress, min: 0.0, max: 1.0, fallback: 0.0)
        currentScrollMaxOffset = nil
        inFlightReadyTarget = nil
        pendingTargetProgress = currentChapterProgress
        pendingTargetFragment = fragment
        pendingTransitionDirection = transition

        let metrics = currentViewportMetrics()
        cancelPendingResizeDebounce()
        resizeDebounceState.recordApplied(metrics)
        schemeHandler.update(preferences: preferences, metrics: metrics, isVertical: isVerticalMode)

        let spineItem = archive.spine[index]
        let chapterURL = EPUBURLSchemeHandler.spineURL(for: spineItem, host: schemeHandler.archiveHost)
        webView.load(URLRequest(url: ChapterLoad.address(of: chapterURL, load: chapterLoadGeneration)))
    }

    private func reloadCurrentChapterPreservingPendingTarget() {
        let preservedSearch = pendingSearchHighlight ?? inFlightReadyTarget?.searchHighlight
        let preservedFragment = pendingTargetFragment ?? inFlightReadyTarget?.fragment
        let preservedProgress = pendingTargetProgress ?? inFlightReadyTarget?.progress ?? progressToKeep
        loadChapter(
            index: currentChapterIndex,
            targetProgress: preservedProgress,
            fragment: preservedFragment,
            transition: .none,
            recordBackStack: false,
            // Only a chapter still on its way has a turn to report. One that was on screen comes back
            // without anyone having turned to it, and a report would send its place over a newer one, unless a
            // jump still waits to be made.
            suppressProgressOnReady: suppressProgressEmit || (isChapterReady && !isKeptProgressUnreported),
            preserveScrubQueue: true
        )
        if let preservedSearch {
            pendingTargetProgress = nil
            pendingTargetFragment = nil
            pendingSearchHighlight = preservedSearch
        }
    }

    private func pageContentOffset(forPage page: Int) -> CGPoint {
        pageContentOffset(
            forPage: page,
            on: webView,
            pagesInChapter: currentPagesInChapter,
            isRTL: isRTL
        )
    }

    private func moveToPage(_ targetPage: Int) {
        settleActiveBoundaryAnimationImmediately()
        resetScrubCoordinator()
        let clamped = min(max(targetPage, 0), max(0, currentPagesInChapter - 1))
        guard clamped != currentPageInChapter else { return }
        liveStyleGeneration &+= 1
        let startOffsetX = Double(webView.scrollView.contentOffset.x)
        let targetOffset = pageContentOffset(forPage: clamped)
        let targetOffsetX = Double(targetOffset.x)

        if webView.scrollView.isDecelerating {
            webView.scrollView.setContentOffset(webView.scrollView.contentOffset, animated: false)
        }

        switch pageTransition {
        case .slide:
            currentPageInChapter = clamped
            updateProgressFromCurrentPage()
            let minX = min(startOffsetX, targetOffsetX)
            let maxX = max(startOffsetX, targetOffsetX)
            let spring = BookSwipeSpringState(
                startValue: 0.0,
                targetValue: startOffsetX - targetOffsetX,
                initialVelocity: 0.0
            )
            startUnifiedSwipeSpring(
                kind: .inChapter(
                    targetPage: clamped,
                    startOffsetX: startOffsetX,
                    minOffsetX: minX,
                    maxOffsetX: maxX
                ),
                spring: spring,
                followsSwipe: false
            )
        case .fade:
            let snap = captureOrReusePageFlipSnapshot()
            webView.scrollView.setContentOffset(targetOffset, animated: false)
            currentPageInChapter = clamped
            updateProgressFromCurrentPage()
            if let snap {
                revealPageAfterWebKitPaint(snapshot: snap, animatedFade: true)
            }
        case .instant:
            let snap = captureOrReusePageFlipSnapshot()
            webView.scrollView.setContentOffset(targetOffset, animated: false)
            currentPageInChapter = clamped
            updateProgressFromCurrentPage()
            if let snap {
                revealPageAfterWebKitPaint(snapshot: snap, animatedFade: false)
            }
        }
    }

    private func captureOrReusePageFlipSnapshot() -> UIView? {
        if let existing = pageFlipSnapshotView {
            return existing
        }
        guard let snap = webView.snapshotView(afterScreenUpdates: false) else {
            return nil
        }
        snap.frame = webView.frame
        snap.backgroundColor = view.backgroundColor
        snap.isOpaque = true
        snap.isUserInteractionEnabled = false
        layPagePicture(snap)
        pageFlipSnapshotView = snap
        return snap
    }

    /// Lays a picture of the page over the web view. On top it would show over the cover of a moving panel.
    private func layPagePicture(_ picture: UIView) {
        if isPageCovered, let panelCover {
            view.insertSubview(picture, belowSubview: panelCover)
        } else {
            view.addSubview(picture)
        }
    }

    private func revealPageAfterWebKitPaint(snapshot snap: UIView, animatedFade: Bool) {
        pageFlipGeneration &+= 1
        let generation = pageFlipGeneration
        afterWebKitPaintCommit { [weak self] in
            guard let self, self.pageFlipGeneration == generation, self.pageFlipSnapshotView === snap else { return }
            self.fadeOutPageFlipSnapshot(snap, animatedFade: animatedFade)
        }
    }

    private func fadeOutPageFlipSnapshot(_ snap: UIView, animatedFade: Bool) {
        pageFlipSnapshotView = nil
        if animatedFade {
            fadingPageFlipSnapshotView = snap
            UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                snap.alpha = 0
            } completion: { _ in
                snap.removeFromSuperview()
            }
        } else {
            snap.removeFromSuperview()
        }
    }

    private func afterWebKitPaintCommit(
        on targetWebView: WKWebView? = nil,
        timeoutMilliseconds: Int = 180,
        _ action: @escaping @MainActor () -> Void
    ) {
        (targetWebView ?? webView!).afterPaintCommit(
            fallbackWorld: BookWebView.bridgeWorld,
            timeoutMilliseconds: timeoutMilliseconds,
            action
        )
    }

    private func removePageFlipSnapshot() {
        pageFlipGeneration &+= 1
        pageFlipSnapshotView?.removeFromSuperview()
        pageFlipSnapshotView = nil
    }

    private func finishActiveFallbackTransitionImmediately() {
        guard let fallback = activeFallbackTransition else { return }
        activeFallbackTransition = nil
        fallback.animator.stopAnimation(true)
        fallback.snapshot.removeFromSuperview()
        webView?.transform = .identity
    }

    private func startTrackedFallbackTransition(snapshot: UIView, animator: UIViewPropertyAnimator) {
        finishActiveFallbackTransitionImmediately()
        animator.isUserInteractionEnabled = true
        activeFallbackTransition = (snapshot: snapshot, animator: animator)
        animator.addCompletion { [weak self] _ in
            Task { @MainActor [weak self] in
                if self?.activeFallbackTransition?.snapshot === snapshot {
                    self?.activeFallbackTransition = nil
                }
                snapshot.removeFromSuperview()
                self?.webView?.transform = .identity
            }
        }
        animator.startAnimation()
    }

    private func completeChapterTransition() {
        guard let snap = transitionSnapshotView else { return }
        transitionSnapshotView = nil

        let direction = isPageCovered ? .none : pendingTransitionDirection
        pendingTransitionDirection = .none
        emitSnapshot()

        if direction == .none {
            snap.removeFromSuperview()
            flushPendingScrubIfNeeded()
            scheduleAdjacentChapterPreloads()
            return
        }

        // Swipe-triggered fallback chapter loads always slide with paging spring momentum,
        // even when tap pageTransition is .instant or .fade.
        if direction == .forwardSwipe || direction == .backwardSwipe {
            let width = Double(view.bounds.width)
            let boundaryDir: BookBoundarySwipeDirection = (direction == .forwardSwipe) ? .next : .previous
            let sign = BookBoundarySwipeMath.screenMotionSign(direction: boundaryDir, isRTL: isRTL)
            let shift = CGFloat(sign * width)
            if abs(shift) < 1 {
                snap.removeFromSuperview()
            } else {
                webView.transform = CGAffineTransform(translationX: -shift, y: 0)
                let spring = BookBoundarySwipeMath.springParameters(
                    remainingDistanceX: Double(shift),
                    fingerVelocityX: 0.0
                )
                let timing = UISpringTimingParameters(
                    mass: CGFloat(spring.mass),
                    stiffness: CGFloat(spring.stiffness),
                    damping: CGFloat(spring.damping),
                    initialVelocity: .zero
                )
                let animator = UIViewPropertyAnimator(duration: 0, timingParameters: timing)
                animator.addAnimations {
                    snap.transform = CGAffineTransform(translationX: shift, y: 0)
                    self.webView.transform = .identity
                }
                startTrackedFallbackTransition(snapshot: snap, animator: animator)
            }
            flushPendingScrubIfNeeded()
            scheduleAdjacentChapterPreloads()
            return
        }

        switch preferences.pageTransition {
        case .instant:
            snap.removeFromSuperview()
            flushPendingScrubIfNeeded()
            scheduleAdjacentChapterPreloads()
        case .fade:
            let animator = UIViewPropertyAnimator(duration: 0.18, curve: .easeOut) {
                snap.alpha = 0
            }
            startTrackedFallbackTransition(snapshot: snap, animator: animator)
            flushPendingScrubIfNeeded()
            scheduleAdjacentChapterPreloads()
        case .slide:
            let width = view.bounds.width
            // Slide direction follows the reading progression axis (RTL for vertical Japanese and horizontal RTL books).
            let shift: CGFloat
            switch direction {
            case .forward, .forwardSwipe: shift = isRTL ? width : -width
            case .backward, .backwardSwipe: shift = isRTL ? -width : width
            case .fade:
                let animator = UIViewPropertyAnimator(duration: 0.18, curve: .easeOut) {
                    snap.alpha = 0
                }
                startTrackedFallbackTransition(snapshot: snap, animator: animator)
                flushPendingScrubIfNeeded()
                scheduleAdjacentChapterPreloads()
                return
            case .none: shift = 0
            }
            if shift == 0 {
                snap.removeFromSuperview()
                flushPendingScrubIfNeeded()
                scheduleAdjacentChapterPreloads()
                return
            }
            webView.transform = CGAffineTransform(translationX: -shift, y: 0)
            let spring = BookBoundarySwipeMath.springParameters(
                remainingDistanceX: Double(shift),
                fingerVelocityX: 0.0
            )
            let timing = UISpringTimingParameters(
                mass: CGFloat(spring.mass),
                stiffness: CGFloat(spring.stiffness),
                damping: CGFloat(spring.damping),
                initialVelocity: .zero
            )
            let animator = UIViewPropertyAnimator(duration: 0, timingParameters: timing)
            animator.addAnimations {
                snap.transform = CGAffineTransform(translationX: shift, y: 0)
                self.webView.transform = .identity
            }
            startTrackedFallbackTransition(snapshot: snap, animator: animator)
            flushPendingScrubIfNeeded()
            scheduleAdjacentChapterPreloads()
        }
    }

    private func removeTransitionSnapshot() {
        finishActiveFallbackTransitionImmediately()
        removePageFlipSnapshot()
        transitionSnapshotView?.removeFromSuperview()
        transitionSnapshotView = nil
        webView?.transform = .identity
    }

    /// Has the bridge note what is on screen, unless it knows.
    private func rememberPlace(wasVertical: Bool? = nil) {
        guard rememberedPlaceGeneration != liveStyleGeneration else { return }
        rememberedPlaceGeneration = liveStyleGeneration
        // The web view may still be on its way to the page or scroll offset that the reader has moved to.
        let position: String
        if preferences.layoutMode == .paged {
            position = "\(currentPageInChapter)"
        } else if isChapterReady {
            let verticalAxis = wasVertical ?? isVerticalMode
            let scrollOffset: Double
            if verticalAxis {
                let maxX = max(0.0, Double(webView.scrollView.contentSize.width - webView.bounds.width))
                scrollOffset = max(0.0, maxX - Double(webView.scrollView.contentOffset.x))
            } else {
                scrollOffset = max(0.0, Double(webView.scrollView.contentOffset.y))
            }
            position = scrollOffset.isFinite ? "\(scrollOffset)" : "undefined"
        } else {
            position = "undefined"
        }
        let left = knownOfReturn?.script ?? "undefined"
        webView.evaluateJavaScript(
            "window.__taiyakuReader && window.__taiyakuReader.rememberPlace(\(position), \(left))",
            completionHandler: nil
        )
    }

    private func applyLiveStyleUpdate(
        metrics: BookViewportMetrics,
        wasVertical: Bool? = nil,
        withSnapshotReveal: Bool = false
    ) {
        liveStyleUpdateCount += 1
        layoutUnderWay = (liveStyleUpdateCount, chapterLoadGeneration)
        panelCover?.pageWillChange()
        rememberPlace(wasVertical: wasVertical)
        let vertical = isVerticalMode
        let css = BookThemeCSSGenerator.makeCSS(preferences: preferences, metrics: metrics, isVertical: vertical)
        let isPaged = preferences.layoutMode == .paged
        let escapedCSS = jsStringLiteral(css)
        let js = "window.__taiyakuReader && window.__taiyakuReader.applyStyle(\(escapedCSS), \(metrics.width), \(metrics.height), \(isPaged ? "true" : "false"), \(vertical ? "true" : "false"), true)"

        if withSnapshotReveal {
            if webView.scrollView.isDecelerating {
                webView.scrollView.setContentOffset(webView.scrollView.contentOffset, animated: false)
            }
        }
        liveStyleGeneration &+= 1
        rememberedPlaceGeneration = liveStyleGeneration
        let expectedStyleGeneration = liveStyleGeneration
        let expectedLoadGeneration = chapterLoadGeneration
        let expectedLayout = liveStyleUpdateCount
        let snap = withSnapshotReveal ? captureOrReusePageFlipSnapshot() : nil
        let expectedFlipGeneration: UInt64?
        if snap != nil {
            pageFlipGeneration &+= 1
            expectedFlipGeneration = pageFlipGeneration
        } else {
            expectedFlipGeneration = nil
        }

        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self else { return }
            guard self.chapterLoadGeneration == expectedLoadGeneration,
                  self.liveStyleGeneration == expectedStyleGeneration
            else {
                if let snap, let expectedFlipGeneration,
                   self.pageFlipGeneration == expectedFlipGeneration,
                   self.pageFlipSnapshotView === snap
                {
                    self.removePageFlipSnapshot()
                }
                // A search result or a swipe ends the wait for this layout, which is the last one asked for all the
                // same.
                self.endLayout(expectedLayout)
                return
            }
            let metricsDict = result as? [String: Any]
            // The scrubber would jump back to a place that a jump is about to leave.
            self.applyMetricsDictionary(metricsDict, emitProgress: false, shouldEmitSnapshot: self.heldJump == nil)

            let reportedScrollWidth = (metricsDict?["scrollWidth"] as? Double)
                ?? (metricsDict?["scrollWidth"] as? NSNumber)?.doubleValue
            self.waitForWebKitLayoutAndSyncLiveStyle(
                expectedLoadGeneration: expectedLoadGeneration,
                expectedStyleGeneration: expectedStyleGeneration,
                expectedLayout: expectedLayout,
                reportedScrollWidth: reportedScrollWidth,
                snapshot: snap,
                expectedFlipGeneration: expectedFlipGeneration,
                allowContentSizeRetry: true
            )
        }
    }

    private func waitForWebKitLayoutAndSyncLiveStyle(
        expectedLoadGeneration: UInt64,
        expectedStyleGeneration: UInt64,
        expectedLayout: Int,
        reportedScrollWidth: Double?,
        snapshot snap: UIView?,
        expectedFlipGeneration: UInt64?,
        allowContentSizeRetry: Bool
    ) {
        afterWebKitPaintCommit { [weak self] in
            guard let self else { return }

            let canSyncOffset =
                self.chapterLoadGeneration == expectedLoadGeneration
                && self.liveStyleGeneration == expectedStyleGeneration
                && self.isChapterReady
                && !self.isUserInteractingWithPages

            let contentSizePending = allowContentSizeRetry
                && canSyncOffset
                && (self.isVerticalMode || (self.preferences.layoutMode == .paged && self.isRTL))
                && (reportedScrollWidth.map {
                    $0.isFinite && abs(Double(self.webView.scrollView.contentSize.width) - $0) > 4.0
                } ?? false)

            if contentSizePending {
                self.waitForWebKitLayoutAndSyncLiveStyle(
                    expectedLoadGeneration: expectedLoadGeneration,
                    expectedStyleGeneration: expectedStyleGeneration,
                    expectedLayout: expectedLayout,
                    reportedScrollWidth: reportedScrollWidth,
                    snapshot: snap,
                    expectedFlipGeneration: expectedFlipGeneration,
                    allowContentSizeRetry: false
                )
                return
            }

            let didAdjustOffset = canSyncOffset
                ? self.syncScrollViewContentOffsetAfterLiveStyleUpdate()
                : false
            self.endLayout(expectedLayout)

            guard let snap,
                  let expectedFlipGeneration,
                  self.chapterLoadGeneration == expectedLoadGeneration,
                  self.pageFlipGeneration == expectedFlipGeneration,
                  self.pageFlipSnapshotView === snap
            else {
                return
            }

            if didAdjustOffset {
                self.revealPageAfterWebKitPaint(snapshot: snap, animatedFade: !self.isPageCovered)
            } else {
                self.fadeOutPageFlipSnapshot(snap, animatedFade: !self.isPageCovered)
            }
        }
    }

    @discardableResult
    private func syncScrollViewContentOffsetAfterLiveStyleUpdate() -> Bool {
        let scrollView = webView.scrollView
        if preferences.layoutMode == .paged {
            let targetOffset = pageContentOffset(forPage: currentPageInChapter)
            let deltaX = abs(Double(scrollView.contentOffset.x - targetOffset.x))
            let deltaY = abs(Double(scrollView.contentOffset.y - targetOffset.y))
            guard deltaX > 1.0 || deltaY > 1.0 else { return false }
            scrollView.setContentOffset(targetOffset, animated: false)
            return true
        }

        if isVerticalMode {
            let width = max(1.0, Double(webView.bounds.width))
            let maxOffsetX = max(0.0, Double(scrollView.contentSize.width) - width)
            let targetX = currentChapterProgress <= 0.0001
                ? maxOffsetX
                : max(0.0, min(maxOffsetX, maxOffsetX * (1.0 - currentChapterProgress)))
            let targetOffset = CGPoint(x: CGFloat(targetX), y: 0)
            let deltaX = abs(Double(scrollView.contentOffset.x) - targetX)
            let deltaY = abs(Double(scrollView.contentOffset.y))
            guard deltaX > 2.0 || deltaY > 1.0 else { return false }
            scrollView.setContentOffset(targetOffset, animated: false)
            return true
        }

        if currentChapterProgress <= 0.0001 {
            let deltaX = abs(Double(scrollView.contentOffset.x))
            let deltaY = abs(Double(scrollView.contentOffset.y))
            guard deltaX > 1.0 || deltaY > 1.0 else { return false }
            scrollView.setContentOffset(.zero, animated: false)
            return true
        }

        if abs(Double(scrollView.contentOffset.x)) > 1.0 {
            scrollView.setContentOffset(CGPoint(x: 0, y: scrollView.contentOffset.y), animated: false)
            return true
        }
        return false
    }

    private func jumpWithinCurrentChapter(
        toProgress fraction: Double,
        emitProgress: Bool = true,
        returningTo known: KnownPlace? = nil
    ) {
        // The layout would take the reader back.
        guard !isPlaceUnsettled else {
            heldJump = (fraction, emitProgress, known)
            return
        }
        settleActiveBoundaryAnimationImmediately()
        liveStyleGeneration &+= 1
        returnedPlace = known.map { ($0, liveStyleGeneration) }
        if webView.scrollView.isDecelerating {
            webView.scrollView.setContentOffset(webView.scrollView.contentOffset, animated: false)
        }
        let clamped = Self.finiteClamp(fraction, min: 0.0, max: 1.0, fallback: 0.0)
        if preferences.layoutMode == .paged {
            let targetPage = BookScrubCoordinator.pageIndex(
                forProgress: clamped,
                pagesInChapter: currentPagesInChapter
            )
            let offset = pageContentOffset(forPage: targetPage)
            let offsetNeedsSync = abs(webView.scrollView.contentOffset.x - offset.x) > 1.0
                || abs(webView.scrollView.contentOffset.y - offset.y) > 1.0
            if targetPage == currentPageInChapter && !offsetNeedsSync && !emitProgress {
                return
            }
            if offsetNeedsSync {
                webView.scrollView.setContentOffset(offset, animated: false)
            }
            currentPageInChapter = targetPage
            updateProgressFromCurrentPage(emitProgress: emitProgress)
        } else if isChapterReady {
            webView.scrollView.setContentOffset(scrollOffset(forProgress: clamped), animated: false)
            currentChapterProgress = clamped
            emitSnapshot()
            if emitProgress {
                emitProgressUpdate()
            }
        } else {
            let js = "window.__taiyakuReader && window.__taiyakuReader.scrollToProgress(\(clamped))"
            webView.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self else { return }
                self.applyMetricsDictionary(result as? [String: Any], emitProgress: emitProgress)
            }
        }
    }

    private func scrollOffset(forProgress progress: Double) -> CGPoint {
        let target = BookScrubCoordinator.scrollOffset(
            forProgress: progress,
            viewportWidth: Double(webView.bounds.width),
            viewportHeight: Double(webView.bounds.height),
            contentWidth: Double(webView.scrollView.contentSize.width),
            contentHeight: Double(webView.scrollView.contentSize.height),
            isVertical: isVerticalMode
        )
        return CGPoint(x: target.x, y: target.y)
    }

    private func scrollToFragment(_ fragment: String) {
        resetScrubCoordinator()
        guard isChapterReady else {
            pendingTargetFragment = fragment
            pendingTargetProgress = nil
            suppressProgressEmit = false
            return
        }
        liveStyleGeneration &+= 1
        let expectedGeneration = chapterLoadGeneration
        let escaped = jsStringLiteral(fragment)
        let js = "window.__taiyakuReader && window.__taiyakuReader.scrollToFragment(\(escaped))"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self, self.chapterLoadGeneration == expectedGeneration else { return }
            self.applyMetricsDictionary(result as? [String: Any], emitProgress: true)
        }
    }

    private func makeHighlightSearchMatchJS(_ target: PendingSearchHighlight) -> String {
        let escapedQuery = jsStringLiteral(target.query)
        return "window.__taiyakuReader && window.__taiyakuReader.highlightSearchMatch(\(escapedQuery), \(target.occurrenceInChapter), \(target.fallbackUTF16Offset))"
    }

    private func applySearchHighlightInCurrentChapter(_ target: PendingSearchHighlight) {
        liveStyleGeneration &+= 1
        if webView.scrollView.isDecelerating {
            webView.scrollView.setContentOffset(webView.scrollView.contentOffset, animated: false)
        }
        searchHighlightGeneration &+= 1
        let highlightGeneration = searchHighlightGeneration
        let loadGeneration = chapterLoadGeneration
        let previousPage = currentPageInChapter
        let snap = (preferences.layoutMode == .paged && transitionSnapshotView == nil)
            ? captureOrReusePageFlipSnapshot()
            : nil
        let js = makeHighlightSearchMatchJS(target)

        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self,
                  self.chapterLoadGeneration == loadGeneration,
                  self.searchHighlightGeneration == highlightGeneration
            else {
                return
            }
            let payload = result as? [String: Any]
            let found = (payload?["found"] as? Bool) ?? false
            if found {
                self.activeSearchHighlight = (chapterIndex: self.currentChapterIndex, target: target)
                self.applyMetricsDictionary(payload?["metrics"] as? [String: Any], emitProgress: true)
            } else {
                self.activeSearchHighlight = nil
                self.emitSnapshot()
            }
            if let snap {
                if found && self.currentPageInChapter != previousPage {
                    self.revealPageAfterWebKitPaint(
                        snapshot: snap,
                        animatedFade: self.pageTransition == .fade
                    )
                } else {
                    self.removePageFlipSnapshot()
                }
            }
            if !found {
                self.onSearchHighlightCleared?()
            }
        }
    }

    private func handleScriptMessage(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String
        else { return }

        guard type == "ready" else { return }
        if message.webView === webView {
            let load = ChapterLoad.number(in: body["address"] as? String)
            guard chapterReadiness.takes(load, currentLoad: chapterLoadGeneration) else { return }
            handleChapterReady(metricsDict: body)
        } else if let slot = nextChapterSlot, message.webView === slot.webView {
            handlePreloadedChapterReady(slot, metricsDict: body)
        } else if let slot = previousChapterSlot, message.webView === slot.webView {
            handlePreloadedChapterReady(slot, metricsDict: body)
        }
    }

    private func handleChapterReady(metricsDict: [String: Any]) {
        let known = knownOfReturn
        liveStyleGeneration &+= 1
        let expectedGeneration = chapterLoadGeneration
        applyPageCount(from: metricsDict)

        if let searchTarget = pendingSearchHighlight {
            inFlightReadyTarget = (progress: nil, fragment: nil, searchHighlight: searchTarget)
            pendingSearchHighlight = nil
            pendingTargetFragment = nil
            pendingTargetProgress = nil
            let expectedHighlightGeneration = searchHighlightGeneration
            let js = makeHighlightSearchMatchJS(searchTarget)
            webView.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self else { return }
                let payload = result as? [String: Any]
                let found = (payload?["found"] as? Bool) ?? false
                self.completeAsyncReadyStep(
                    expectedGeneration: expectedGeneration,
                    metricsDict: payload?["metrics"] as? [String: Any],
                    searchApplied: (
                        target: searchTarget,
                        found: found,
                        expectedHighlightGeneration: expectedHighlightGeneration
                    )
                )
            }
        } else if let fragment = pendingTargetFragment {
            inFlightReadyTarget = (progress: nil, fragment: fragment, searchHighlight: nil)
            pendingTargetFragment = nil
            pendingTargetProgress = nil
            let escaped = jsStringLiteral(fragment)
            let js = "window.__taiyakuReader && window.__taiyakuReader.scrollToFragment(\(escaped))"
            webView.evaluateJavaScript(js) { [weak self] result, _ in
                self?.completeAsyncReadyStep(
                    expectedGeneration: expectedGeneration,
                    metricsDict: result as? [String: Any]
                )
            }
        } else if var targetProgress = pendingTargetProgress {
            pendingTargetProgress = nil
            if let preReady = scrubCoordinator.consumePreReadySameChapterUpdate(
                forLoadedChapter: currentChapterIndex
            ) {
                targetProgress = preReady.progress
                if preReady.shouldCommit {
                    suppressProgressEmit = false
                }
            } else {
                returnedPlace = known.map { ($0, liveStyleGeneration) }
            }
            if targetProgress <= 0.0001 && !isRTL {
                // Fast path for forward LTR chapter loads: avoid an extra JS IPC round-trip when landing at start.
                inFlightReadyTarget = nil
                let shouldEmit = !suppressProgressEmit
                suppressProgressEmit = false
                webView.scrollView.setContentOffset(.zero, animated: false)
                currentPageInChapter = 0
                currentChapterProgress = 0.0
                isChapterReady = true
                if transitionSnapshotView == nil {
                    emitSnapshot()
                }
                if shouldEmit {
                    emitProgressUpdate()
                }
                showReadyChapter(expectedGeneration: expectedGeneration)
            } else {
                inFlightReadyTarget = (progress: targetProgress, fragment: nil, searchHighlight: nil)
                let jsProgress = targetProgress <= 0.0001 ? 0.0 : targetProgress
                let js = "window.__taiyakuReader && window.__taiyakuReader.scrollToProgress(\(jsProgress))"
                webView.evaluateJavaScript(js) { [weak self] result, _ in
                    self?.completeAsyncReadyStep(
                        expectedGeneration: expectedGeneration,
                        metricsDict: result as? [String: Any]
                    )
                }
            }
        } else {
            inFlightReadyTarget = nil
            suppressProgressEmit = false
            isChapterReady = true
            applyMetricsDictionary(
                metricsDict,
                emitProgress: false,
                shouldEmitSnapshot: transitionSnapshotView == nil
            )
            showReadyChapter(expectedGeneration: expectedGeneration)
        }
    }

    private func completeAsyncReadyStep(
        expectedGeneration: UInt64,
        metricsDict: [String: Any]?,
        searchApplied: (target: PendingSearchHighlight, found: Bool, expectedHighlightGeneration: UInt64)? = nil
    ) {
        guard chapterLoadGeneration == expectedGeneration else { return }
        inFlightReadyTarget = nil
        let shouldEmit = !suppressProgressEmit
        suppressProgressEmit = false
        isChapterReady = true

        if let deferredSearch = pendingSearchHighlight {
            pendingSearchHighlight = nil
            pendingTargetFragment = nil
            pendingTargetProgress = nil
            activeSearchHighlight = nil
            applySearchHighlightInCurrentChapter(deferredSearch)
            revealChapterAfterWebKitPaint(expectedGeneration: expectedGeneration)
            return
        }
        if let deferredFragment = pendingTargetFragment {
            pendingTargetFragment = nil
            scrollToFragment(deferredFragment)
            revealChapterAfterWebKitPaint(expectedGeneration: expectedGeneration)
            return
        }

        let emitSnapshotNow = transitionSnapshotView == nil
        var shouldNotifyHighlightCleared = false
        if let searchApplied {
            if searchHighlightGeneration == searchApplied.expectedHighlightGeneration {
                activeSearchHighlight = searchApplied.found
                    ? (chapterIndex: currentChapterIndex, target: searchApplied.target)
                    : nil
                shouldNotifyHighlightCleared = !searchApplied.found
                applyMetricsDictionary(
                    metricsDict,
                    emitProgress: shouldEmit,
                    shouldEmitSnapshot: emitSnapshotNow
                )
            } else {
                activeSearchHighlight = nil
                applyMetricsDictionary(
                    metricsDict,
                    emitProgress: shouldEmit,
                    shouldEmitSnapshot: emitSnapshotNow
                )
            }
        } else {
            applyMetricsDictionary(
                metricsDict,
                emitProgress: shouldEmit,
                shouldEmitSnapshot: emitSnapshotNow
            )
        }
        if (isVerticalMode || (preferences.layoutMode == .paged && isRTL))
            && currentPageInChapter == 0
            && currentChapterProgress <= 0.0001
        {
            // In RTL paged and vertical modes, page 0 rests at maxOffsetX; ensure UIScrollView is synced
            // if window.scrollTo(0, 0) was a no-op or settled at a pre-sentinel offset.
            let width = max(1.0, Double(webView.bounds.width))
            let maxOffsetX = max(0.0, Double(webView.scrollView.contentSize.width) - width)
            if maxOffsetX > 2.0 && abs(Double(webView.scrollView.contentOffset.x) - maxOffsetX) > 1.0 {
                webView.scrollView.setContentOffset(CGPoint(x: CGFloat(maxOffsetX), y: 0), animated: false)
            }
        } else if preferences.layoutMode == .paged && isRTL && !isUserInteractingWithPages {
            let targetOffset = pageContentOffset(forPage: currentPageInChapter)
            if abs(Double(webView.scrollView.contentOffset.x - targetOffset.x)) > 1.0 {
                webView.scrollView.setContentOffset(targetOffset, animated: false)
            }
        }
        if shouldNotifyHighlightCleared {
            onSearchHighlightCleared?()
        }
        showReadyChapter(expectedGeneration: expectedGeneration)
    }

    private func showReadyChapter(expectedGeneration: UInt64) {
        let isRevealed = transitionSnapshotView == nil && hasReportedFirstContentReady
        revealChapterAfterWebKitPaint(expectedGeneration: expectedGeneration)
        if isRevealed {
            flushPendingScrubIfNeeded()
            scheduleAdjacentChapterPreloads()
        }
    }

    private func revealChapterAfterWebKitPaint(expectedGeneration: UInt64) {
        guard transitionSnapshotView != nil || !hasReportedFirstContentReady else {
            uncoverOncePainted()
            return
        }
        afterWebKitPaintCommit { [weak self] in
            guard let self, self.chapterLoadGeneration == expectedGeneration else { return }
            if self.preferences.layoutMode == .paged && self.isRTL && !self.isUserInteractingWithPages {
                let targetOffset = self.pageContentOffset(forPage: self.currentPageInChapter)
                if abs(Double(self.webView.scrollView.contentOffset.x - targetOffset.x)) > 1.0 {
                    self.webView.scrollView.setContentOffset(targetOffset, animated: false)
                }
            }
            let hadSnapshot = self.transitionSnapshotView != nil
            self.completeChapterTransition()
            if !hadSnapshot {
                self.flushPendingScrubIfNeeded()
                self.scheduleAdjacentChapterPreloads()
            }
            self.notifyFirstContentReadyOnce()
            self.uncoverOncePainted()
        }
    }

    private func notifyFirstContentReadyOnce() {
        guard !hasReportedFirstContentReady else { return }
        hasReportedFirstContentReady = true
        onFirstContentReady?()
    }

    @objc private func handleNativePageTap(_ gesture: BookPageTapGestureRecognizer) {
        guard gesture.state == .recognized else { return }
        let viewWidth = view.bounds.width
        guard viewWidth > 0 else { return }

        // Measure tap location in stationary `view` coordinates before settling any active
        // slide transform so follow-up taps mid-transition never drift or misclassify zones.
        let viewPoint = gesture.recognizedLocation(in: view)
        let anchor = normalizedAnchor(forPointInView: viewPoint)
        let xFraction = Double(min(max(viewPoint.x / viewWidth, 0), 1))
        let action = BookTapZoneCalculator.action(forXFraction: xFraction, isRTL: isRTL)
        if action != .toggleHUD {
            tapGesturePolicy.recordPageTurnTap(at: gesture.lastTouchTimestamp)
        }

        settleActiveBoundaryAnimationImmediately()
        let webPoint = view.convert(viewPoint, to: webView)
        let began = touchDownRecorder.tapBegan

        let expectedLoadGeneration = chapterLoadGeneration
        let clientX = Double(webPoint.x)
        let clientY = Double(webPoint.y)
        let js = "window.__taiyakuReader ? window.__taiyakuReader.handleTapAt(\(clientX), \(clientY)) : { kind: 'page' }"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self, self.chapterLoadGeneration == expectedLoadGeneration else { return }
            let payload = result as? [String: Any]
            let kind = (payload?["kind"] as? String) ?? "page"
            switch kind {
            case "selection":
                return
            case "link":
                if let href = payload?["href"] as? String,
                   let url = URL(string: href, relativeTo: self.webView.url)?.absoluteURL
                {
                    self.beginTurn(at: began)
                    _ = self.activateLinkURL(url)
                }
                return
            default:
                guard self.activeSwipeDrag == nil && !self.webView.scrollView.isDragging else { return }
                if action != .toggleHUD {
                    self.beginTurn(at: began)
                }
                self.performTapAction(action, anchor: anchor)
            }
        }
    }

    private func activateLinkURL(_ url: URL) -> Bool {
        if url.scheme == EPUBURLSchemeHandler.scheme {
            let targetPath = EPUBURLSchemeHandler.archivePath(from: url)
            let fragment = url.fragment?.removingPercentEncoding
            if let targetSpine = archive.spineIndex(forPath: targetPath) {
                if targetSpine == currentChapterIndex {
                    if let fragment {
                        clearSearchHighlight()
                        pushCurrentLocationToBackStack()
                        scrollToFragment(fragment)
                        emitSnapshot()
                    }
                } else {
                    clearSearchHighlight()
                    loadChapter(
                        index: targetSpine,
                        targetProgress: 0.0,
                        fragment: fragment,
                        transition: .none,
                        recordBackStack: true
                    )
                }
            }
            return true
        }

        if url.scheme == "http" || url.scheme == "https" || url.scheme == "mailto" {
            UIApplication.shared.open(url)
            return true
        }

        return false
    }

    private func performTapAction(_ action: BookTapZoneAction, anchor: VolumeBoundaryAnchor? = nil) {
        switch action {
        case .previousPage:
            turnToPreviousPage(anchor: anchor, interaction: .tap)
        case .nextPage:
            turnToNextPage(anchor: anchor, interaction: .tap)
        case .toggleHUD:
            onToggleHUD?()
        }
    }

    private func recordDragTouchLocation(from pan: UIPanGestureRecognizer) {
        guard pan.numberOfTouches > 0 else { return }
        lastDragTouchPointInView = pan.location(in: view)
    }

    private func recordDragTouchLocation(from scrollView: UIScrollView) {
        recordDragTouchLocation(from: scrollView.panGestureRecognizer)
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

    private func dragReleaseAnchor(from pan: UIPanGestureRecognizer) -> VolumeBoundaryAnchor? {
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

    private func dragReleaseAnchor(from scrollView: UIScrollView) -> VolumeBoundaryAnchor? {
        dragReleaseAnchor(from: scrollView.panGestureRecognizer)
    }

    private func applyPageCount(from dict: [String: Any]?) {
        guard let dict else { return }
        if let pages = dict["pageCount"] as? Int {
            currentPagesInChapter = max(1, pages)
        } else if let pagesDouble = dict["pageCount"] as? Double, pagesDouble.isFinite {
            let clampedPages = min(max(pagesDouble, 1.0), 1_000_000.0)
            currentPagesInChapter = max(1, Int(clampedPages.rounded()))
        }
        if let maxScroll = (dict["maxScroll"] as? Double) ?? (dict["maxScroll"] as? NSNumber)?.doubleValue,
           maxScroll.isFinite
        {
            currentScrollMaxOffset = max(0.0, maxScroll)
        }
        if let rtl = dict["isRTL"] as? Bool {
            isDocumentRTL = rtl && !isVerticalMode
        }
    }

    private func applyMetricsDictionary(
        _ dict: [String: Any]?,
        emitProgress: Bool,
        shouldEmitSnapshot: Bool = true
    ) {
        guard let dict else {
            if shouldEmitSnapshot {
                emitSnapshot()
            }
            return
        }
        applyPageCount(from: dict)
        if let page = dict["currentPage"] as? Int {
            currentPageInChapter = min(max(0, page), currentPagesInChapter - 1)
        } else if let pageDouble = dict["currentPage"] as? Double, pageDouble.isFinite {
            let clampedPage = min(max(pageDouble, 0.0), Double(currentPagesInChapter - 1))
            currentPageInChapter = min(max(0, Int(clampedPage.rounded())), currentPagesInChapter - 1)
        }
        if let progress = dict["progress"] as? Double {
            currentChapterProgress = Self.finiteClamp(progress, min: 0.0, max: 1.0, fallback: currentChapterProgress)
        }
        if shouldEmitSnapshot {
            emitSnapshot()
        }
        if emitProgress {
            emitProgressUpdate()
        }
    }

    private func syncMetricsFromScrollOffset() {
        rememberedPlaceGeneration = nil
        returnedPlace = nil
        unfinishedStep = nil
        guard isChapterReady else { return }
        if preferences.layoutMode == .paged {
            let width = max(1.0, Double(webView.bounds.width))
            let effectiveContentWidth = max(
                Double(webView.scrollView.contentSize.width),
                Double(max(1, currentPagesInChapter)) * width
            )
            currentPageInChapter = BookChapterBoundaryDetector.pageIndex(
                forOffsetX: Double(webView.scrollView.contentOffset.x),
                viewportWidth: width,
                contentWidth: effectiveContentWidth,
                pageCount: currentPagesInChapter,
                isRTL: isRTL
            )
            updateProgressFromCurrentPage()
        } else if isVerticalMode {
            let rawMaxX = Double(webView.scrollView.contentSize.width - webView.bounds.width)
            let maxX = rawMaxX.isFinite ? max(0.0, rawMaxX) : 0.0
            currentScrollMaxOffset = maxX
            let rawCurX = Double(webView.scrollView.contentOffset.x)
            let curX = rawCurX.isFinite ? min(max(0.0, rawCurX), maxX) : maxX
            let ratio = maxX > 0 ? (maxX - curX) / maxX : 0.0
            currentChapterProgress = Self.finiteClamp(ratio, min: 0.0, max: 1.0, fallback: 0.0)
            emitSnapshot()
            emitProgressUpdate()
        } else {
            let rawMaxY = Double(webView.scrollView.contentSize.height - webView.bounds.height)
            let maxY = rawMaxY.isFinite ? max(0.0, rawMaxY) : 0.0
            currentScrollMaxOffset = maxY
            let rawCurY = Double(webView.scrollView.contentOffset.y)
            let curY = rawCurY.isFinite ? max(0.0, rawCurY) : 0.0
            let ratio = maxY > 0 ? curY / maxY : 0.0
            currentChapterProgress = Self.finiteClamp(ratio, min: 0.0, max: 1.0, fallback: 0.0)
            emitSnapshot()
            emitProgressUpdate()
        }
    }

    private func updateProgressFromCurrentPage(emitProgress: Bool = true) {
        if currentPagesInChapter > 1 {
            currentChapterProgress = Double(currentPageInChapter) / Double(currentPagesInChapter - 1)
        } else {
            currentChapterProgress = 0.0
        }
        emitSnapshot()
        if emitProgress {
            emitProgressUpdate()
        }
    }

    private var currentLocation: BookLocator {
        BookLocator(
            chapterIndex: currentChapterIndex,
            chapterProgress: currentChapterProgress,
            bookProgress: archive.bookProgress(
                chapterIndex: currentChapterIndex,
                chapterProgress: currentChapterProgress
            )
        )
    }

    private func pushCurrentLocationToBackStack() {
        savedPlaces.push(SavedPlace(location: currentLocation, known: nil))
    }

    private var knownOfReturn: KnownPlace? {
        returnedPlace.flatMap { $0.generation == liveStyleGeneration ? $0.known : nil }
    }

    /// The place on screen, before a search result leads away from there, with what the bridge knows of it.
    private func placeLeftForSearch() -> SavedPlace {
        guard isChapterReady, rememberedPlaceGeneration == liveStyleGeneration else {
            // The bridge hears of a return only when the page is laid out anew.
            return SavedPlace(location: currentLocation, known: knownOfReturn)
        }
        let known = KnownPlace()
        webView.evaluateJavaScript("window.__taiyakuReader && window.__taiyakuReader.rememberedPlace()") { result, _ in
            known.script = result as? String
        }
        return SavedPlace(location: currentLocation, known: known)
    }

    private func emitSnapshot() {
        emit(currentSnapshot)
    }

    /// Tells at once which places are saved, and leaves the page as it was told last. While a chapter loads,
    /// `currentSnapshot` is of a chapter that is not on the screen, and has no pages.
    private func emitSavedPlaces() {
        guard var snapshot = toldSnapshot else { return }
        let current = currentSnapshot
        (snapshot.canGoBack, snapshot.canReturnToSearchStart) = (current.canGoBack, current.canReturnToSearchStart)
        if snapshot != toldSnapshot { emit(snapshot) }
    }

    private func emit(_ snapshot: BookReaderSnapshot) {
        toldSnapshot = snapshot
        onStateChange?(snapshot)
    }

    private func emitProgressUpdate() {
        let rawBookProgress = archive.bookProgress(
            chapterIndex: currentChapterIndex,
            chapterProgress: currentChapterProgress
        )
        let bookProgress = Self.finiteClamp(rawBookProgress, min: 0.0, max: 1.0, fallback: 0.0)
        let isAtFinalPage = BookChapterBoundaryDetector.isAtBookEnd(
            chapterIndex: currentChapterIndex,
            chapterCount: archive.spine.count,
            layoutMode: preferences.layoutMode,
            pageInChapter: currentPageInChapter,
            pagesInChapter: currentPagesInChapter,
            chapterProgress: currentChapterProgress,
            scrollMaxOffset: currentScrollMaxOffset
        )

        let totalUnits = activeEditionTotalBlocks > 0 ? activeEditionTotalBlocks : 1000
        let mappedIndex: Int
        if isAtFinalPage {
            mappedIndex = max(0, totalUnits - 1)
        } else {
            let scaled = (bookProgress * Double(max(1, totalUnits - 1))).rounded()
            let safeScaled = scaled.isFinite ? scaled : 0.0
            mappedIndex = min(max(0, Int(safeScaled)), max(0, totalUnits - 1))
        }

        let locator = BookLocator(
            chapterIndex: currentChapterIndex,
            chapterProgress: currentChapterProgress,
            bookProgress: isAtFinalPage ? 1.0 : bookProgress
        )

        let progress = ReadingProgress(
            volumeID: volume.id,
            editionKey: activeEditionKey,
            pageIndex: mappedIndex,
            totalPages: totalUnits,
            isCompleted: isAtFinalPage,
            updatedAt: Date(),
            bookLocator: locator
        )

        guard progressReportGate.shouldEmit(
            editionKey: progress.editionKey,
            chapterIndex: locator.chapterIndex,
            chapterProgress: locator.chapterProgress,
            isCompleted: progress.isCompleted,
            layoutMode: preferences.layoutMode,
            pageInChapter: currentPageInChapter
        ) else {
            return
        }
        onProgressChange?(progress, turnClock.began)
    }

    private func jsStringLiteral(_ raw: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [raw]),
           let arrayString = String(data: data, encoding: .utf8),
           arrayString.count >= 2
        {
            // Strip leading "[" and trailing "]" to yield a valid JSON-escaped JS string literal.
            return String(arrayString.dropFirst().dropLast())
        }
        return "\"\""
    }

    private static func finiteClamp(_ value: Double, min lo: Double, max hi: Double, fallback: Double) -> Double {
        value.isFinite ? min(max(value, lo), hi) : fallback
    }

    private func handleNavigationFailure(_ error: Error, of navigation: WKNavigation?) {
        if isCancellationError(error) || (webView as? BookWebView)?.isLastLoad(navigation) != true {
            return
        }
        recoverFromFailedOrUnbridgedLoad(notice: "Unable to load chapter")
    }

    private func recoverFromFailedOrUnbridgedLoad(notice: String?) {
        searchHighlightGeneration &+= 1
        pendingTargetFragment = nil
        pendingTargetProgress = nil
        pendingSearchHighlight = nil
        inFlightReadyTarget = nil
        activeSearchHighlight = nil
        resetScrubCoordinator()
        pendingTransitionDirection = .none
        suppressProgressEmit = false
        isChapterReady = true
        removeTransitionSnapshot()
        if hasLoadedInitialChapter, webView != nil {
            let js = "window.__taiyakuReader && window.__taiyakuReader.clearSearchHighlight()"
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
        emitSnapshot()
        onSearchHighlightCleared?()
        if let notice {
            onNotice?(notice)
        }
        notifyFirstContentReadyOnce()
        uncoverOncePainted()
    }

    private func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return true
        }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
            return true
        }
        return false
    }

    // MARK: - Adjacent Chapter Preloading & Seamless Boundary Transitions

    private func readyPreloadedSlot(for direction: BookBoundarySwipeDirection) -> PreloadedChapterSlot? {
        let candidate = (direction == .next) ? nextChapterSlot : previousChapterSlot
        guard let slot = candidate,
              slot.isReady,
              BookThemeCSSGenerator.hasMatchingLayoutPreferences(slot.preferences, preferences),
              slot.isVertical == isVerticalMode,
              slot.chapterIndex == currentChapterIndex + (direction == .next ? 1 : -1)
        else {
            return nil
        }
        let metrics = currentViewportMetrics()
        guard abs(slot.metrics.width - metrics.width) <= 1.0,
              abs(slot.metrics.height - metrics.height) <= 1.0,
              abs(slot.metrics.topInset - metrics.topInset) <= 1.0,
              abs(slot.metrics.bottomInset - metrics.bottomInset) <= 1.0
        else {
            return nil
        }
        return slot
    }

    private var isUserInteractingWithPages: Bool {
        activeSwipeDrag != nil
            || activeSwipeSpring != nil
            || webView.scrollView.isTracking
            || webView.scrollView.isDragging
            || webView.scrollView.isDecelerating
    }

    private func scheduleAdjacentChapterPreloads(delayMilliseconds: Int = 120) {
        preloadScheduleTask?.cancel()
        preloadScheduleTask = nil
        guard hasLoadedInitialChapter,
              isChapterReady,
              preferences.layoutMode == .paged,
              !scrubCoordinator.hasPendingTarget,
              activeSwipeDrag == nil
        else {
            return
        }
        if case .chapterBoundaryCancel = activeSwipeSpring?.kind {
            return
        }
        let delay = max(0, delayMilliseconds)
        preloadScheduleTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(delay))
            }
            guard let self, !Task.isCancelled else { return }
            self.preloadAdjacentChaptersNow()
        }
    }

    private func preloadAdjacentChaptersNow() {
        guard hasLoadedInitialChapter,
              isChapterReady,
              preferences.layoutMode == .paged,
              !scrubCoordinator.hasPendingTarget,
              activeSwipeDrag == nil,
              view.bounds.width > 10,
              view.bounds.height > 10
        else {
            return
        }
        if case .chapterBoundaryCancel = activeSwipeSpring?.kind {
            return
        }

        let metrics = currentViewportMetrics()
        schemeHandler.update(preferences: preferences, metrics: metrics, isVertical: isVerticalMode)
        let pendingReuse = activeSwipeSpring?.pendingReuseDirection ?? activeFadeTransition?.pendingReuseDirection

        let nextIndex = currentChapterIndex + 1
        if archive.spine.indices.contains(nextIndex) {
            if pendingReuse != .next && !slotMatches(nextChapterSlot, chapterIndex: nextIndex, metrics: metrics) {
                disposePreloadedSlot(&nextChapterSlot)
                nextChapterSlot = startPreloadingChapter(index: nextIndex, direction: .next, metrics: metrics)
            }
        } else {
            disposePreloadedSlot(&nextChapterSlot)
        }

        let prevIndex = currentChapterIndex - 1
        if archive.spine.indices.contains(prevIndex) {
            if pendingReuse != .previous && !slotMatches(previousChapterSlot, chapterIndex: prevIndex, metrics: metrics) {
                disposePreloadedSlot(&previousChapterSlot)
                previousChapterSlot = startPreloadingChapter(index: prevIndex, direction: .previous, metrics: metrics)
            }
        } else {
            disposePreloadedSlot(&previousChapterSlot)
        }
    }

    private func slotMatches(
        _ slot: PreloadedChapterSlot?,
        chapterIndex: Int,
        metrics: BookViewportMetrics
    ) -> Bool {
        guard let slot else { return false }
        return slot.chapterIndex == chapterIndex
            && BookThemeCSSGenerator.hasMatchingLayoutPreferences(slot.preferences, preferences)
            && slot.isVertical == isVerticalMode
            && abs(slot.metrics.width - metrics.width) <= 1.0
            && abs(slot.metrics.height - metrics.height) <= 1.0
            && abs(slot.metrics.topInset - metrics.topInset) <= 1.0
            && abs(slot.metrics.bottomInset - metrics.bottomInset) <= 1.0
    }

    private func startPreloadingChapter(
        index: Int,
        direction: BookBoundarySwipeDirection,
        metrics: BookViewportMetrics
    ) -> PreloadedChapterSlot {
        preloadGeneration &+= 1
        let gen = preloadGeneration
        let slotWebView = makeConfiguredWebView(interactive: false)
        alignToPage(slotWebView)
        slotWebView.transform = .identity
        view.insertSubview(slotWebView, belowSubview: backdropView)

        let slot = PreloadedChapterSlot(
            direction: direction,
            chapterIndex: index,
            webView: slotWebView,
            generation: gen,
            isReady: false,
            pageInChapter: 0,
            pagesInChapter: 1,
            chapterProgress: direction == .previous ? 1.0 : 0.0,
            metrics: metrics,
            preferences: preferences,
            isVertical: isVerticalMode
        )

        let spineItem = archive.spine[index]
        let chapterURL = EPUBURLSchemeHandler.spineURL(for: spineItem, host: schemeHandler.archiveHost)
        slotWebView.load(URLRequest(url: chapterURL))
        return slot
    }

    private func handlePreloadedChapterReady(_ slot: PreloadedChapterSlot, metricsDict: [String: Any]) {
        let isStillTracked = (slot === nextChapterSlot) || (slot === previousChapterSlot)
        guard isStillTracked else { return }

        if let pages = metricsDict["pageCount"] as? Int {
            slot.pagesInChapter = max(1, pages)
        } else if let pagesDouble = metricsDict["pageCount"] as? Double, pagesDouble.isFinite {
            slot.pagesInChapter = max(1, Int(min(max(pagesDouble, 1.0), 1_000_000.0).rounded()))
        }
        if let rtl = metricsDict["isRTL"] as? Bool {
            slot.isDocumentRTL = rtl && !slot.isVertical
        }

        let targetProgress = (slot.direction == .previous) ? 1.0 : 0.0
        if targetProgress <= 0.0001 && !slot.isRTL {
            slot.pageInChapter = 0
            slot.chapterProgress = 0.0
            slot.webView.scrollView.setContentOffset(.zero, animated: false)
            finalizePreloadedSlotPaint(slot)
            return
        }

        let js = "window.__taiyakuReader && window.__taiyakuReader.scrollToProgress(\(targetProgress))"
        slot.webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self else { return }
            guard (slot === self.nextChapterSlot) || (slot === self.previousChapterSlot) else { return }
            if let dict = result as? [String: Any] {
                if let pages = dict["pageCount"] as? Int {
                    slot.pagesInChapter = max(1, pages)
                } else if let pagesDouble = dict["pageCount"] as? Double, pagesDouble.isFinite {
                    slot.pagesInChapter = max(1, Int(min(max(pagesDouble, 1.0), 1_000_000.0).rounded()))
                }
                if let page = dict["currentPage"] as? Int {
                    slot.pageInChapter = min(max(0, page), slot.pagesInChapter - 1)
                } else if let pageDouble = dict["currentPage"] as? Double, pageDouble.isFinite {
                    slot.pageInChapter = min(max(0, Int(pageDouble.rounded())), slot.pagesInChapter - 1)
                } else {
                    slot.pageInChapter = (slot.direction == .previous) ? max(0, slot.pagesInChapter - 1) : 0
                }
                if let prog = dict["progress"] as? Double {
                    slot.chapterProgress = Self.finiteClamp(prog, min: 0.0, max: 1.0, fallback: targetProgress)
                } else {
                    slot.chapterProgress = slot.pagesInChapter > 1
                        ? Double(slot.pageInChapter) / Double(slot.pagesInChapter - 1)
                        : 0.0
                }
            } else {
                slot.pageInChapter = (slot.direction == .previous) ? max(0, slot.pagesInChapter - 1) : 0
                slot.chapterProgress = slot.pagesInChapter > 1
                    ? Double(slot.pageInChapter) / Double(slot.pagesInChapter - 1)
                    : 0.0
            }

            let targetOffset = self.restingOffset(of: slot)
            slot.webView.scrollView.setContentOffset(targetOffset, animated: false)
            self.finalizePreloadedSlotPaint(slot)
        }
    }

    private func finalizePreloadedSlotPaint(_ slot: PreloadedChapterSlot, allowOffsetRetry: Bool = true) {
        let expectedGen = slot.generation
        afterWebKitPaintCommit(on: slot.webView, timeoutMilliseconds: 800) { [weak self] in
            guard let self else { return }
            guard slot.generation == expectedGen,
                  (slot === self.nextChapterSlot) || (slot === self.previousChapterSlot)
            else {
                return
            }
            let targetOffset = self.restingOffset(of: slot)
            if allowOffsetRetry,
               abs(slot.webView.scrollView.contentOffset.x - targetOffset.x) > 2.0
            {
                slot.webView.scrollView.setContentOffset(targetOffset, animated: false)
                self.finalizePreloadedSlotPaint(slot, allowOffsetRetry: false)
                return
            }
            slot.isReady = true
        }
    }

    private func pageContentOffset(
        forPage page: Int,
        on targetWebView: WKWebView,
        pagesInChapter: Int,
        isRTL: Bool
    ) -> CGPoint {
        let width = max(1.0, Double(targetWebView.bounds.width))
        let contentWidth = actualScrollableContentWidth(
            for: targetWebView.scrollView,
            viewportWidth: width,
            pagesInChapter: pagesInChapter
        )
        let targetX = BookChapterBoundaryDetector.contentOffsetX(
            forPage: page,
            viewportWidth: width,
            contentWidth: contentWidth,
            pageCount: pagesInChapter,
            isRTL: isRTL
        )
        return CGPoint(x: CGFloat(targetX), y: 0)
    }

    /// Where a chapter loaded ahead waits for the turn to it.
    private func restingOffset(of slot: PreloadedChapterSlot) -> CGPoint {
        pageContentOffset(
            forPage: slot.pageInChapter,
            on: slot.webView,
            pagesInChapter: slot.pagesInChapter,
            isRTL: slot.isRTL
        )
    }

    private func disposePreloadedSlot(_ slot: inout PreloadedChapterSlot?) {
        guard let existing = slot else { return }
        slot = nil
        disposeWebView(existing.webView)
    }

    private func disposeWebView(_ targetWebView: WKWebView) {
        targetWebView.scrollView.delegate = nil
        targetWebView.navigationDelegate = nil
        (targetWebView as? BookWebView)?.removeBridge()
        targetWebView.stopLoading()
        targetWebView.removeFromSuperview()
    }

    private func actualScrollableContentWidth(
        for scrollView: UIScrollView,
        viewportWidth width: Double,
        pagesInChapter: Int? = nil
    ) -> Double {
        let resolvedPages = max(1, pagesInChapter ?? currentPagesInChapter)
        let reported = Double(scrollView.contentSize.width)
        if reported.isFinite && reported >= width - 1.0 {
            if resolvedPages > 1 && reported <= width + 2.0 {
                return Double(resolvedPages) * width
            }
            return max(width, reported)
        }
        return Double(resolvedPages) * width
    }

    private func alignToPage(_ targetView: UIView) {
        // The page is narrower or wider than the view while a docked panel moves.
        // Always update bounds + center rather than frame so active CGAffineTransforms
        // are never corrupted by UIKit's inverse-transform frame math.
        let frame = panelMovement.pageFrame(in: view)
        targetView.bounds = CGRect(origin: .zero, size: frame.size)
        targetView.center = CGPoint(x: frame.midX, y: frame.midY)
    }

    private func invalidateSwipeDisplayLink() {
        swipeDisplayLink?.invalidate()
        swipeDisplayLink = nil
    }

    private func startUnifiedSwipeSpring(
        kind: UnifiedSwipeSpringAnimation.Kind,
        spring: BookSwipeSpringState,
        followsSwipe: Bool
    ) {
        settleActiveBoundaryAnimationImmediately()
        let animation = UnifiedSwipeSpringAnimation(
            kind: kind,
            spring: spring,
            followsSwipe: followsSwipe,
            startTimestamp: CACurrentMediaTime()
        )
        activeSwipeSpring = animation
        applyUnifiedSwipeSpringValue(spring.startValue, for: animation)

        let eval0 = spring.evaluate(at: 0.0)
        if eval0.isSettled {
            finalizeUnifiedSwipeSpring(animation)
            return
        }

        invalidateSwipeDisplayLink()
        let link = CADisplayLink(
            target: WeakDisplayLinkProxy(target: self),
            selector: #selector(WeakDisplayLinkProxy.handleDisplayLink(_:))
        )
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        swipeDisplayLink = link
    }

    private func stepUnifiedSwipeSpring(_ link: CADisplayLink) {
        guard let animation = activeSwipeSpring, !animation.isCompleted else {
            invalidateSwipeDisplayLink()
            return
        }
        let elapsed = max(0.0, CACurrentMediaTime() - animation.startTimestamp)
        let sample = animation.spring.evaluate(at: elapsed)
        applyUnifiedSwipeSpringValue(sample.value, for: animation)
        if sample.isSettled {
            finalizeUnifiedSwipeSpring(animation)
        }
    }

    private func applyUnifiedSwipeSpringValue(_ shiftX: Double, for animation: UnifiedSwipeSpringAnimation) {
        switch animation.kind {
        case let .inChapter(_, startOffsetX, minOffsetX, maxOffsetX):
            let offsetX = min(max(startOffsetX - shiftX, minOffsetX), maxOffsetX)
            webView.transform = .identity
            webView.scrollView.contentOffset = CGPoint(x: CGFloat(offsetX), y: 0)
        case let .chapterBoundaryCommit(outgoingWebView, _, _, _, _, _, _, direction, transitionIsRTL, width):
            let sign = BookBoundarySwipeMath.screenMotionSign(direction: direction, isRTL: transitionIsRTL)
            outgoingWebView.transform = CGAffineTransform(translationX: CGFloat(shiftX), y: 0)
            webView.transform = CGAffineTransform(translationX: CGFloat(shiftX - sign * width), y: 0)
        case let .chapterBoundaryCancel(slot, direction, width):
            let sign = BookBoundarySwipeMath.screenMotionSign(direction: direction, isRTL: isRTL)
            webView.transform = CGAffineTransform(translationX: CGFloat(shiftX), y: 0)
            slot.webView.transform = CGAffineTransform(translationX: CGFloat(shiftX - sign * width), y: 0)
        case .edgeBounceReset:
            webView.transform = CGAffineTransform(translationX: CGFloat(shiftX), y: 0)
        }
    }

    private func cancelActiveBoundarySwipeImmediately() {
        guard let drag = activeSwipeDrag else { return }
        activeSwipeDrag = nil
        webView?.transform = .identity
        if case let .chapterBoundary(_, slot) = drag.mode {
            slot.webView.transform = .identity
            if slot.webView.superview === view {
                view.insertSubview(slot.webView, belowSubview: backdropView)
            }
        }
        if webView != nil {
            webView.scrollView.contentOffset = CGPoint(x: CGFloat(drag.startOffsetX), y: 0)
        }
    }

    private func settleActiveBoundaryAnimationImmediately(allowReuseOutgoing: Bool = true) {
        finishActiveFallbackTransitionImmediately()
        if let springAnimation = activeSwipeSpring {
            invalidateSwipeDisplayLink()
            applyUnifiedSwipeSpringValue(springAnimation.spring.targetValue, for: springAnimation)
            finalizeUnifiedSwipeSpring(springAnimation, allowReuseOutgoing: allowReuseOutgoing)
        }
        if let fade = activeFadeTransition {
            fade.animator.stopAnimation(true)
            finalizeFadeTransition(fade, allowReuseOutgoing: allowReuseOutgoing)
        }
    }

    private func finalizeUnifiedSwipeSpring(
        _ animation: UnifiedSwipeSpringAnimation,
        allowReuseOutgoing: Bool = true
    ) {
        guard !animation.isCompleted else { return }
        animation.isCompleted = true
        if activeSwipeSpring === animation {
            activeSwipeSpring = nil
            invalidateSwipeDisplayLink()
        }

        switch animation.kind {
        case let .inChapter(targetPage, _, _, _):
            webView?.transform = .identity
            if webView != nil {
                let exactOffset = pageContentOffset(forPage: targetPage)
                webView.scrollView.contentOffset = exactOffset
            }
            flushPostDragVerticalSyncIfNeeded()
        case let .chapterBoundaryCommit(
            outgoingWebView,
            outgoingChapterIndex,
            outgoingPage,
            outgoingPages,
            outgoingProgress,
            outgoingHadSearchHighlight,
            outgoingIsDocumentRTL,
            direction,
            _,
            _
        ):
            webView?.transform = .identity
            webView?.alpha = 1
            if let activeWebView = webView {
                alignToPage(activeWebView)
            }
            retireOutgoingWebView(
                outgoingWebView,
                chapterIndex: outgoingChapterIndex,
                page: outgoingPage,
                pages: outgoingPages,
                progress: outgoingProgress,
                hadSearchHighlight: outgoingHadSearchHighlight,
                outgoingIsDocumentRTL: outgoingIsDocumentRTL,
                direction: direction,
                allowReuse: allowReuseOutgoing
            )
            if allowReuseOutgoing {
                scheduleAdjacentChapterPreloads(delayMilliseconds: 60)
            }
            flushPostDragVerticalSyncIfNeeded()
        case let .chapterBoundaryCancel(slot, _, _):
            webView?.transform = .identity
            slot.webView.transform = .identity
            if slot.webView.superview === view {
                view.insertSubview(slot.webView, belowSubview: backdropView)
            }
            flushPostDragVerticalSyncIfNeeded()
        case .edgeBounceReset:
            webView?.transform = .identity
            flushPostDragVerticalSyncIfNeeded()
        }
    }

    private func finalizeFadeTransition(
        _ fade: ActiveFadeTransition,
        allowReuseOutgoing: Bool = true
    ) {
        guard !fade.isCompleted else { return }
        fade.isCompleted = true
        if activeFadeTransition === fade {
            activeFadeTransition = nil
        }
        webView?.transform = .identity
        webView?.alpha = 1
        if let activeWebView = webView {
            alignToPage(activeWebView)
        }
        retireOutgoingWebView(
            fade.outgoingWebView,
            chapterIndex: fade.outgoingChapterIndex,
            page: fade.outgoingPage,
            pages: fade.outgoingPages,
            progress: fade.outgoingProgress,
            hadSearchHighlight: fade.outgoingHadSearchHighlight,
            outgoingIsDocumentRTL: fade.outgoingIsDocumentRTL,
            direction: fade.direction,
            allowReuse: allowReuseOutgoing
        )
        if allowReuseOutgoing {
            scheduleAdjacentChapterPreloads(delayMilliseconds: 60)
        }
    }

    private func invalidatePreloadedChapters() {
        preloadScheduleTask?.cancel()
        preloadScheduleTask = nil
        preloadGeneration &+= 1
        settleActiveBoundaryAnimationImmediately(allowReuseOutgoing: false)
        cancelActiveBoundarySwipeImmediately()
        disposePreloadedSlot(&nextChapterSlot)
        disposePreloadedSlot(&previousChapterSlot)
    }

    private func promotePreloadedSlotWithTransition(
        _ slot: PreloadedChapterSlot,
        direction: BookBoundarySwipeDirection,
        hadSearchHighlight: Bool
    ) {
        settleActiveBoundaryAnimationImmediately()
        resetScrubCoordinator()
        liveStyleGeneration &+= 1
        removeTransitionSnapshot()

        let oldWebView = webView!
        let oldState = (
            chapterIndex: currentChapterIndex,
            page: currentPageInChapter,
            pages: currentPagesInChapter,
            progress: currentChapterProgress,
            hadSearchHighlight: hadSearchHighlight,
            isDocumentRTL: isDocumentRTL,
            isRTL: isRTL
        )
        oldWebView.scrollView.setContentOffset(oldWebView.scrollView.contentOffset, animated: false)
        oldWebView.scrollView.delegate = nil
        oldWebView.isUserInteractionEnabled = false

        let neighborWebView = slot.webView
        neighborWebView.transform = .identity
        alignToPage(neighborWebView)
        neighborWebView.alpha = 1

        switch pageTransition {
        case .instant:
            view.insertSubview(neighborWebView, aboveSubview: oldWebView)
            promoteSlotImmediately(slot, direction: direction)
            retireOutgoingWebView(
                oldWebView,
                chapterIndex: oldState.chapterIndex,
                page: oldState.page,
                pages: oldState.pages,
                progress: oldState.progress,
                hadSearchHighlight: oldState.hadSearchHighlight,
                outgoingIsDocumentRTL: oldState.isDocumentRTL,
                direction: direction,
                allowReuse: true
            )
            scheduleAdjacentChapterPreloads(delayMilliseconds: 30)
        case .fade:
            neighborWebView.alpha = 0
            view.insertSubview(neighborWebView, aboveSubview: oldWebView)
            promoteSlotImmediately(slot, direction: direction)

            let animator = UIViewPropertyAnimator(duration: 0.18, curve: .easeOut) {
                neighborWebView.alpha = 1
            }
            animator.isUserInteractionEnabled = true
            let fade = ActiveFadeTransition(
                outgoingWebView: oldWebView,
                outgoingChapterIndex: oldState.chapterIndex,
                outgoingPage: oldState.page,
                outgoingPages: oldState.pages,
                outgoingProgress: oldState.progress,
                outgoingHadSearchHighlight: oldState.hadSearchHighlight,
                outgoingIsDocumentRTL: oldState.isDocumentRTL,
                direction: direction,
                animator: animator
            )
            activeFadeTransition = fade
            animator.addCompletion { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.finalizeFadeTransition(fade)
                }
            }
            scheduleAdjacentChapterPreloads(delayMilliseconds: 30)
            animator.startAnimation()
        case .slide:
            let width = max(1.0, Double(view.bounds.width))
            let sign = BookBoundarySwipeMath.screenMotionSign(direction: direction, isRTL: oldState.isRTL)
            neighborWebView.transform = CGAffineTransform(translationX: CGFloat(-sign * width), y: 0)
            view.insertSubview(neighborWebView, aboveSubview: oldWebView)
            promoteSlotImmediately(slot, direction: direction)

            let spring = BookSwipeSpringState(
                startValue: 0.0,
                targetValue: sign * width,
                initialVelocity: 0.0
            )
            scheduleAdjacentChapterPreloads(delayMilliseconds: 30)
            startUnifiedSwipeSpring(
                kind: .chapterBoundaryCommit(
                    outgoingWebView: oldWebView,
                    outgoingChapterIndex: oldState.chapterIndex,
                    outgoingPage: oldState.page,
                    outgoingPages: oldState.pages,
                    outgoingProgress: oldState.progress,
                    outgoingHadSearchHighlight: oldState.hadSearchHighlight,
                    outgoingIsDocumentRTL: oldState.isDocumentRTL,
                    direction: direction,
                    transitionIsRTL: oldState.isRTL,
                    viewportWidth: width
                ),
                spring: spring,
                followsSwipe: false
            )
        }
    }

    // MARK: - Unified Paged Swipe Gesture (Intra-Chapter + Chapter Boundaries)

    @objc private func handlePagedSwipePan(_ pan: UIPanGestureRecognizer) {
        guard preferences.layoutMode == .paged, isChapterReady, webView != nil else {
            cancelActiveBoundarySwipeImmediately()
            return
        }

        switch pan.state {
        case .began:
            settleActiveBoundaryAnimationImmediately()
            cancelActiveBoundarySwipeImmediately()
            beginTurn(at: touchDownRecorder.dragBegan(pan))
            resetScrubCoordinator()
            tapGesturePolicy.recordDragOrReset()
            liveStyleGeneration &+= 1
            removePageFlipSnapshot()
            lastDragTouchPointInView = nil
            recordDragTouchLocation(from: pan)

            let width = max(1.0, Double(view.bounds.width))
            let actualWidth = actualScrollableContentWidth(for: webView.scrollView, viewportWidth: width)
            let startPage = BookChapterBoundaryDetector.pageIndex(
                forOffsetX: Double(webView.scrollView.contentOffset.x),
                viewportWidth: width,
                contentWidth: actualWidth,
                pageCount: currentPagesInChapter,
                isRTL: isRTL
            )
            currentPageInChapter = startPage
            let startOffset = pageContentOffset(forPage: startPage)
            let startOffsetX = Double(startOffset.x)
            webView.scrollView.contentOffset = startOffset

            activeSwipeDrag = UnifiedSwipeDragState(
                startPage: startPage,
                startOffsetX: startOffsetX,
                viewportWidth: width
            )
            updateUnifiedSwipeDrag(translationX: Double(pan.translation(in: view).x))

        case .changed:
            recordDragTouchLocation(from: pan)
            updateUnifiedSwipeDrag(translationX: Double(pan.translation(in: view).x))

        case .ended, .cancelled, .failed:
            let translationX = Double(pan.translation(in: view).x)
            if pan.state == .ended {
                updateUnifiedSwipeDrag(translationX: translationX)
            }
            let releaseAnchor = (pan.state == .ended) ? dragReleaseAnchor(from: pan) : nil
            lastDragTouchPointInView = nil
            guard let drag = activeSwipeDrag else { return }
            activeSwipeDrag = nil
            let velocityX = (pan.state == .ended) ? Double(pan.velocity(in: view).x) : 0.0
            finishUnifiedSwipeDrag(
                drag,
                endedCleanly: pan.state == .ended,
                rawTranslationX: translationX,
                fingerVelocityX: velocityX,
                releaseAnchor: releaseAnchor
            )

        default:
            break
        }
    }

    private func hideBoundarySlotIfNeeded(_ mode: UnifiedSwipeDragState.Mode) {
        if case let .chapterBoundary(_, slot) = mode {
            slot.webView.transform = .identity
            if slot.webView.superview === view {
                view.insertSubview(slot.webView, belowSubview: backdropView)
            }
        }
    }

    private func updateUnifiedSwipeDrag(translationX: Double) {
        guard var drag = activeSwipeDrag else { return }
        let safeTranslation = translationX.isFinite ? translationX : 0.0
        let forwardScreenSign = isRTL ? 1.0 : -1.0
        let forwardDrag = forwardScreenSign * safeTranslation
        let direction: BookBoundarySwipeDirection = (forwardDrag >= 0.0) ? .next : .previous

        if abs(safeTranslation) < 0.01 {
            hideBoundarySlotIfNeeded(drag.mode)
            drag.mode = .none
            drag.currentShiftX = 0.0
            webView.transform = .identity
            webView.scrollView.contentOffset = CGPoint(x: CGFloat(drag.startOffsetX), y: 0)
            activeSwipeDrag = drag
            return
        }

        // Resolve whether this swipe direction stays inside the chapter or crosses a boundary.
        let desiredInChapterPage: Int?
        if direction == .next && drag.startPage + 1 < currentPagesInChapter {
            desiredInChapterPage = drag.startPage + 1
        } else if direction == .previous && drag.startPage > 0 {
            desiredInChapterPage = drag.startPage - 1
        } else {
            desiredInChapterPage = nil
        }

        if let targetPage = desiredInChapterPage {
            hideBoundarySlotIfNeeded(drag.mode)
            let targetOffsetX = Double(pageContentOffset(forPage: targetPage).x)
            let minOffsetX = min(drag.startOffsetX, targetOffsetX)
            let maxOffsetX = max(drag.startOffsetX, targetOffsetX)
            let commitShiftX = drag.startOffsetX - targetOffsetX
            let clampedShiftX: Double
            if commitShiftX >= 0 {
                clampedShiftX = min(max(0.0, safeTranslation), commitShiftX)
            } else {
                clampedShiftX = max(min(0.0, safeTranslation), commitShiftX)
            }
            webView.transform = .identity
            webView.scrollView.contentOffset = CGPoint(x: CGFloat(drag.startOffsetX - clampedShiftX), y: 0)
            drag.mode = .inChapter(
                targetPage: targetPage,
                targetOffsetX: targetOffsetX,
                minOffsetX: minOffsetX,
                maxOffsetX: maxOffsetX
            )
            drag.currentShiftX = clampedShiftX
            activeSwipeDrag = drag
            return
        }

        if let slot = readyPreloadedSlot(for: direction) {
            let needsAttach: Bool
            if case let .chapterBoundary(existingDir, existingSlot) = drag.mode,
               existingDir == direction,
               existingSlot === slot
            {
                needsAttach = false
            } else {
                hideBoundarySlotIfNeeded(drag.mode)
                needsAttach = true
            }

            let neighborWebView = slot.webView
            if needsAttach {
                neighborWebView.transform = .identity
                alignToPage(neighborWebView)
                neighborWebView.alpha = 1
                view.insertSubview(neighborWebView, aboveSubview: webView)
            }

            let sign = BookBoundarySwipeMath.screenMotionSign(direction: direction, isRTL: isRTL)
            let effectiveDrag = min(drag.viewportWidth, max(0.0, sign * safeTranslation))
            let shiftX = sign * effectiveDrag
            webView.scrollView.contentOffset = CGPoint(x: CGFloat(drag.startOffsetX), y: 0)
            webView.transform = CGAffineTransform(translationX: CGFloat(shiftX), y: 0)
            neighborWebView.transform = CGAffineTransform(translationX: CGFloat(shiftX - sign * drag.viewportWidth), y: 0)
            drag.mode = .chapterBoundary(direction: direction, slot: slot)
            drag.currentShiftX = shiftX
            activeSwipeDrag = drag
            return
        }

        // Start/end of book or chapter not yet preloaded: gentle rubber-band bounce.
        hideBoundarySlotIfNeeded(drag.mode)
        let sign = BookBoundarySwipeMath.screenMotionSign(direction: direction, isRTL: isRTL)
        let rawDrag = max(0.0, sign * safeTranslation)
        let shiftX = sign * BookBoundarySwipeMath.rubberBand(rawDrag, dimension: drag.viewportWidth)
        webView.scrollView.contentOffset = CGPoint(x: CGFloat(drag.startOffsetX), y: 0)
        webView.transform = CGAffineTransform(translationX: CGFloat(shiftX), y: 0)
        drag.mode = .edgeBounce(direction: direction)
        drag.currentShiftX = shiftX
        activeSwipeDrag = drag
    }

    private func finishUnifiedSwipeDrag(
        _ drag: UnifiedSwipeDragState,
        endedCleanly: Bool,
        rawTranslationX: Double,
        fingerVelocityX: Double,
        releaseAnchor: VolumeBoundaryAnchor?
    ) {
        switch drag.mode {
        case .none:
            webView.transform = .identity
            webView.scrollView.contentOffset = CGPoint(x: CGFloat(drag.startOffsetX), y: 0)

        case let .inChapter(targetPage, targetOffsetX, minOffsetX, maxOffsetX):
            let commitShiftX = drag.startOffsetX - targetOffsetX
            let distance = max(1.0, abs(commitShiftX))
            let direction: BookBoundarySwipeDirection = (targetPage > drag.startPage) ? .next : .previous
            let progress = min(max(abs(drag.currentShiftX) / distance, 0.0), 1.0)
            let shouldCommit = endedCleanly && BookBoundarySwipeMath.shouldCommit(
                progress: progress,
                fingerVelocityX: fingerVelocityX,
                viewportWidth: distance,
                direction: direction,
                isRTL: isRTL
            )
            let finalPage = shouldCommit ? targetPage : drag.startPage
            let targetShiftX = shouldCommit ? commitShiftX : 0.0
            if finalPage != currentPageInChapter {
                currentPageInChapter = finalPage
                updateProgressFromCurrentPage()
            }
            let spring = BookSwipeSpringState(
                startValue: drag.currentShiftX,
                targetValue: targetShiftX,
                initialVelocity: fingerVelocityX
            )
            startUnifiedSwipeSpring(
                kind: .inChapter(
                    targetPage: finalPage,
                    startOffsetX: drag.startOffsetX,
                    minOffsetX: minOffsetX,
                    maxOffsetX: maxOffsetX
                ),
                spring: spring,
                followsSwipe: true
            )

        case let .chapterBoundary(direction, slot):
            let sign = BookBoundarySwipeMath.screenMotionSign(direction: direction, isRTL: isRTL)
            let commitShiftX = sign * drag.viewportWidth
            let progress = min(max(abs(drag.currentShiftX) / max(1.0, drag.viewportWidth), 0.0), 1.0)
            let shouldCommit = endedCleanly && BookBoundarySwipeMath.shouldCommit(
                progress: progress,
                fingerVelocityX: fingerVelocityX,
                viewportWidth: drag.viewportWidth,
                direction: direction,
                isRTL: isRTL
            )

            if shouldCommit {
                let oldWebView = webView!
                let oldState = (
                    chapterIndex: currentChapterIndex,
                    page: currentPageInChapter,
                    pages: currentPagesInChapter,
                    progress: currentChapterProgress,
                    hadSearchHighlight: activeSearchHighlight != nil,
                    isDocumentRTL: isDocumentRTL,
                    isRTL: isRTL
                )
                oldWebView.scrollView.delegate = nil
                oldWebView.isUserInteractionEnabled = false

                let neighborWebView = slot.webView
                if neighborWebView.superview !== view {
                    alignToPage(neighborWebView)
                    neighborWebView.alpha = 1
                }
                view.insertSubview(neighborWebView, aboveSubview: oldWebView)

                promoteSlotImmediately(slot, direction: direction)

                let spring = BookSwipeSpringState(
                    startValue: drag.currentShiftX,
                    targetValue: commitShiftX,
                    initialVelocity: fingerVelocityX
                )
                scheduleAdjacentChapterPreloads(delayMilliseconds: 30)
                startUnifiedSwipeSpring(
                    kind: .chapterBoundaryCommit(
                        outgoingWebView: oldWebView,
                        outgoingChapterIndex: oldState.chapterIndex,
                        outgoingPage: oldState.page,
                        outgoingPages: oldState.pages,
                        outgoingProgress: oldState.progress,
                        outgoingHadSearchHighlight: oldState.hadSearchHighlight,
                        outgoingIsDocumentRTL: oldState.isDocumentRTL,
                        direction: direction,
                        transitionIsRTL: oldState.isRTL,
                        viewportWidth: drag.viewportWidth
                    ),
                    spring: spring,
                    followsSwipe: true
                )
            } else {
                let spring = BookSwipeSpringState(
                    startValue: drag.currentShiftX,
                    targetValue: 0.0,
                    initialVelocity: fingerVelocityX
                )
                startUnifiedSwipeSpring(
                    kind: .chapterBoundaryCancel(
                        slot: slot,
                        direction: direction,
                        viewportWidth: drag.viewportWidth
                    ),
                    spring: spring,
                    followsSwipe: true
                )
            }

        case let .edgeBounce(direction):
            let sign = BookBoundarySwipeMath.screenMotionSign(direction: direction, isRTL: isRTL)
            let rawPull = max(0.0, sign * rawTranslationX)
            let rawProgress = min(rawPull / max(1.0, drag.viewportWidth), 1.0)
            let committed = endedCleanly && BookBoundarySwipeMath.shouldCommit(
                progress: rawProgress,
                fingerVelocityX: fingerVelocityX,
                viewportWidth: drag.viewportWidth,
                direction: direction,
                isRTL: isRTL
            )
            let targetIndex = currentChapterIndex + (direction == .next ? 1 : -1)
            if committed && archive.spine.indices.contains(targetIndex) {
                // Preload was not yet ready: load target chapter with swipe-spring reveal.
                webView.transform = .identity
                clearSearchHighlight()
                loadChapter(
                    index: targetIndex,
                    targetProgress: direction == .previous ? 1.0 : 0.0,
                    fragment: nil,
                    transition: direction == .next ? .forwardSwipe : .backwardSwipe,
                    recordBackStack: false
                )
                return
            }
            let boundaryTriggered = endedCleanly
                && !archive.spine.indices.contains(targetIndex)
                && BookBoundarySwipeMath.shouldTriggerVolumeBoundary(
                    rawPull: rawPull,
                    fingerVelocityX: fingerVelocityX,
                    viewportWidth: drag.viewportWidth,
                    direction: direction,
                    isRTL: isRTL
                )
            let spring = BookSwipeSpringState(
                startValue: drag.currentShiftX,
                targetValue: 0.0,
                initialVelocity: fingerVelocityX * 0.35
            )
            startUnifiedSwipeSpring(kind: .edgeBounceReset, spring: spring, followsSwipe: true)
            if boundaryTriggered {
                let boundaryDirection: VolumeBoundaryDirection = (direction == .next) ? .next : .previous
                notifyVolumeBoundary(direction: boundaryDirection, anchor: releaseAnchor, interaction: .swipe)
            }
        }
    }

    private func promoteSlotImmediately(
        _ slot: PreloadedChapterSlot,
        direction: BookBoundarySwipeDirection
    ) {
        if direction == .next {
            nextChapterSlot = nil
            disposePreloadedSlot(&previousChapterSlot)
        } else {
            previousChapterSlot = nil
            disposePreloadedSlot(&nextChapterSlot)
        }

        let promoted = slot.webView
        alignToPage(promoted)
        configureScrollViewMode(on: promoted)
        promoted.isUserInteractionEnabled = true
        promoted.scrollView.delegate = self
        webView = promoted
        linkTapGestureFailureDependency(to: promoted)

        chapterLoadGeneration &+= 1
        searchHighlightGeneration &+= 1
        liveStyleGeneration &+= 1
        pendingTargetProgress = nil
        pendingTargetFragment = nil
        pendingSearchHighlight = nil
        inFlightReadyTarget = nil
        activeSearchHighlight = nil
        suppressProgressEmit = false
        isChapterReady = true
        currentChapterIndex = slot.chapterIndex
        currentPageInChapter = slot.pageInChapter
        currentPagesInChapter = slot.pagesInChapter
        currentChapterProgress = slot.chapterProgress
        currentScrollMaxOffset = nil
        isDocumentRTL = slot.isDocumentRTL

        emitSnapshot()
        emitProgressUpdate()
        uncoverOncePainted()
    }

    private func retireOutgoingWebView(
        _ oldWebView: WKWebView,
        chapterIndex oldChapterIndex: Int,
        page oldPage: Int,
        pages oldPages: Int,
        progress oldProgress: Double,
        hadSearchHighlight oldHadSearchHighlight: Bool,
        outgoingIsDocumentRTL: Bool,
        direction: BookBoundarySwipeDirection,
        allowReuse: Bool
    ) {
        // Reuse the old active webView as the opposite neighbor if it already rests on the
        // exact boundary page and has no search highlight DOM mutations.
        let canReuseOldAsPrevious = allowReuse
            && direction == .next
            && !oldHadSearchHighlight
            && oldPage >= max(0, oldPages - 1)
            && oldChapterIndex == currentChapterIndex - 1
        let canReuseOldAsNext = allowReuse
            && direction == .previous
            && !oldHadSearchHighlight
            && oldPage == 0
            && oldChapterIndex == currentChapterIndex + 1

        if canReuseOldAsPrevious || canReuseOldAsNext {
            let reuseDirection: BookBoundarySwipeDirection = canReuseOldAsPrevious ? .previous : .next
            let reusePage = canReuseOldAsPrevious ? max(0, oldPages - 1) : 0
            oldWebView.transform = .identity
            oldWebView.alpha = 1
            alignToPage(oldWebView)
            oldWebView.scrollView.delegate = nil
            oldWebView.isUserInteractionEnabled = false
            let snapOffset = pageContentOffset(
                forPage: reusePage,
                on: oldWebView,
                pagesInChapter: oldPages,
                isRTL: isVerticalMode || outgoingIsDocumentRTL
            )
            oldWebView.scrollView.setContentOffset(snapOffset, animated: false)
            view.insertSubview(oldWebView, belowSubview: backdropView)

            preloadGeneration &+= 1
            let reusedSlot = PreloadedChapterSlot(
                direction: reuseDirection,
                chapterIndex: oldChapterIndex,
                webView: oldWebView,
                generation: preloadGeneration,
                isReady: true,
                pageInChapter: reusePage,
                pagesInChapter: oldPages,
                chapterProgress: oldProgress,
                metrics: currentViewportMetrics(),
                preferences: preferences,
                isVertical: isVerticalMode,
                isDocumentRTL: outgoingIsDocumentRTL
            )
            if reuseDirection == .previous {
                disposePreloadedSlot(&previousChapterSlot)
                previousChapterSlot = reusedSlot
            } else {
                disposePreloadedSlot(&nextChapterSlot)
                nextChapterSlot = reusedSlot
            }
        } else {
            disposeWebView(oldWebView)
        }
    }
}

// MARK: - WKNavigationDelegate

extension BookReaderViewController: WKNavigationDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let webView = webView as? BookWebView else {
            decisionHandler(.cancel)
            return
        }
        switch webView.navigationDecision(for: navigationAction, isOpenChapter: webView === self.webView) {
        case .allow:
            decisionHandler(.allow)
        case .cancel:
            decisionHandler(.cancel)
            loadChapterAgainIfMissing(from: webView)
        case .openLink(let url):
            beginTurn()
            _ = activateLinkURL(url)
            decisionHandler(.cancel)
        }
    }

    private func loadChapterAgainIfMissing(from webView: BookWebView) {
        let expectedGeneration = chapterLoadGeneration
        Task { @MainActor [weak self] in
            guard await webView.isChapterMissing(),
                  let self,
                  self.chapterLoadGeneration == expectedGeneration
            else {
                return
            }
            if webView === self.webView {
                self.reloadCurrentChapterPreservingPendingTarget()
            } else {
                self.handlePreloadedNavigationFailure(webView)
            }
        }
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        (webView as? BookWebView)?.documentArrived(with: navigation)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, (webView as? BookWebView)?.isLastLoad(navigation) == true else { return }
        let expectedGeneration = chapterLoadGeneration
        guard !isChapterReady else { return }

        webView.evaluateJavaScript("Boolean(window.__taiyakuReader)") { [weak self] result, _ in
            guard let self,
                  self.webView === webView,
                  self.chapterLoadGeneration == expectedGeneration,
                  !self.isChapterReady
            else {
                return
            }
            if (result as? Bool) != true {
                self.recoverFromFailedOrUnbridgedLoad(notice: nil)
                return
            }
            // Bridge is present and posts "ready" on the next animation frame; arm a short failsafe
            // so a stalled rAF cannot permanently freeze interaction or strand a snapshot. WebKit draws no
            // frames while the app leaves the foreground. The chapter is then opened at its place without
            // them: at its start, the next turn would be saved over that place.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard let self,
                      self.webView === webView,
                      self.chapterLoadGeneration == expectedGeneration,
                      !self.isChapterReady
                else {
                    return
                }
                self.prepareChapterWithoutFrames(expectedGeneration: expectedGeneration)
            }
        }
    }

    private func prepareChapterWithoutFrames(expectedGeneration: UInt64) {
        webView.evaluateJavaScript("window.__taiyakuReader && window.__taiyakuReader.prepare()") { [weak self] result, _ in
            guard let self, self.chapterLoadGeneration == expectedGeneration, !self.isChapterReady else { return }
            guard let metricsDict = result as? [String: Any] else {
                self.recoverFromFailedOrUnbridgedLoad(notice: nil)
                return
            }
            guard self.chapterReadiness.takes(expectedGeneration, currentLoad: expectedGeneration) else { return }
            self.handleChapterReady(metricsDict: metricsDict)
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === self.webView {
            handleNavigationFailure(error, of: navigation)
        } else {
            handlePreloadedNavigationFailure(webView)
        }
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        if webView === self.webView {
            handleNavigationFailure(error, of: navigation)
        } else {
            handlePreloadedNavigationFailure(webView)
        }
    }

    private func handlePreloadedNavigationFailure(_ failedWebView: WKWebView) {
        if nextChapterSlot?.webView === failedWebView {
            disposePreloadedSlot(&nextChapterSlot)
        } else if previousChapterSlot?.webView === failedWebView {
            disposePreloadedSlot(&previousChapterSlot)
        }
    }
}

// MARK: - UIScrollViewDelegate (Scroll Layout Mode)

extension BookReaderViewController: UIScrollViewDelegate {
    private func isActiveScrollModeScrollView(_ scrollView: UIScrollView) -> Bool {
        guard preferences.layoutMode == .scroll else { return false }
        if scrollView === nextChapterSlot?.webView.scrollView
            || scrollView === previousChapterSlot?.webView.scrollView
        {
            return false
        }
        return true
    }

    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard isActiveScrollModeScrollView(scrollView) else { return }
        resetScrubCoordinator()
        tapGesturePolicy.recordDragOrReset()
        liveStyleGeneration &+= 1
        removePageFlipSnapshot()
        scrollDragStartWasAtBottom = false
        scrollDragStartWasAtTop = false
        lastDragTouchPointInView = nil
        recordDragTouchLocation(from: scrollView)
        // A chapter still loading is reported once it is ready, and belongs to the turn that asked for it.
        if isChapterReady {
            beginTurn(at: touchDownRecorder.dragBegan(scrollView.panGestureRecognizer))
            if isVerticalMode {
                let width = Double(webView.bounds.width)
                let contentWidth = Double(scrollView.contentSize.width)
                if width > 0, contentWidth > 0 {
                    let maxOffsetX = max(0.0, contentWidth - width)
                    let offsetX = Double(scrollView.contentOffset.x)
                    if currentChapterIndex >= archive.spine.count - 1 {
                        scrollDragStartWasAtBottom = offsetX <= ReaderEndBoundaryDetector.verticalBottomTolerance
                    }
                    if currentChapterIndex == 0 {
                        scrollDragStartWasAtTop = offsetX >= maxOffsetX - ReaderEndBoundaryDetector.verticalBottomTolerance
                    }
                }
            } else if scrollView.contentSize.height > 0 {
                if currentChapterIndex >= archive.spine.count - 1 {
                    scrollDragStartWasAtBottom = ReaderEndBoundaryDetector.isAtVerticalBottom(
                        contentOffsetY: Double(scrollView.contentOffset.y),
                        viewportHeight: Double(webView.bounds.height),
                        contentHeight: Double(scrollView.contentSize.height)
                    )
                }
                if currentChapterIndex == 0 {
                    scrollDragStartWasAtTop = ReaderEndBoundaryDetector.isAtVerticalTop(
                        contentOffsetY: Double(scrollView.contentOffset.y),
                        viewportHeight: Double(webView.bounds.height),
                        contentHeight: Double(scrollView.contentSize.height)
                    )
                }
            }
        }
    }

    public func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        guard isActiveScrollModeScrollView(scrollView) else { return }
        let startedAtBottom = scrollDragStartWasAtBottom
        let startedAtTop = scrollDragStartWasAtTop
        scrollDragStartWasAtBottom = false
        scrollDragStartWasAtTop = false
        let releaseAnchor = dragReleaseAnchor(from: scrollView)
        lastDragTouchPointInView = nil

        guard isChapterReady else { return }
        if isVerticalMode {
            let width = Double(webView.bounds.width)
            let contentWidth = Double(scrollView.contentSize.width)
            if width > 0, contentWidth > 0 {
                if currentChapterIndex >= archive.spine.count - 1,
                   ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                       dragStartWasAtEnd: startedAtBottom,
                       direction: .rtl,
                       contentOffsetX: Double(scrollView.contentOffset.x),
                       viewportWidth: width,
                       contentWidth: contentWidth,
                       velocityX: Double(velocity.x)
                   )
                {
                    DispatchQueue.main.async { [weak self] in
                        self?.turnToNextChapter(anchor: releaseAnchor, interaction: .swipe)
                    }
                    return
                }
                if currentChapterIndex == 0,
                   ReaderEndBoundaryDetector.shouldTriggerHorizontalStart(
                       dragStartWasAtStart: startedAtTop,
                       direction: .rtl,
                       contentOffsetX: Double(scrollView.contentOffset.x),
                       viewportWidth: width,
                       contentWidth: contentWidth,
                       velocityX: Double(velocity.x)
                   )
                {
                    DispatchQueue.main.async { [weak self] in
                        self?.turnToPreviousChapter(landAtEnd: true, anchor: releaseAnchor, interaction: .swipe)
                    }
                    return
                }
            }
        } else if scrollView.contentSize.height > 0 {
            if currentChapterIndex >= archive.spine.count - 1,
               ReaderEndBoundaryDetector.shouldTriggerVerticalEnd(
                   dragStartWasAtBottom: startedAtBottom,
                   contentOffsetY: Double(scrollView.contentOffset.y),
                   viewportHeight: Double(webView.bounds.height),
                   contentHeight: Double(scrollView.contentSize.height)
               )
            {
                DispatchQueue.main.async { [weak self] in
                    self?.turnToNextChapter(anchor: releaseAnchor, interaction: .swipe)
                }
                return
            }
            if currentChapterIndex == 0,
               ReaderEndBoundaryDetector.shouldTriggerVerticalStart(
                   dragStartWasAtTop: startedAtTop,
                   contentOffsetY: Double(scrollView.contentOffset.y),
                   viewportHeight: Double(webView.bounds.height),
                   contentHeight: Double(scrollView.contentSize.height)
               )
            {
                DispatchQueue.main.async { [weak self] in
                    self?.turnToPreviousChapter(landAtEnd: true, anchor: releaseAnchor, interaction: .swipe)
                }
                return
            }
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard isActiveScrollModeScrollView(scrollView) else { return }
        syncMetricsFromScrollOffset()
        flushPostDragVerticalSyncIfNeeded()
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard isActiveScrollModeScrollView(scrollView) else { return }
        syncMetricsFromScrollOffset()
        flushPostDragVerticalSyncIfNeeded()
    }

    /// A tap on the status bar reaches the scroll view without a touch, so no picture over the page can take it.
    public func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        !isPageCovered
    }

    public func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        guard isActiveScrollModeScrollView(scrollView) else { return }
        syncMetricsFromScrollOffset()
        flushPostDragVerticalSyncIfNeeded()
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard isActiveScrollModeScrollView(scrollView) else { return }
        if scrollView.isTracking {
            recordDragTouchLocation(from: scrollView)
        }
        if isChapterReady {
            turnClock.scroll(
                now: ProcessInfo.processInfo.systemUptime,
                isDriven: scrollView.isDragging || scrollView.isDecelerating
            )
        }
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard isActiveScrollModeScrollView(scrollView) else { return }
        lastDragTouchPointInView = nil
        if !decelerate {
            syncMetricsFromScrollOffset()
            flushPostDragVerticalSyncIfNeeded()
        }
    }

    private func flushPostDragVerticalSyncIfNeeded() {
        guard let wasVertical = pendingPostDragVerticalSyncFrom, isChapterReady else { return }
        pendingPostDragVerticalSyncFrom = nil
        let metrics = currentViewportMetrics()
        applyLiveStyleUpdate(metrics: metrics, wasVertical: wasVertical, withSnapshotReveal: true)
    }
}

// MARK: - Saved places

/// A place that Back or the search panel leads to.
private struct SavedPlace: Equatable {
    let location: BookLocator
    /// Beside the search panel the page is narrower, and its first words can be on the page before in the full width.
    /// So `location` alone can lead one page too far back once the panel is closed.
    let known: KnownPlace?

    /// `known` says more of the same place, or nothing yet.
    static func == (one: SavedPlace, other: SavedPlace) -> Bool {
        one.location == other.location
    }
}

/// What the bridge knew of a place when the reader left it, for its `rememberPlace` after a return.
@MainActor
private final class KnownPlace {
    /// Nil until the page has answered, and where it knows nothing.
    var script: String?
}

// MARK: - UIGestureRecognizerDelegate & Page Tap Recognizer

extension BookReaderViewController: UIGestureRecognizerDelegate {
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === pagedSwipePanGesture {
            // A swipe would end the wait for a layout, whose number of pages the reader would then not learn.
            guard preferences.layoutMode == .paged,
                  isChapterReady,
                  !isPlaceUnsettled,
                  transitionSnapshotView == nil
            else {
                return false
            }
            let velocity = pagedSwipePanGesture.velocity(in: view)
            return abs(velocity.x) > abs(velocity.y) * 0.85
        }
        return true
    }

    private func isTextSelectionHandleTouch(_ touch: UITouch) -> Bool {
        var currentView = touch.view
        while let candidate = currentView, candidate !== view {
            let name = NSStringFromClass(type(of: candidate))
            if name.contains("Selection")
                || name.contains("Grabber")
                || name.contains("Handle")
                || name.contains("Loupe")
            {
                return true
            }
            currentView = candidate.superview
        }
        return false
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // The cover takes a touch from the web view beneath, but not from the recognizers of the view that holds both.
        guard !isPageCovered else { return false }
        if gestureRecognizer === pagedSwipePanGesture {
            guard preferences.layoutMode == .paged else { return false }
            return !isTextSelectionHandleTouch(touch)
        }
        if gestureRecognizer === pageTapGesture {
            return !isTextSelectionHandleTouch(touch)
        }
        return true
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === pageTapGesture else { return false }
        if otherGestureRecognizer === pagedSwipePanGesture {
            return true
        }
        if otherGestureRecognizer === webView?.scrollView.panGestureRecognizer {
            return true
        }
        if otherGestureRecognizer is UITapGestureRecognizer {
            return true
        }
        let className = NSStringFromClass(type(of: otherGestureRecognizer))
        return className.contains("Tap") || className.contains("Click")
    }
}

/// Single-finger tap recognizer with dynamic drift tolerance so rapid instant page turns
/// never slip into `UIScrollView` swipe drags while intentional swipes and long presses hand off immediately.
private final class BookPageTapGestureRecognizer: UIGestureRecognizer {
    var allowableMovementProvider: ((TimeInterval) -> CGFloat)?
    var maxTapDuration: TimeInterval = BookTapGesturePolicy.maxTapDuration
    private(set) var lastTouchTimestamp: TimeInterval = 0

    private var trackedTouch: UITouch?
    private var startPoint: CGPoint = .zero
    private var startTime: TimeInterval = 0
    private var lastRecognizedLocation: CGPoint?
    private var timeoutWorkItem: DispatchWorkItem?

    func recognizedLocation(in targetView: UIView?) -> CGPoint {
        if let lastRecognizedLocation, let hostView = view, let targetView {
            return hostView.convert(lastRecognizedLocation, to: targetView)
        }
        if let lastRecognizedLocation {
            return lastRecognizedLocation
        }
        return location(in: targetView)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        let activeCount = event.allTouches?.filter {
            $0.phase != .ended && $0.phase != .cancelled
        }.count ?? touches.count
        guard trackedTouch == nil, touches.count == 1, activeCount <= 1,
              let touch = touches.first, let hostView = view
        else {
            failImmediately()
            return
        }

        trackedTouch = touch
        startPoint = touch.location(in: hostView)
        startTime = touch.timestamp
        lastRecognizedLocation = nil

        timeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.state == .possible, self.trackedTouch === touch else { return }
            self.state = .failed
        }
        timeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + maxTapDuration, execute: workItem)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let trackedTouch, touches.contains(trackedTouch), let hostView = view else { return }
        let current = trackedTouch.location(in: hostView)
        let distance = hypot(current.x - startPoint.x, current.y - startPoint.y)
        let limit = allowableMovementProvider?(trackedTouch.timestamp) ?? 14.0
        if distance > limit || (trackedTouch.timestamp - startTime) > maxTapDuration {
            failImmediately()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let trackedTouch, touches.contains(trackedTouch), let hostView = view else { return }
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil

        let current = trackedTouch.location(in: hostView)
        let distance = hypot(current.x - startPoint.x, current.y - startPoint.y)
        let duration = trackedTouch.timestamp - startTime
        let limit = allowableMovementProvider?(trackedTouch.timestamp) ?? 14.0
        if distance <= limit && duration >= 0 && duration <= maxTapDuration {
            lastRecognizedLocation = current
            lastTouchTimestamp = trackedTouch.timestamp
            self.trackedTouch = nil
            state = .recognized
        } else {
            failImmediately()
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        failImmediately()
    }

    override func reset() {
        super.reset()
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        trackedTouch = nil
    }

    private func failImmediately() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        trackedTouch = nil
        state = .failed
    }
}
#endif
