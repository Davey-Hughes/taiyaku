import CoreModels
import Foundation
import TaiyakuAPI

/// Canonical reading position inside a `/book` document, always scoped to the active edition when
/// persisted or emitted as reading progress.
public struct TaiyakuBookAnchor: Sendable, Equatable {
    public let editionKey: String
    public let blockIndex: Int
    public let charOffsetInBlock: Int

    public init(editionKey: String, blockIndex: Int, charOffsetInBlock: Int = 0) {
        self.editionKey = editionKey
        self.blockIndex = max(0, blockIndex)
        self.charOffsetInBlock = max(0, charOffsetInBlock)
    }
}

/// Immutable state snapshot emitted by `TaiyakuBookReaderViewController` to drive the SwiftUI HUD.
public struct TaiyakuBookSnapshot: Sendable, Equatable {
    public let bookTitle: String
    public let activeEditionKey: String
    public let activeEditionLabel: String
    public let companionEditionKey: String?
    public let companionEditionLabel: String?
    public let selectableEditions: [Edition]
    public let preferredViewMode: BookEditionViewMode
    public let effectiveViewMode: BookEditionViewMode
    public let hideInterlinearTranslation: Bool
    public let blockIndex: Int
    public let blockCount: Int
    public let chapterTitle: String?
    public let pageIndex: Int
    public let pageCount: Int
    public let bookProgress: Double
    public let isRTL: Bool
    public let isVertical: Bool
    public let isActiveJapanese: Bool
    public let showsFuriganaToggle: Bool
    public let canGoBack: Bool
    public let hasHighlightedSentencePair: Bool

    public init(
        bookTitle: String,
        activeEditionKey: String,
        activeEditionLabel: String,
        companionEditionKey: String?,
        companionEditionLabel: String?,
        selectableEditions: [Edition],
        preferredViewMode: BookEditionViewMode,
        effectiveViewMode: BookEditionViewMode,
        hideInterlinearTranslation: Bool,
        blockIndex: Int,
        blockCount: Int,
        chapterTitle: String?,
        pageIndex: Int,
        pageCount: Int,
        bookProgress: Double,
        isRTL: Bool,
        isVertical: Bool,
        isActiveJapanese: Bool,
        showsFuriganaToggle: Bool,
        canGoBack: Bool,
        hasHighlightedSentencePair: Bool
    ) {
        self.bookTitle = bookTitle
        self.activeEditionKey = activeEditionKey
        self.activeEditionLabel = activeEditionLabel
        self.companionEditionKey = companionEditionKey
        self.companionEditionLabel = companionEditionLabel
        self.selectableEditions = selectableEditions
        self.preferredViewMode = preferredViewMode
        self.effectiveViewMode = effectiveViewMode
        self.hideInterlinearTranslation = hideInterlinearTranslation
        self.blockIndex = max(0, blockIndex)
        self.blockCount = max(0, blockCount)
        self.chapterTitle = chapterTitle
        self.pageIndex = max(0, pageIndex)
        self.pageCount = max(1, pageCount)
        self.bookProgress = bookProgress.isFinite ? min(max(bookProgress, 0.0), 1.0) : 0.0
        self.isRTL = isRTL
        self.isVertical = isVertical
        self.isActiveJapanese = isActiveJapanese
        self.showsFuriganaToggle = showsFuriganaToggle
        self.canGoBack = canGoBack
        self.hasHighlightedSentencePair = hasHighlightedSentencePair
    }
}

public struct TaiyakuBookTapPoint: Sendable, Equatable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct TaiyakuBookSentenceRef: Sendable, Equatable {
    public let editionKey: String
    public let sentenceIndex: Int

    public init(editionKey: String, sentenceIndex: Int) {
        self.editionKey = editionKey
        self.sentenceIndex = sentenceIndex
    }
}

public enum TaiyakuBookTapHit: Sendable, Equatable {
    case page(hasSelection: Bool)
    case sentence(editionKey: String, blockIndex: Int, sentenceIndex: Int)
    case interlinear(sentenceIndex: Int, isHidden: Bool)
    case linkInternal(editionKey: String, blockIndex: Int, isNote: Bool)
    case linkExternal(URL)
    case image(editionKey: String, imageIndex: Int, alt: String, isFullPage: Bool)
}

public struct TaiyakuBookPriorTap: Sendable, Equatable {
    public let location: TaiyakuBookTapPoint
    public let timestampMs: Int
    public let sentence: TaiyakuBookSentenceRef?

    public init(
        location: TaiyakuBookTapPoint,
        timestampMs: Int,
        sentence: TaiyakuBookSentenceRef? = nil
    ) {
        self.location = location
        self.timestampMs = timestampMs
        self.sentence = sentence
    }
}

public struct TaiyakuBookTapContext: Sendable, Equatable {
    public let location: TaiyakuBookTapPoint
    public let viewportWidth: Double
    public let timestampMs: Int
    public let mode: BookEditionViewMode
    public let layoutMode: BookLayoutMode
    public let isRTL: Bool
    public let hasHighlightedSentencePair: Bool
    public let highlightedSentence: TaiyakuBookSentenceRef?
    public let hideInterlinearTranslation: Bool
    public let hit: TaiyakuBookTapHit
    public let priorTap: TaiyakuBookPriorTap?

    public init(
        location: TaiyakuBookTapPoint,
        viewportWidth: Double,
        timestampMs: Int,
        mode: BookEditionViewMode,
        layoutMode: BookLayoutMode,
        isRTL: Bool,
        hasHighlightedSentencePair: Bool,
        highlightedSentence: TaiyakuBookSentenceRef? = nil,
        hideInterlinearTranslation: Bool = false,
        hit: TaiyakuBookTapHit,
        priorTap: TaiyakuBookPriorTap?
    ) {
        self.location = location
        self.viewportWidth = viewportWidth
        self.timestampMs = timestampMs
        self.mode = mode
        self.layoutMode = layoutMode
        self.isRTL = isRTL
        self.hasHighlightedSentencePair = hasHighlightedSentencePair
        self.highlightedSentence = highlightedSentence
        self.hideInterlinearTranslation = hideInterlinearTranslation
        self.hit = hit
        self.priorTap = priorTap
    }
}

public enum TaiyakuBookTapDecision: Sendable, Equatable {
    case turnPage(forward: Bool)
    case delayedTurnPage(forward: Bool)
    case toggleHUD
    case followInternalLink(editionKey: String, blockIndex: Int, isNote: Bool)
    case openExternalURL(URL)
    case openFigure(editionKey: String, imageIndex: Int, alt: String)
    case toggleInterlinearReveal(sentenceIndex: Int)
    case highlightSentencePair(editionKey: String, sentenceIndex: Int)
    case clearSentenceHighlight
    case none
}

/// Pure-Swift tap decision engine for `/book` reading modes, separating immediate link/figure
/// actions from Compare double-tap sentence-pair disambiguation.
public enum TaiyakuBookTapRouter: Sendable {
    public static let tapDisambiguationDelayMs: Int = 200
    public static let doubleTapWindowMs: Int = 300
    public static let doubleTapReachPt: Double = 24.0

    public static func decide(_ context: TaiyakuBookTapContext) -> TaiyakuBookTapDecision {
        switch context.hit {
        case let .linkInternal(editionKey, blockIndex, isNote):
            return .followInternalLink(editionKey: editionKey, blockIndex: blockIndex, isNote: isNote)

        case let .linkExternal(url):
            guard isSafeExternalURL(url) else { return .none }
            return .openExternalURL(url)

        case let .image(editionKey, imageIndex, alt, _):
            return .openFigure(editionKey: editionKey, imageIndex: imageIndex, alt: alt)

        case let .interlinear(sentenceIndex, isHidden):
            if isHidden || (context.mode == .interlinear && context.hideInterlinearTranslation) {
                return .toggleInterlinearReveal(sentenceIndex: sentenceIndex)
            }
            return zoneDecision(for: context)

        case .page(hasSelection: true):
            return .none

        case let .sentence(editionKey, _, sentenceIndex):
            if context.mode == .compare,
               isDoubleTap(
                   current: context.location,
                   timestampMs: context.timestampMs,
                   prior: context.priorTap
               )
            {
                let tappedRef = TaiyakuBookSentenceRef(editionKey: editionKey, sentenceIndex: sentenceIndex)
                if context.hasHighlightedSentencePair {
                    if let activeRef = context.highlightedSentence, activeRef != tappedRef {
                        return .highlightSentencePair(editionKey: editionKey, sentenceIndex: sentenceIndex)
                    }
                    return .clearSentenceHighlight
                }
                return .highlightSentencePair(editionKey: editionKey, sentenceIndex: sentenceIndex)
            }
            if context.hasHighlightedSentencePair {
                return .clearSentenceHighlight
            }
            return zoneDecision(for: context)

        case .page(hasSelection: false):
            if context.hasHighlightedSentencePair {
                return .clearSentenceHighlight
            }
            return zoneDecision(for: context)
        }
    }

    public static func isSafeExternalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private static func isDoubleTap(
        current: TaiyakuBookTapPoint,
        timestampMs: Int,
        prior: TaiyakuBookPriorTap?
    ) -> Bool {
        guard let prior else { return false }
        let dt = timestampMs - prior.timestampMs
        guard dt >= 0, dt <= doubleTapWindowMs else { return false }
        guard current.x.isFinite, current.y.isFinite, prior.location.x.isFinite, prior.location.y.isFinite else {
            return false
        }
        return hypot(current.x - prior.location.x, current.y - prior.location.y) <= doubleTapReachPt
    }

    private static func zoneDecision(for context: TaiyakuBookTapContext) -> TaiyakuBookTapDecision {
        guard context.layoutMode == .paged else {
            return .toggleHUD
        }
        let safeWidth = (context.viewportWidth.isFinite && context.viewportWidth > 0) ? context.viewportWidth : 1.0
        let xFraction = context.location.x / safeWidth
        switch BookTapZoneCalculator.action(forXFraction: xFraction, isRTL: context.isRTL) {
        case .toggleHUD:
            return .toggleHUD
        case .nextPage:
            return context.mode == .compare ? .delayedTurnPage(forward: true) : .turnPage(forward: true)
        case .previousPage:
            return context.mode == .compare ? .delayedTurnPage(forward: false) : .turnPage(forward: false)
        }
    }
}

#if canImport(UIKit)
import UIKit
import WebKit

/// UIKit-backed sandboxed `WKWebView` controller rendering `/book` JSON across single-edition,
/// Compare, and Interlinear modes with canonical `(blockIndex, charOffsetInBlock)` anchoring.
@MainActor
public final class TaiyakuBookReaderViewController: UIViewController {
    private static let bridgeWorld = WKContentWorld.world(name: "taiyaku-book-reader")
    /// The longest the reader waits, once the web page has scrolled to the place a document opens at, for
    /// the scroll view to follow before it is ready anyway.
    private static let scrollFollowWait: TimeInterval = 1
    /// How far apart a swipe's page turn and a tap can be and still come from one touch.
    private static let oneTouchWindow: TimeInterval = 0.05
    private static let maxBackStackDepth = 20

    private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
        weak var target: TaiyakuBookReaderViewController?

        init(target: TaiyakuBookReaderViewController) {
            self.target = target
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            target?.handleScriptMessage(message)
        }
    }

    public var onStateChange: (@MainActor (TaiyakuBookSnapshot) -> Void)?
    public var onToggleHUD: (@MainActor () -> Void)?
    public var onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval) -> Void)?
    public var onCompanionEditionChange: (@MainActor (String) -> Void)?
    public var onOpenFootnote: (@MainActor (_ editionKey: String, _ blockIndex: Int) -> Void)?
    public var onOpenFigure: (@MainActor (_ editionKey: String, _ imageIndex: Int, _ alt: String) -> Void)?
    public var onOpenExternalURL: (@MainActor (URL) -> Void)?
    public var onNotice: (@MainActor (String) -> Void)?
    public var onReachVolumeBoundary: (@MainActor (VolumeBoundaryDirection, VolumeBoundaryAnchor?, VolumeBoundaryInteraction) -> Void)?
    public var onFirstContentReady: (@MainActor () -> Void)?

    public private(set) var preferences: BookReaderPreferences

    private let volumeID: String
    private var book: TaiyakuBookDocument
    private var editions: [Edition]
    private var isOffline: Bool
    private var activeEditionKey: String
    private var preferredCompanionEditionKey: String?
    private var companionEditionKey: String?
    private let schemeHandler: TaiyakuBookURLSchemeHandler

    private var webView: WKWebView!
    private var tapGesture: UITapGestureRecognizer!
    private var hasNetworkBlock = false
    private var networkBlockTask: Task<Void, Never>?
    private var isSystemChromeVisible = false

    private var activeCharStarts: [Int] = [0]
    private var activeSentenceStarts: [Int] = [0]
    private var activeTOCEntries: [TaiyakuBookTOCEntry] = []

    private var currentAnchor: TaiyakuBookAnchor
    private var currentPageIndex: Int = 0
    private var currentPageCount: Int = 1
    private var currentScrollMaxOffset: Double?
    private var currentScrollProgress: Double = 0.0
    private var currentSentenceHighlight: TaiyakuBookSentenceRef?
    private var backStack: [TaiyakuBookAnchor] = []
    private var progressReportGate = BookProgressReportGate()
    private var lastTurnBeganUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var resizeDebounceState = BookResizeDebounceState()
    private var needsResizePlaceCapture = false
    private var resizeDebounceWorkItem: DispatchWorkItem?
    private var scrubCoordinator = BookScrubCoordinator()
    private var sameChapterScrubThrottleWorkItem: DispatchWorkItem?
    private var scrollAnchorWorkItem: DispatchWorkItem?
    private var pendingDelayedTurnWorkItem: DispatchWorkItem?
    private var priorTap: TaiyakuBookPriorTap?

    private var currentDocumentURL: URL?
    private var pendingNavigationAnchor: TaiyakuBookAnchor?
    private var pendingSearchHit: TaiyakuBookSearchHit?
    private var hasActiveSearchHighlight = false
    private var pendingHighlightLanding = false
    private var suppressNextProgressEmit = false
    private var documentGeneration: UInt64 = 0
    private var lastHandledReadyGeneration: UInt64?
    private var isDocumentReady = false
    /// While the web page is asked to scroll or to lay itself out, and in scroll layout during a step as
    /// well. A tap's turn of a page is `isPageTransitioning` instead: the rule that keeps a paged book at a
    /// page sleeps through the first and stays awake through the second.
    private var isProgrammaticScroll = false
    /// From the start of a paged book's relayout until the scroll view stands at the page that results.
    private var isRelayingOut = false
    /// Goes up with every relayout, so that the end of one does not count as the end of the next.
    private var relayoutGeneration: UInt64 = 0
    /// What has become of the last swipe in a paged book.
    private var swipe = Swipe.over
    /// Set while the reader corrects the scroll view's offset, a move that the scroll view's delegate, the
    /// reader itself, is told of like any other.
    private var isCorrectingOffset = false
    private var isPageTransitioning = false
    /// Goes up when a transition starts or is cut short, so that one cut short does not end the next.
    private var pageTransitionGeneration: UInt64 = 0
    /// The page a turn started from, laid over the web view until WebKit has painted the page turned to.
    private var pageCover: UIView?
    /// Goes up with every turn and when a swipe takes the cover down, so that the paint one turn waited
    /// for does not lift the cover of the next.
    private var pageCoverGeneration: UInt64 = 0
    /// The scroll offset of the page that `pageCover` shows.
    private var pageCoverOffsetX: CGFloat = 0
    /// WebKit's recognisers for a double tap that the reader has switched off. Weak, because WebKit makes new
    /// ones as it goes.
    private let switchedOffDoubleTaps = NSHashTable<UITapGestureRecognizer>.weakObjects()
    /// Whether the last touch came down on a paged book's page that was still on its way to its place.
    private var didTouchStopAPage = false
    /// When the last drag began, by the system's uptime, if the document was not ready then.
    private var earlyDragBegan: TimeInterval?
    /// When a swipe last turned a page or pulled past the first or the last one, by the system's uptime.
    private var lastSwipeTurn: TimeInterval?
    /// The longest a turn waits for WebKit to paint the new page before it shows it anyway.
    private var paintWait: TimeInterval = 0.18
    /// The cover on its way out, fading or sliding.
    private var leavingPageCover: UIView?
    private var hasStartedInitialLoad = false
    private var hasReportedFirstContentReady = false
    private var isCleanedUp = false

    internal var isDocumentReadyForTesting: Bool {
        isDocumentReady
    }

    internal func setPaintWaitForTesting(_ wait: TimeInterval) {
        paintWait = wait
    }

    internal var hasActiveSearchHighlightForTesting: Bool {
        hasActiveSearchHighlight
    }

    internal func evaluateBridgeJSForTesting(_ javaScript: String) async -> Any? {
        guard webView != nil else { return nil }
        return try? await webView.evaluateJavaScript(javaScript, in: nil, contentWorld: Self.bridgeWorld)
    }

    internal func syncAnchorForTesting(emitProgress: Bool) {
        syncAnchorFromWebView(emitProgress: emitProgress)
    }

    internal func routeTapPayloadForTesting(_ payload: [String: Any], at point: CGPoint, timestampMs: Int) {
        routeTapPayload(payload, at: point, timestampMs: timestampMs)
    }

    internal var isOffsetUnsettledForTesting: Bool {
        isOffsetUnsettled
    }

    /// What a finger coming down sets off.
    internal func prepareForTouchForTesting() {
        prepareForTouch()
    }

    internal func navigationPolicyForTesting(url: URL, isLinkActivated: Bool, isMainFrame: Bool) -> WKNavigationActionPolicy {
        resolveNavigationPolicy(url: url, isLinkActivated: isLinkActivated, isMainFrame: isMainFrame)
    }

    public var currentSnapshot: TaiyakuBookSnapshot {
        let selectable = selectableEditions
        let effectiveMode = effectiveViewMode(selectable: selectable)
        let activeEdition = book.editions[activeEditionKey]
        let companionEdition = companionEditionKey.flatMap { book.editions[$0] }
        let blockCount = activeEdition?.blocks.count ?? 0
        let safeBlock = blockCount > 0 ? min(max(0, currentAnchor.blockIndex), blockCount - 1) : 0
        let chapterTitle = TaiyakuBookEngine.entryIndex(in: activeTOCEntries, at: safeBlock)
            .map { activeTOCEntries[$0].title }
        let progress = currentBookProgress(blockIndex: safeBlock)
        let isVertical = isVerticalMode(effectiveMode: effectiveMode)
        let isActiveJapanese = activeEdition.map { TaiyakuBookEngine.isJapanese(edition: $0) } ?? false
        let showsFurigana = activeEdition.map {
            TaiyakuBookPolicy.showsFuriganaToggle(
                mode: effectiveMode,
                activeEdition: $0,
                companionEdition: companionEdition
            )
        } ?? false

        return TaiyakuBookSnapshot(
            bookTitle: book.title,
            activeEditionKey: activeEditionKey,
            activeEditionLabel: activeEdition?.label ?? activeEditionKey,
            companionEditionKey: effectiveMode == .oneEdition ? nil : companionEditionKey,
            companionEditionLabel: effectiveMode == .oneEdition ? nil : companionEdition?.label,
            selectableEditions: selectable,
            preferredViewMode: preferences.editionViewMode,
            effectiveViewMode: effectiveMode,
            hideInterlinearTranslation: preferences.hideInterlinearTranslation,
            blockIndex: safeBlock,
            blockCount: blockCount,
            chapterTitle: chapterTitle,
            pageIndex: currentPageIndex,
            pageCount: max(1, currentPageCount),
            bookProgress: progress,
            isRTL: isVertical,
            isVertical: isVertical,
            isActiveJapanese: isActiveJapanese,
            showsFuriganaToggle: showsFurigana,
            canGoBack: !backStack.isEmpty,
            hasHighlightedSentencePair: currentSentenceHighlight != nil
        )
    }

    public init(
        volumeID: String,
        book: TaiyakuBookDocument,
        editions: [Edition],
        activeEditionKey: String,
        companionEditionKey: String?,
        isOffline: Bool,
        initialLocator: BookLocator?,
        preferences: BookReaderPreferences,
        imageLoader: @escaping TaiyakuBookImageLoader
    ) {
        self.volumeID = volumeID
        self.book = book
        self.editions = editions
        self.isOffline = isOffline
        self.preferences = preferences
        self.schemeHandler = TaiyakuBookURLSchemeHandler(imageLoader: imageLoader)

        if book.editions[activeEditionKey] != nil {
            self.activeEditionKey = activeEditionKey
        } else {
            self.activeEditionKey = TaiyakuBookEngine.editionOrder(in: book).first ?? activeEditionKey
        }
        self.preferredCompanionEditionKey = companionEditionKey

        let selectable = TaiyakuBookPolicy.selectableEditions(
            from: editions,
            in: book,
            isOffline: isOffline
        )
        self.companionEditionKey = TaiyakuBookPolicy.resolvedCompanionEdition(
            activeEditionKey: self.activeEditionKey,
            preferredCompanionKey: companionEditionKey,
            selectableEditions: selectable
        )?.key

        let blocks = book.editions[self.activeEditionKey]?.blocks ?? []
        let starts = TaiyakuBookEngine.characterStarts(of: blocks)
        let startBlock: Int
        if let explicit = initialLocator?.blockIndex {
            startBlock = Self.clampBlockIndex(explicit, blockCount: blocks.count)
        } else if let progress = initialLocator?.bookProgress {
            startBlock = Self.clampBlockIndex(
                TaiyakuBookEngine.blockIndex(starts: starts, progress: progress),
                blockCount: blocks.count
            )
        } else {
            startBlock = 0
        }
        let startOffset = max(0, initialLocator?.charOffsetInBlock ?? 0)
        self.currentAnchor = TaiyakuBookAnchor(
            editionKey: self.activeEditionKey,
            blockIndex: startBlock,
            charOffsetInBlock: startOffset
        )
        super.init(nibName: nil, bundle: nil)
        rebuildActiveIndices()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var prefersStatusBarHidden: Bool {
        !isSystemChromeVisible
    }

    public override var prefersHomeIndicatorAutoHidden: Bool {
        !isSystemChromeVisible
    }

    public override func loadView() {
        let root = UIView()
        root.backgroundColor = Self.color(fromHex: preferences.theme.backgroundHex)
        self.view = root
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        configureWebView()
        applyThemeBackdrop()
        emitSnapshot()
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !isCleanedUp, view.bounds.width >= 200, view.bounds.height >= 200 else { return }
        webView.frame = view.bounds
        let metrics = resolvedViewportMetrics()
        if !hasStartedInitialLoad {
            hasStartedInitialLoad = true
            resizeDebounceState.recordApplied(metrics)
            startInitialLoad()
            return
        }
        let decision = resizeDebounceState.noteLayoutMetrics(
            metrics,
            needsExactWidth: preferences.layoutMode == .paged
        )
        if decision.shouldCapturePlace {
            needsResizePlaceCapture = true
        }
        if decision.shouldScheduleDebounce {
            voidSwipe()
            scheduleResizeStyleFlush()
        }
    }

    // MARK: - Public Controls

    public func setSystemChromeVisible(_ visible: Bool) {
        guard visible != isSystemChromeVisible else { return }
        isSystemChromeVisible = visible
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
    }

    public func applyPreferences(_ newPreferences: BookReaderPreferences) {
        let previous = preferences
        guard newPreferences != previous else { return }

        let previousEffective = effectiveViewMode()
        let previousIsVertical = isVerticalMode(effectiveMode: previousEffective)
        preferences = newPreferences

        if newPreferences.theme != previous.theme {
            applyThemeBackdrop()
        }
        if newPreferences.layoutMode != previous.layoutMode {
            updateGestureAvailability()
        }

        let editionModeChanged = newPreferences.editionViewMode != previous.editionViewMode
        if editionModeChanged {
            refreshCompanionSelection()
        }
        let nextEffective = effectiveViewMode()
        let nextIsVertical = isVerticalMode(effectiveMode: nextEffective)

        let hadHighlight = currentSentenceHighlight != nil
        if nextEffective != .compare {
            currentSentenceHighlight = nil
        }

        let needsReload = nextEffective != previousEffective
            || newPreferences.layoutMode != previous.layoutMode
            || nextIsVertical != previousIsVertical

        if needsReload {
            emitSnapshot()
            guard hasStartedInitialLoad else { return }
            reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: false)
            return
        }

        let hideTranslationChanged = newPreferences.hideInterlinearTranslation != previous.hideInterlinearTranslation
        let styleChanged = newPreferences.theme != previous.theme
            || newPreferences.fontFamily != previous.fontFamily
            || newPreferences.fontSize != previous.fontSize
            || newPreferences.lineSpacing != previous.lineSpacing
            || newPreferences.marginSize != previous.marginSize
            || newPreferences.textAlignment != previous.textAlignment
            || newPreferences.twoColumnOnWideScreens != previous.twoColumnOnWideScreens
            || newPreferences.overridePublisherColors != previous.overridePublisherColors
            || newPreferences.showFurigana != previous.showFurigana

        if !hideTranslationChanged
            && !styleChanged
            && !editionModeChanged
            && !(hadHighlight && nextEffective != .compare)
        {
            return
        }

        if hadHighlight && nextEffective != .compare && isDocumentReady {
            webView.evaluateJavaScript(
                "window.__taiyakuBookBridge && window.__taiyakuBookBridge.clearSentenceHighlight()",
                in: nil,
                in: Self.bridgeWorld,
                completionHandler: nil
            )
        }

        if hideTranslationChanged && nextEffective == .interlinear && isDocumentReady {
            let hidden = newPreferences.hideInterlinearTranslation ? "true" : "false"
            webView.evaluateJavaScript(
                "window.__taiyakuBookBridge && window.__taiyakuBookBridge.setHideTranslation(\(hidden))",
                in: nil,
                in: Self.bridgeWorld,
                completionHandler: nil
            )
        }

        emitSnapshot()
        if styleChanged && isDocumentReady {
            // Re-capture the live reading position so style changes after scrolling never snap back
            // to an earlier cached anchor inside the bridge script.
            applyStyleLive(keepsPlace: newPreferences.layoutMode == .paged)
        }
    }

    public func setEditionViewMode(_ mode: BookEditionViewMode) {
        let previousEffective = effectiveViewMode()
        preferences.editionViewMode = mode
        refreshCompanionSelection()
        let nextEffective = effectiveViewMode()

        if nextEffective != .compare {
            currentSentenceHighlight = nil
        }
        emitSnapshot()
        guard previousEffective != nextEffective || !isDocumentReady else { return }
        reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: false)
    }

    public func setHideInterlinearTranslation(_ hidden: Bool) {
        preferences.hideInterlinearTranslation = hidden
        emitSnapshot()
        guard effectiveViewMode() == .interlinear, isDocumentReady else { return }
        let flag = hidden ? "true" : "false"
        webView.evaluateJavaScript(
            "window.__taiyakuBookBridge && window.__taiyakuBookBridge.setHideTranslation(\(flag))",
            in: nil,
            in: Self.bridgeWorld,
            completionHandler: nil
        )
    }

    public func selectActiveEdition(_ editionKey: String, highlightLanding: Bool = false) {
        guard editionKey != activeEditionKey,
              book.editions[editionKey] != nil,
              selectableEditions.contains(where: { $0.key == editionKey })
        else {
            return
        }
        markUserNavigationBegan()

        let mappedBlock = TaiyakuBookEngine.counterpart(
            in: book,
            from: activeEditionKey,
            to: editionKey,
            blockIndex: currentAnchor.blockIndex
        )
        let previousCompanion = companionEditionKey
        activeEditionKey = editionKey
        rebuildActiveIndices()
        refreshCompanionSelection()
        if let nextCompanion = companionEditionKey, nextCompanion != previousCompanion {
            onCompanionEditionChange?(nextCompanion)
        }

        currentAnchor = TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: Self.clampBlockIndex(mappedBlock, blockCount: activeBlockCount),
            charOffsetInBlock: 0
        )
        currentSentenceHighlight = nil
        pendingHighlightLanding = highlightLanding
        progressReportGate.reset()
        emitSnapshot()
        reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: false)
    }

    public func selectCompanionEdition(_ editionKey: String) {
        guard editionKey != activeEditionKey,
              book.editions[editionKey] != nil,
              selectableEditions.contains(where: { $0.key == editionKey })
        else {
            return
        }
        preferredCompanionEditionKey = editionKey
        companionEditionKey = editionKey
        currentSentenceHighlight = nil
        onCompanionEditionChange?(editionKey)
        emitSnapshot()
        guard effectiveViewMode() != .oneEdition else { return }
        reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: false)
    }

    public func swapEditions() {
        guard effectiveViewMode() != .oneEdition,
              let oldCompanion = companionEditionKey,
              oldCompanion != activeEditionKey,
              book.editions[oldCompanion] != nil
        else {
            return
        }
        markUserNavigationBegan()
        let oldActive = activeEditionKey
        let mappedBlock = TaiyakuBookEngine.counterpart(
            in: book,
            from: oldActive,
            to: oldCompanion,
            blockIndex: currentAnchor.blockIndex
        )
        activeEditionKey = oldCompanion
        companionEditionKey = oldActive
        preferredCompanionEditionKey = oldActive
        rebuildActiveIndices()

        currentAnchor = TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: Self.clampBlockIndex(mappedBlock, blockCount: activeBlockCount),
            charOffsetInBlock: 0
        )
        currentSentenceHighlight = nil
        progressReportGate.reset()
        onCompanionEditionChange?(oldActive)
        emitSnapshot()
        reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: false)
    }

    public func updateBookDocument(
        _ newBook: TaiyakuBookDocument,
        editions newEditions: [Edition],
        isOffline newIsOffline: Bool
    ) {
        book = newBook
        editions = newEditions
        isOffline = newIsOffline

        if book.editions[activeEditionKey] == nil {
            let fallback = selectableEditions.first?.key ?? TaiyakuBookEngine.editionOrder(in: book).first
            if let fallback {
                activeEditionKey = fallback
            }
        }
        rebuildActiveIndices()
        refreshCompanionSelection()
        if effectiveViewMode() != .compare {
            currentSentenceHighlight = nil
        }
        currentAnchor = TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: Self.clampBlockIndex(currentAnchor.blockIndex, blockCount: activeBlockCount),
            charOffsetInBlock: currentAnchor.charOffsetInBlock
        )
        emitSnapshot()
        guard hasStartedInitialLoad else { return }
        reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: true)
    }

    public func navigateToBlock(
        _ blockIndex: Int,
        charOffset: Int = 0,
        recordBackStack: Bool = false,
        highlight: Bool = false
    ) {
        markUserNavigationBegan()
        cancelDelayedTurn()
        cancelScrollAnchorSync()
        clearSearchHighlightIfNeeded()
        if recordBackStack {
            pushBackStack(currentAnchor)
        }
        let clampedBlock = Self.clampBlockIndex(blockIndex, blockCount: activeBlockCount)
        let clampedOffset = max(0, charOffset)
        currentAnchor = TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: clampedBlock,
            charOffsetInBlock: clampedOffset
        )
        currentSentenceHighlight = nil
        progressReportGate.reset()
        emitSnapshot()

        guard isDocumentReady else {
            pendingNavigationAnchor = currentAnchor
            pendingHighlightLanding = highlight
            return
        }
        scrollToAnchor(
            currentAnchor,
            highlightLanding: highlight,
            emitProgress: !suppressNextProgressEmit
        )
        suppressNextProgressEmit = false
    }

    public func navigateBack() {
        guard let previous = backStack.popLast() else { return }
        markUserNavigationBegan()
        if previous.editionKey != activeEditionKey {
            if book.editions[previous.editionKey] != nil,
               selectableEditions.contains(where: { $0.key == previous.editionKey })
            {
                let previousCompanion = companionEditionKey
                activeEditionKey = previous.editionKey
                rebuildActiveIndices()
                refreshCompanionSelection()
                if let nextCompanion = companionEditionKey, nextCompanion != previousCompanion {
                    onCompanionEditionChange?(nextCompanion)
                }
                currentAnchor = TaiyakuBookAnchor(
                    editionKey: activeEditionKey,
                    blockIndex: Self.clampBlockIndex(previous.blockIndex, blockCount: activeBlockCount),
                    charOffsetInBlock: previous.charOffsetInBlock
                )
                currentSentenceHighlight = nil
                progressReportGate.reset()
                emitSnapshot()
                reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: false)
                return
            }
            let mappedBlock = TaiyakuBookEngine.counterpart(
                in: book,
                from: previous.editionKey,
                to: activeEditionKey,
                blockIndex: previous.blockIndex
            )
            navigateToBlock(
                mappedBlock,
                charOffset: 0,
                recordBackStack: false,
                highlight: false
            )
            return
        }
        navigateToBlock(
            previous.blockIndex,
            charOffset: previous.charOffsetInBlock,
            recordBackStack: false,
            highlight: false
        )
    }

    public func navigateToSearchHit(_ hit: TaiyakuBookSearchHit, recordBackStack: Bool = true) {
        cancelDelayedTurn()
        cancelScrollAnchorSync()
        if hit.editionKey != activeEditionKey {
            guard book.editions[hit.editionKey] != nil,
                  selectableEditions.contains(where: { $0.key == hit.editionKey })
            else {
                onNotice?("Download this edition to view this search result.")
                return
            }
            if recordBackStack {
                pushBackStack(currentAnchor)
            }
            markUserNavigationBegan()
            let previousCompanion = companionEditionKey
            activeEditionKey = hit.editionKey
            rebuildActiveIndices()
            refreshCompanionSelection()
            if let nextCompanion = companionEditionKey, nextCompanion != previousCompanion {
                onCompanionEditionChange?(nextCompanion)
            }
            currentAnchor = TaiyakuBookAnchor(
                editionKey: activeEditionKey,
                blockIndex: Self.clampBlockIndex(hit.blockIndex, blockCount: activeBlockCount),
                charOffsetInBlock: max(0, hit.utf16Start)
            )
            pendingSearchHit = hit
            hasActiveSearchHighlight = true
            progressReportGate.reset()
            emitSnapshot()
            reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: false)
            return
        }

        if recordBackStack {
            pushBackStack(currentAnchor)
        }
        markUserNavigationBegan()
        currentAnchor = TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: Self.clampBlockIndex(hit.blockIndex, blockCount: activeBlockCount),
            charOffsetInBlock: max(0, hit.utf16Start)
        )
        progressReportGate.reset()
        emitSnapshot()
        guard isDocumentReady else {
            pendingSearchHit = hit
            hasActiveSearchHighlight = true
            pendingNavigationAnchor = currentAnchor
            return
        }
        applySearchHitJS(hit, emitProgress: true)
    }

    public func clearSearchHighlight() {
        pendingSearchHit = nil
        hasActiveSearchHighlight = false
        guard isDocumentReady else { return }
        webView.evaluateJavaScript(
            "window.__taiyakuBookBridge && window.__taiyakuBookBridge.clearSearchHighlight()",
            in: nil,
            in: Self.bridgeWorld,
            completionHandler: nil
        )
    }

    public func beginScrubbing(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        markUserNavigationBegan(uptime)
    }

    public func previewScrubToBookProgress(_ progress: Double) {
        let clamped = progress.isFinite ? min(max(progress, 0.0), 1.0) : 0.0
        let target = BookScrubTarget(chapterIndex: 0, chapterProgress: clamped)
        let action = scrubCoordinator.preview(
            target: target,
            currentChapterIndex: 0,
            isChapterReady: isDocumentReady
        )
        applyScrubAction(action)
    }

    public func scrubToBookProgress(_ progress: Double, began: TimeInterval? = nil) {
        markUserNavigationBegan(began ?? ProcessInfo.processInfo.systemUptime)
        let clamped = progress.isFinite ? min(max(progress, 0.0), 1.0) : 0.0
        let target = BookScrubTarget(chapterIndex: 0, chapterProgress: clamped)
        let action = scrubCoordinator.commit(
            target: target,
            currentChapterIndex: 0,
            isChapterReady: isDocumentReady
        )
        applyScrubAction(action)
    }

    public func applyReconciledPosition(
        editionKey: String,
        blockIndex: Int?,
        bookProgress: Double?,
        landAtEnd: Bool = false
    ) {
        scrubCoordinator.reset()
        sameChapterScrubThrottleWorkItem?.cancel()
        sameChapterScrubThrottleWorkItem = nil
        cancelScrollAnchorSync()
        progressReportGate.reset()
        suppressNextProgressEmit = true

        let needsEditionSwitch = editionKey != activeEditionKey
            && book.editions[editionKey] != nil
            && selectableEditions.contains(where: { $0.key == editionKey })
        if needsEditionSwitch {
            let previousCompanion = companionEditionKey
            activeEditionKey = editionKey
            rebuildActiveIndices()
            refreshCompanionSelection()
            if let nextCompanion = companionEditionKey, nextCompanion != previousCompanion {
                onCompanionEditionChange?(nextCompanion)
            }
        }

        let targetBlock: Int
        if landAtEnd {
            targetBlock = max(0, activeBlockCount - 1)
        } else if let blockIndex {
            targetBlock = Self.clampBlockIndex(blockIndex, blockCount: activeBlockCount)
        } else if let bookProgress {
            targetBlock = Self.clampBlockIndex(
                TaiyakuBookEngine.blockIndex(starts: activeCharStarts, progress: bookProgress),
                blockCount: activeBlockCount
            )
        } else {
            targetBlock = 0
        }

        currentAnchor = TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: targetBlock,
            charOffsetInBlock: 0
        )
        emitSnapshot()
        if needsEditionSwitch || !isDocumentReady {
            reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: true)
        } else {
            scrollToAnchor(currentAnchor, highlightLanding: false, emitProgress: false)
            suppressNextProgressEmit = false
        }
    }

    public func isShowing(
        editionKey: String,
        blockIndex: Int?,
        bookProgress: Double?,
        isCompleted: Bool = false
    ) -> Bool {
        guard editionKey == activeEditionKey, isDocumentReady else { return false }
        if isCompleted {
            return isAtBookEnd()
        }
        let targetBlock: Int
        if let blockIndex {
            targetBlock = Self.clampBlockIndex(blockIndex, blockCount: activeBlockCount)
        } else if let bookProgress {
            targetBlock = Self.clampBlockIndex(
                TaiyakuBookEngine.blockIndex(starts: activeCharStarts, progress: bookProgress),
                blockCount: activeBlockCount
            )
        } else {
            targetBlock = 0
        }
        return currentAnchor.blockIndex == targetBlock
    }

    public func turnToNextPage() {
        performPageTurn(forward: true, anchor: nil, interaction: .tap)
    }

    public func turnToPreviousPage() {
        performPageTurn(forward: false, anchor: nil, interaction: .tap)
    }

    public func cleanup() {
        guard !isCleanedUp else { return }
        isCleanedUp = true
        documentGeneration &+= 1
        networkBlockTask?.cancel()
        networkBlockTask = nil
        resizeDebounceWorkItem?.cancel()
        resizeDebounceWorkItem = nil
        sameChapterScrubThrottleWorkItem?.cancel()
        sameChapterScrubThrottleWorkItem = nil
        scrollAnchorWorkItem?.cancel()
        scrollAnchorWorkItem = nil
        cancelDelayedTurn()
        schemeHandler.cancelAllTasks()
        if let webView {
            settlePageTransition(liftingCover: true)
            webView.configuration.userContentController.removeAllUserScripts()
            webView.configuration.userContentController.removeScriptMessageHandler(
                forName: TaiyakuBookHTMLGenerator.messageName,
                contentWorld: Self.bridgeWorld
            )
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.scrollView.delegate = nil
        }
    }

    // MARK: - Setup

    private func configureWebView() {
        let contentController = WKUserContentController()
        contentController.add(
            WeakScriptMessageProxy(target: self),
            contentWorld: Self.bridgeWorld,
            name: TaiyakuBookHTMLGenerator.messageName
        )
        contentController.addUserScript(
            WKUserScript(
                source: TaiyakuBookHTMLGenerator.makeBridgeScript(),
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: Self.bridgeWorld
            )
        )

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController = contentController
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: TaiyakuBookHTMLGenerator.scheme)
        configuration.allowsInlineMediaPlayback = true

        webView = WKWebView(frame: view.bounds, configuration: configuration)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.scrollView.delegate = self
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = true
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        view.addSubview(webView)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        self.tapGesture = tap

        updateGestureAvailability()
    }

    private func startInitialLoad() {
        let startGeneration = documentGeneration
        isDocumentReady = false
        networkBlockTask?.cancel()
        networkBlockTask = Task { [weak self] in
            let ruleList = await BookWebView.networkBlock()
            guard let self, !self.isCleanedUp else { return }
            if let ruleList, !self.hasNetworkBlock {
                self.webView.configuration.userContentController.add(ruleList)
                self.hasNetworkBlock = true
            }
            // Respect any reload initiated while awaiting the content rule list and read the
            // latest anchor/suppression flag so early navigation or reconciliation is preserved.
            guard self.documentGeneration == startGeneration else { return }
            self.reloadDocument(
                targetAnchor: self.currentAnchor,
                suppressProgressEmit: self.suppressNextProgressEmit
            )
        }
    }

    private func updateGestureAvailability() {
        guard let scrollView = webView?.scrollView else { return }
        let isPaged = preferences.layoutMode == .paged
        scrollView.isScrollEnabled = true
        scrollView.isPagingEnabled = isPaged
        // Without the bounce a book of one page cannot be pulled past its ends.
        scrollView.alwaysBounceHorizontal = isPaged
        // WebKit's own setting, which holds in a scrolling book as well.
        scrollView.isDirectionalLockEnabled = true
        if !isPaged {
            // WebKit switches only some of its own on again.
            for tap in switchedOffDoubleTaps.allObjects {
                tap.isEnabled = true
            }
            switchedOffDoubleTaps.removeAllObjects()
        }
    }

    private func applyThemeBackdrop() {
        let bg = Self.color(fromHex: preferences.theme.backgroundHex)
        view?.backgroundColor = bg
        webView?.backgroundColor = bg
        webView?.scrollView.backgroundColor = bg
    }

    // MARK: - Document Loading & Live Updates

    private func reloadDocument(targetAnchor: TaiyakuBookAnchor, suppressProgressEmit: Bool) {
        guard !isCleanedUp, webView != nil else { return }
        // The page that is leaving belongs to the document that goes.
        settlePageTransition(liftingCover: true)
        documentGeneration &+= 1
        lastHandledReadyGeneration = nil
        isDocumentReady = false
        currentScrollProgress = 0.0
        needsResizePlaceCapture = false
        isRelayingOut = false
        if pendingSearchHit == nil {
            hasActiveSearchHighlight = false
        }
        cancelScrollAnchorSync()
        self.suppressNextProgressEmit = suppressProgressEmit
        pendingNavigationAnchor = TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: Self.clampBlockIndex(targetAnchor.blockIndex, blockCount: activeBlockCount),
            charOffsetInBlock: max(0, targetAnchor.charOffsetInBlock)
        )
        currentAnchor = pendingNavigationAnchor!

        let host = schemeHandler.rotateHost()
        let metrics = resolvedViewportMetrics()
        resizeDebounceState.recordApplied(metrics)
        let effectiveMode = effectiveViewMode()
        let isVertical = isVerticalMode(effectiveMode: effectiveMode)
        let html = TaiyakuBookHTMLGenerator.renderDocument(
            book: book,
            mode: effectiveMode,
            activeEditionKey: activeEditionKey,
            companionEditionKey: effectiveMode == .oneEdition ? nil : companionEditionKey,
            preferences: preferences,
            viewport: metrics,
            isVertical: isVertical,
            schemeHost: host,
            hideInterlinearTranslation: preferences.hideInterlinearTranslation,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
        var versions: [String: String] = [:]
        for (key, edition) in book.editions {
            if let version = edition.imageVersion {
                versions[key] = version
            }
        }
        schemeHandler.setDocument(html: html, imageVersions: versions, host: host)
        let url = TaiyakuBookRoute.documentURL(host: host)
        currentDocumentURL = url
        webView.load(URLRequest(url: url))
    }

    private func scheduleResizeStyleFlush() {
        resizeDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isCleanedUp else { return }
            guard let metrics = self.resizeDebounceState.consumePendingFlush() else {
                // The size changed and changed back. UIKit pulls a page near the content's end inwards when
                // the view grows, and does not bring it back.
                self.returnToCurrentPage()
                return
            }
            guard self.isDocumentReady else { return }
            // In a paged book the bridge has the place of the reader's last turn or jump.
            let keepsPlace = self.preferences.layoutMode == .paged || !self.needsResizePlaceCapture
            self.needsResizePlaceCapture = false
            self.applyStyleLive(keepsPlace: keepsPlace, metricsOverride: metrics)
        }
        resizeDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func applyStyleLive(keepsPlace: Bool, metricsOverride: BookViewportMetrics? = nil) {
        let metrics = metricsOverride ?? resolvedViewportMetrics()
        let effectiveMode = effectiveViewMode()
        let isVertical = isVerticalMode(effectiveMode: effectiveMode)
        let css = TaiyakuBookHTMLGenerator.makeStyleCSS(
            mode: effectiveMode,
            preferences: preferences,
            viewport: metrics,
            isVertical: isVertical,
            hideInterlinearTranslation: preferences.hideInterlinearTranslation,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
        let expectedGeneration = documentGeneration
        let isPaged = preferences.layoutMode == .paged
        isProgrammaticScroll = true
        isRelayingOut = isPaged
        voidSwipe()
        let js = """
        window.__taiyakuBookBridge && window.__taiyakuBookBridge.applyStyle(
          \(Self.jsStringLiteral(css)),
          \(metrics.width),
          \(metrics.height),
          \(isPaged ? "true" : "false"),
          \(isVertical ? "true" : "false"),
          \(keepsPlace ? "true" : "false")
        )
        """
        relayoutGeneration &+= 1
        let relayout = relayoutGeneration
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            self.isProgrammaticScroll = false
            if case let .success(value) = result, let dict = value as? [String: Any] {
                self.updateMetrics(from: dict)
            }
            self.emitSnapshot()
            guard isPaged else { return }
            self.afterScrollViewFollows { [weak self] in
                guard let self, self.relayoutGeneration == relayout else { return }
                // A swipe can have begun since the relayout did.
                self.voidSwipe()
                self.isRelayingOut = false
                self.returnToCurrentPage()
            }
        }
    }

    // MARK: - Bridge Messaging

    private func handleScriptMessage(_ message: WKScriptMessage) {
        guard !isCleanedUp,
              message.webView === webView,
              let body = message.body as? [String: Any],
              let type = body["type"] as? String
        else {
            return
        }
        if type == "ready" {
            // bridge.prepare(...) emits a second "ready" event; handle it once per document load.
            guard lastHandledReadyGeneration != documentGeneration else { return }
            lastHandledReadyGeneration = documentGeneration
            handleDocumentReady(initialMetrics: body)
        }
    }

    private func handleDocumentReady(initialMetrics: [String: Any]) {
        guard !isCleanedUp else { return }
        let expectedGeneration = documentGeneration
        let metrics = resolvedViewportMetrics()
        let effectiveMode = effectiveViewMode()
        let isVertical = isVerticalMode(effectiveMode: effectiveMode)
        let isPaged = preferences.layoutMode == .paged
        let modeLiteral = Self.jsStringLiteral(effectiveMode.rawValue)

        updateMetrics(from: initialMetrics)
        let prepareJS = """
        window.__taiyakuBookBridge && window.__taiyakuBookBridge.prepare({
          viewportWidth: \(metrics.width),
          viewportHeight: \(metrics.height),
          isPaged: \(isPaged ? "true" : "false"),
          isVertical: \(isVertical ? "true" : "false"),
          mode: \(modeLiteral)
        })
        """
        isProgrammaticScroll = true
        webView.evaluateJavaScript(prepareJS, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            if case let .success(value) = result, let dict = value as? [String: Any] {
                self.updateMetrics(from: dict)
            }

            let target = self.pendingNavigationAnchor ?? self.currentAnchor
            self.pendingNavigationAnchor = nil
            let shouldEmit = !self.suppressNextProgressEmit
            self.suppressNextProgressEmit = false
            let highlightLanding = self.pendingHighlightLanding
            self.pendingHighlightLanding = false

            if let searchHit = self.pendingSearchHit {
                self.pendingSearchHit = nil
                self.openDocument(atSearchHit: searchHit, emitProgress: shouldEmit)
                return
            }
            self.openDocument(at: target, highlightLanding: highlightLanding, emitProgress: shouldEmit)
        }
    }

    private func openDocument(atSearchHit searchHit: TaiyakuBookSearchHit, emitProgress: Bool) {
        isDocumentReady = true
        applySearchHitJS(searchHit, emitProgress: emitProgress)
        finishOpeningDocument()
    }

    /// Scrolls the loaded document to `target`, and is ready once the scroll view stands there.
    ///
    /// The web page scrolls first and the scroll view follows with one of WebKit's next commits: a turn
    /// made before then would be undone by it.
    private func openDocument(at target: TaiyakuBookAnchor, highlightLanding: Bool, emitProgress: Bool) {
        let expectedGeneration = documentGeneration
        scrollToAnchor(target, highlightLanding: highlightLanding, emitProgress: false) { [weak self] in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            self.isProgrammaticScroll = true
            self.afterScrollViewFollows { [weak self] in
                guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
                self.isProgrammaticScroll = false
                // A place asked for while the scroll view caught up is where the document opens.
                // Either is the reader's own jump, which reports its place as on an open document.
                if let searchHit = self.pendingSearchHit {
                    self.pendingSearchHit = nil
                    self.pendingNavigationAnchor = nil
                    self.openDocument(atSearchHit: searchHit, emitProgress: true)
                    return
                }
                if let next = self.pendingNavigationAnchor {
                    self.pendingNavigationAnchor = nil
                    let highlightNext = self.pendingHighlightLanding
                    self.pendingHighlightLanding = false
                    self.openDocument(at: next, highlightLanding: highlightNext, emitProgress: true)
                    return
                }
                self.isDocumentReady = true
                self.returnToCurrentPage()
                self.currentAnchor = target
                self.emitSnapshot()
                if emitProgress {
                    self.emitProgressUpdate()
                }
                self.finishOpeningDocument()
            }
        }
    }

    private func finishOpeningDocument() {
        notifyFirstContentReadyIfNeeded()
        if let pending = scrubCoordinator.chapterDidBecomeReady(loadedChapterIndex: 0) {
            applyScrubAction(pending)
        }
    }

    /// Runs `action` once the scroll view stands at the page that the web page has scrolled to, or after
    /// `Self.scrollFollowWait` when that takes longer.
    private func afterScrollViewFollows(_ action: @escaping @MainActor () -> Void) {
        let expectedGeneration = documentGeneration
        let deadline = ProcessInfo.processInfo.systemUptime + Self.scrollFollowWait
        func check() {
            webView.afterPaintCommit(fallbackWorld: Self.bridgeWorld) { [weak self] in
                guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
                if self.scrollViewStandsAtCurrentPage || ProcessInfo.processInfo.systemUptime >= deadline {
                    action()
                } else {
                    check()
                }
            }
        }
        check()
    }

    /// Whether the scroll view has reached `currentPageIndex`. Only pages are told apart: a scrolling
    /// document has none, and counts as there.
    private var scrollViewStandsAtCurrentPage: Bool {
        guard preferences.layoutMode == .paged else { return true }
        let distance = webView.scrollView.contentOffset.x - pagedOffsetX(forPage: currentPageIndex)
        return abs(distance) < max(1, webView.bounds.width) / 2
    }

    /// The width of all the pages. The scroll view takes the web page's width a few frames after the reader
    /// has the page count, so until then the count says more.
    private var pagedContentWidth: Double {
        let width = max(1.0, Double(webView.bounds.width))
        return max(Double(webView.scrollView.contentSize.width), Double(currentPageCount) * width)
    }

    private func notifyFirstContentReadyIfNeeded() {
        guard !hasReportedFirstContentReady else { return }
        hasReportedFirstContentReady = true
        onFirstContentReady?()
    }

    private func scrollToAnchor(
        _ anchor: TaiyakuBookAnchor,
        highlightLanding: Bool,
        emitProgress: Bool,
        completion: (() -> Void)? = nil
    ) {
        let expectedGeneration = documentGeneration
        let escapedEdition = Self.jsStringLiteral(anchor.editionKey)
        let js = "window.__taiyakuBookBridge && window.__taiyakuBookBridge.scrollToBlock(\(anchor.blockIndex), \(anchor.charOffsetInBlock), { editionKey: \(escapedEdition) })"
        isProgrammaticScroll = true
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            self.isProgrammaticScroll = false
            if case let .success(value) = result, let dict = value as? [String: Any] {
                self.updateMetrics(from: dict)
            }
            if highlightLanding {
                self.highlightLandingSentence(in: anchor.blockIndex)
            }
            self.currentAnchor = anchor
            self.emitSnapshot()
            if emitProgress {
                self.emitProgressUpdate()
            }
            completion?()
        }
    }

    private func highlightLandingSentence(in blockIndex: Int) {
        guard let blocks = book.editions[activeEditionKey]?.blocks,
              blockIndex >= 0,
              blockIndex < blocks.count,
              !blocks[blockIndex].sentences.isEmpty,
              blockIndex < activeSentenceStarts.count
        else {
            return
        }
        let sentenceIndex = activeSentenceStarts[blockIndex]
        highlightSentencePair(editionKey: activeEditionKey, sentenceIndex: sentenceIndex)
    }

    private func applySearchHitJS(_ hit: TaiyakuBookSearchHit, emitProgress: Bool) {
        let expectedGeneration = documentGeneration
        hasActiveSearchHighlight = true
        let edition = Self.jsStringLiteral(hit.editionKey)
        // One call scrolls and reads the place. Between two calls, an offset the scroll view was still reporting
        // can put the page back for a moment, and that place would be saved (O982).
        let js = """
        (function () {
          var bridge = window.__taiyakuBookBridge;
          if (!bridge) { return null; }
          bridge.highlightSearchMatch(\(edition), \(hit.blockIndex), \(hit.utf16Start), \(hit.utf16End));
          return bridge.savePlace();
        })()
        """
        isProgrammaticScroll = true
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            self.isProgrammaticScroll = false
            self.adoptAnchor(from: result, emitProgress: emitProgress)
        }
    }

    /// Reads the anchor of `pageOverride`, the page the reader has just turned to, or of the page on screen.
    ///
    /// WebKit hands the web page a new scroll offset some time after the scroll view takes it. The page
    /// number that comes back with a turn's anchor can therefore be that of the page before, and taking it
    /// would undo the turn.
    private func syncAnchorFromWebView(pageOverride: Int? = nil, emitProgress: Bool) {
        guard isDocumentReady, !isCleanedUp else { return }
        let expectedGeneration = documentGeneration
        let js = pageOverride.map {
            "window.__taiyakuBookBridge && window.__taiyakuBookBridge.savePlace(\($0))"
        } ?? "window.__taiyakuBookBridge && window.__taiyakuBookBridge.savePlace()"
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            // A later turn has a sync of its own on the way.
            if let pageOverride, self.currentPageIndex != pageOverride { return }
            self.adoptAnchor(from: result, keepingPage: pageOverride, emitProgress: emitProgress)
        }
    }

    /// Makes the bridge's `savePlace` answer the current place, in the active edition's blocks.
    ///
    /// - Parameter keepingPage: The page a turn has set, as the answer can carry the number of the page before.
    private func adoptAnchor(from result: Result<Any, any Error>, keepingPage: Int? = nil, emitProgress: Bool) {
        guard isDocumentReady else { return }
        if case let .success(value) = result, let dict = value as? [String: Any] {
            updateMetrics(from: dict)
            if let keepingPage {
                currentPageIndex = min(keepingPage, currentPageCount - 1)
            }
            let rawBlock = (dict["blockIndex"] as? NSNumber)?.intValue ?? currentAnchor.blockIndex
            let rawOffset = (dict["charOffsetInBlock"] as? NSNumber)?.intValue ?? 0
            let returnedEdition = (dict["editionKey"] as? String) ?? activeEditionKey
            let canonicalBlock: Int
            let canonicalOffset: Int
            if returnedEdition == activeEditionKey {
                canonicalBlock = Self.clampBlockIndex(rawBlock, blockCount: activeBlockCount)
                canonicalOffset = max(0, rawOffset)
            } else {
                canonicalBlock = Self.clampBlockIndex(
                    TaiyakuBookEngine.counterpart(
                        in: book,
                        from: returnedEdition,
                        to: activeEditionKey,
                        blockIndex: rawBlock
                    ),
                    blockCount: activeBlockCount
                )
                canonicalOffset = 0
            }
            currentAnchor = TaiyakuBookAnchor(
                editionKey: activeEditionKey,
                blockIndex: canonicalBlock,
                charOffsetInBlock: canonicalOffset
            )
        }
        emitSnapshot()
        if emitProgress {
            emitProgressUpdate()
        }
    }

    // MARK: - Paging & Scrubbing

    private func applyScrubAction(_ action: BookScrubAction) {
        switch action {
        case let .jumpInCurrentChapter(progress, emitProgress):
            sameChapterScrubThrottleWorkItem?.cancel()
            sameChapterScrubThrottleWorkItem = nil
            let block = Self.clampBlockIndex(
                TaiyakuBookEngine.blockIndex(starts: activeCharStarts, progress: progress),
                blockCount: activeBlockCount
            )
            currentAnchor = TaiyakuBookAnchor(
                editionKey: activeEditionKey,
                blockIndex: block,
                charOffsetInBlock: 0
            )
            if emitProgress {
                progressReportGate.reset()
            }
            scrollToAnchor(currentAnchor, highlightLanding: false, emitProgress: emitProgress)

        case let .throttleSameChapter(delay):
            sameChapterScrubThrottleWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isCleanedUp else { return }
                if let flushed = self.scrubCoordinator.flushThrottledPreview(
                    currentChapterIndex: 0,
                    isChapterReady: self.isDocumentReady
                ) {
                    self.applyScrubAction(flushed)
                }
            }
            sameChapterScrubThrottleWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)

        case .loadChapter, .deferUntilReady:
            break
        }
    }

    private func performPageTurn(
        forward: Bool,
        anchor: VolumeBoundaryAnchor?,
        interaction: VolumeBoundaryInteraction,
        beganUptime: TimeInterval? = nil
    ) {
        guard isDocumentReady, !isCleanedUp else { return }
        let isVertical = isVerticalMode()
        let scrollView = webView.scrollView

        if preferences.layoutMode == .paged {
            // Until a relayout or a jump has put the book at its place, there is no page to turn from. A turn's
            // offset would mix the new width with the old pages, and the relayout would take the place from it.
            guard !isOffsetUnsettled else { return }
            let targetPage = forward ? currentPageIndex + 1 : currentPageIndex - 1
            if targetPage < 0 || targetPage >= currentPageCount {
                // No page follows, so the turn that is still on its way is left to finish.
                onReachVolumeBoundary?(forward ? .next : .previous, anchor, interaction)
                return
            }
            settlePageTransition()
            markUserNavigationBegan(beganUptime ?? ProcessInfo.processInfo.systemUptime)
            let targetOffset = CGPoint(x: pagedOffsetX(forPage: targetPage), y: 0)
            let transition = UIAccessibility.isReduceMotionEnabled ? .instant : preferences.pageTransition
            currentPageIndex = targetPage

            showPage(at: targetOffset, with: transition)
            // The next turn can cut this one's animation short, so its place is not left for the end of it.
            syncAnchorFromWebView(pageOverride: targetPage, emitProgress: true)
            return
        }

        // Scroll mode page-step along the active reading axis.
        settlePageTransition()
        if isVertical {
            let width = max(120.0, Double(webView.bounds.width))
            let step = width * 0.88
            let maxX = max(0.0, Double(scrollView.contentSize.width) - Double(webView.bounds.width))
            let currentX = Double(scrollView.contentOffset.x)
            let targetX = forward ? max(0.0, currentX - step) : min(maxX, currentX + step)
            if abs(targetX - currentX) < 1.0 {
                onReachVolumeBoundary?(forward ? .next : .previous, anchor, interaction)
                return
            }
            markUserNavigationBegan(beganUptime ?? ProcessInfo.processInfo.systemUptime)
            isProgrammaticScroll = true
            scrollView.setContentOffset(CGPoint(x: targetX, y: 0), animated: !UIAccessibility.isReduceMotionEnabled)
            scheduleScrollAnchorSync(after: 0.25)
        } else {
            let height = max(120.0, Double(webView.bounds.height))
            let step = height * 0.88
            let maxY = max(0.0, Double(scrollView.contentSize.height) - Double(webView.bounds.height))
            let currentY = Double(scrollView.contentOffset.y)
            let targetY = forward ? min(maxY, currentY + step) : max(0.0, currentY - step)
            if abs(targetY - currentY) < 1.0 {
                onReachVolumeBoundary?(forward ? .next : .previous, anchor, interaction)
                return
            }
            markUserNavigationBegan(beganUptime ?? ProcessInfo.processInfo.systemUptime)
            isProgrammaticScroll = true
            scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: !UIAccessibility.isReduceMotionEnabled)
            scheduleScrollAnchorSync(after: 0.25)
        }
    }

    private func beginPageTransition() -> UInt64 {
        pageTransitionGeneration &+= 1
        isPageTransitioning = true
        return pageTransitionGeneration
    }

    private func endPageTransition(_ generation: UInt64) {
        guard generation == pageTransitionGeneration else { return }
        isPageTransitioning = false
        leavingPageCover = nil
    }

    /// Puts the page that is still moving where it is going, so that the next turn starts at once.
    ///
    /// A cover that still waits for WebKit's paint stays, for the next turn to move on under it, unless
    /// `liftingCover` takes it down as well.
    private func settlePageTransition(liftingCover: Bool = false) {
        if liftingCover {
            pageCoverGeneration &+= 1
            pageCover?.removeFromSuperview()
            pageCover = nil
        }
        guard isPageTransitioning else { return }
        let leaving = leavingPageCover
        endPageTransition(pageTransitionGeneration)
        pageTransitionGeneration &+= 1
        webView.layer.removeAllAnimations()
        webView.transform = .identity
        leaving?.layer.removeAllAnimations()
        leaving?.removeFromSuperview()
    }

    /// Moves to `targetOffset` under a cover of what is on screen, and brings the new page in with
    /// `transition` once WebKit has painted it.
    ///
    /// The scroll view takes the offset at once, and WebKit has painted only a little way past the old
    /// viewport: shown straight away, most of the new page is blank for a moment, and a page animated out
    /// by its offset goes blank as soon as WebKit drops it.
    private func showPage(at targetOffset: CGPoint, with transition: BookPageTransition) {
        let scrollView = webView.scrollView
        let cover = layPageCover()
        // A cover that has stood through several turns shows a page further off than one page. It still
        // leaves by one page's width, so that the new page follows it edge to edge.
        let width = webView.bounds.width
        let distance = min(max(targetOffset.x - pageCoverOffsetX, -width), width)
        let generation = beginPageTransition()
        // A scroll view still running to a swipe's page would carry this one along.
        if scrollView.isDecelerating {
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        }
        scrollView.setContentOffset(targetOffset, animated: false)
        pageCoverGeneration &+= 1
        let coverGeneration = pageCoverGeneration
        let bringPageIn: @MainActor () -> Void = { [weak self] in
            guard let self, self.pageCoverGeneration == coverGeneration else { return }
            self.pageCover = nil
            // Turns that end at the page the cover shows have nothing to bring in.
            guard let cover, transition != .instant, distance != 0 else {
                cover?.removeFromSuperview()
                self.endPageTransition(generation)
                return
            }
            self.leavingPageCover = cover
            let isSlide = transition == .slide
            if isSlide {
                self.webView.transform = CGAffineTransform(translationX: distance, y: 0)
            }
            let changes = {
                if isSlide {
                    cover.transform = CGAffineTransform(translationX: -distance, y: 0)
                    self.webView.transform = .identity
                } else {
                    cover.alpha = 0
                }
            }
            let completion: (Bool) -> Void = { [weak self] _ in
                cover.removeFromSuperview()
                self?.endPageTransition(generation)
            }
            // Without `.allowUserInteraction` UIKit gives a web view that slides no touches, and the next tap
            // or swipe is lost.
            UIView.animate(
                withDuration: isSlide ? 0.24 : 0.2,
                delay: 0,
                options: [.curveEaseOut, .allowUserInteraction],
                animations: changes,
                completion: completion
            )
        }
        afterPaint(ofPage: currentPageIndex, bringPageIn)
    }

    /// Runs `action` once WebKit has painted `page`, or after `paintWait` when that takes longer.
    ///
    /// The web page learns of a new scroll offset only when the transaction that moved the scroll view
    /// commits, and a paint asked for before then comes back without the new page. So each paint is asked
    /// for together with the page that the web page stands at, and counts only when that is `page`. The
    /// first question goes alone: a paint asked for that early would only hold up the one that matters.
    private func afterPaint(ofPage page: Int, _ action: @escaping @MainActor () -> Void) {
        @MainActor
        final class Wait {
            var isOver = false
        }
        let wait = Wait()
        let finish: @MainActor () -> Void = {
            guard !wait.isOver else { return }
            wait.isOver = true
            action()
        }
        let paintWait = paintWait
        let deadline = ProcessInfo.processInfo.systemUptime + paintWait
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(paintWait))
            finish()
        }

        let expectedGeneration = documentGeneration
        let coverGeneration = pageCoverGeneration
        func ask(alsoForPaint: Bool) {
            @MainActor
            final class Round {
                var isAtPage: Bool?
                var isPainted = false
            }
            let round = Round()
            webView.evaluateJavaScript(
                "window.__taiyakuBookBridge && window.__taiyakuBookBridge.pageOnScreen()",
                in: nil,
                in: Self.bridgeWorld
            ) { result in
                guard !wait.isOver else { return }
                // The page of a later turn, or of another document, is not one that this wait will see.
                guard !self.isCleanedUp,
                      self.documentGeneration == expectedGeneration,
                      self.pageCoverGeneration == coverGeneration
                else {
                    finish()
                    return
                }
                // A page that cannot say where it stands is taken to be there, as the scroll view is.
                let isAtPage: Bool
                if case let .success(value) = result, let onScreen = (value as? NSNumber)?.intValue {
                    isAtPage = onScreen == page
                } else {
                    isAtPage = true
                }
                round.isAtPage = isAtPage
                if !alsoForPaint {
                    ask(alsoForPaint: true)
                } else if round.isPainted {
                    isAtPage ? finish() : ask(alsoForPaint: true)
                }
            }
            guard alsoForPaint else { return }
            let remaining = max(1, Int((deadline - ProcessInfo.processInfo.systemUptime) * 1_000))
            webView.afterPaintCommit(fallbackWorld: Self.bridgeWorld, timeoutMilliseconds: remaining) {
                // A paint without the page is followed by the next question, so that a page which never
                // comes is asked for once a paint and no faster.
                round.isPainted = true
                guard !wait.isOver, let isAtPage = round.isAtPage else { return }
                isAtPage ? finish() : ask(alsoForPaint: true)
            }
        }
        ask(alsoForPaint: false)
    }

    /// Lays what is on screen over the web view, or keeps the cover of a turn that WebKit has not painted
    /// yet: a new one would show that turn's blank page.
    private func layPageCover() -> UIView? {
        if let pageCover { return pageCover }
        guard let cover = webView.snapshotView(afterScreenUpdates: false) else { return nil }
        cover.frame = webView.frame
        cover.backgroundColor = view.backgroundColor
        cover.isOpaque = true
        cover.isUserInteractionEnabled = false
        view.addSubview(cover)
        pageCover = cover
        pageCoverOffsetX = webView.scrollView.contentOffset.x
        return cover
    }

    // MARK: - Tap & Gesture Handling

    /// Runs as a finger comes down, before the touch can become a tap or a swipe.
    ///
    /// WebKit takes two quick taps for a double tap. Where that finds nothing to magnify, WebKit centres the
    /// tapped point in an animation during which UIKit gives the app no touch: `keepAtAPage` holds the page, but
    /// the next tap is lost. WebKit switches some of its recognisers on again with each paint, so every touch
    /// switches them off.
    private func prepareForTouch() {
        didTouchStopAPage = false
        guard preferences.layoutMode == .paged else { return }
        let scrollView = webView.scrollView
        // While the offset is unsettled it is no page's place, though no page is in flight.
        didTouchStopAPage = !isPageTransitioning && !isOffsetUnsettled && BookPagedRest.isCaughtInFlight(
            offsetX: Double(scrollView.contentOffset.x),
            viewportWidth: max(1.0, Double(webView.bounds.width)),
            contentWidth: pagedContentWidth
        )
        for view in [scrollView] + scrollView.subviews {
            for case let tap as UITapGestureRecognizer in view.gestureRecognizers ?? []
            where tap.numberOfTapsRequired == 2 && tap.numberOfTouchesRequired == 1 && tap.isEnabled {
                tap.isEnabled = false
                switchedOffDoubleTaps.add(tap)
            }
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, !isCleanedUp, isDocumentReady else { return }
        // Stopping the page is all that such a touch is for.
        guard !didTouchStopAPage else { return }
        let viewPoint = gesture.location(in: view)
        let webPoint = gesture.location(in: webView)
        let timestampMs = Int((ProcessInfo.processInfo.systemUptime * 1_000.0).rounded())
        let expectedGeneration = documentGeneration
        let js = "window.__taiyakuBookBridge && window.__taiyakuBookBridge.handleTapAt(\(webPoint.x), \(webPoint.y))"

        let tapUptime = ProcessInfo.processInfo.systemUptime
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            // One touch can end as a swipe and as a tap: a tap may move 45 points, and a flick need not go
            // that far. The swipe has turned the page, and the tap would turn it again.
            if let turn = self.lastSwipeTurn, abs(tapUptime - turn) <= Self.oneTouchWindow { return }
            let payload: [String: Any]
            if case let .success(value) = result, let dict = value as? [String: Any] {
                payload = dict
            } else {
                payload = ["kind": "page"]
            }
            self.routeTapPayload(payload, at: viewPoint, timestampMs: timestampMs)
        }
    }

    private func routeTapPayload(_ payload: [String: Any], at viewPoint: CGPoint, timestampMs: Int) {
        cancelDelayedTurn()
        let tapPoint = TaiyakuBookTapPoint(x: Double(viewPoint.x), y: Double(viewPoint.y))
        let hit = parseTapHit(payload)
        let sentenceRef: TaiyakuBookSentenceRef?
        if case let .sentence(editionKey, _, sentenceIndex) = hit {
            sentenceRef = TaiyakuBookSentenceRef(editionKey: editionKey, sentenceIndex: sentenceIndex)
        } else {
            sentenceRef = nil
        }

        let effectiveMode = effectiveViewMode()
        let context = TaiyakuBookTapContext(
            location: tapPoint,
            viewportWidth: Double(view.bounds.width),
            timestampMs: timestampMs,
            mode: effectiveMode,
            layoutMode: preferences.layoutMode,
            isRTL: isVerticalMode(effectiveMode: effectiveMode),
            hasHighlightedSentencePair: currentSentenceHighlight != nil,
            highlightedSentence: currentSentenceHighlight,
            hideInterlinearTranslation: preferences.hideInterlinearTranslation,
            hit: hit,
            priorTap: priorTap
        )
        let decision = TaiyakuBookTapRouter.decide(context)
        priorTap = TaiyakuBookPriorTap(location: tapPoint, timestampMs: timestampMs, sentence: sentenceRef)

        let anchor = VolumeBoundaryAnchor(
            normalizedX: Double(viewPoint.x / max(1, view.bounds.width)),
            normalizedY: Double(viewPoint.y / max(1, view.bounds.height))
        )

        let tapUptime = Double(timestampMs) / 1_000.0
        switch decision {
        case let .turnPage(forward):
            performPageTurn(forward: forward, anchor: anchor, interaction: .tap, beganUptime: tapUptime)

        case let .delayedTurnPage(forward):
            // By the time the turn is made, the relayout or jump that the tap came in can be over.
            guard !isOffsetUnsettled else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isCleanedUp else { return }
                self.pendingDelayedTurnWorkItem = nil
                self.performPageTurn(forward: forward, anchor: anchor, interaction: .tap, beganUptime: tapUptime)
            }
            pendingDelayedTurnWorkItem = work
            let delay = Double(TaiyakuBookTapRouter.tapDisambiguationDelayMs) / 1_000.0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)

        case .toggleHUD:
            onToggleHUD?()

        case let .followInternalLink(editionKey, blockIndex, isNote):
            if isNote {
                onOpenFootnote?(editionKey, blockIndex)
            } else if editionKey != activeEditionKey {
                let mapped = TaiyakuBookEngine.blockSpan(
                    in: book,
                    from: editionKey,
                    to: activeEditionKey,
                    blockIndex: blockIndex
                )
                if !mapped.isEmpty {
                    navigateToBlock(mapped.lowerBound, charOffset: 0, recordBackStack: true, highlight: true)
                } else if book.editions[editionKey] != nil,
                          selectableEditions.contains(where: { $0.key == editionKey })
                {
                    markUserNavigationBegan(tapUptime)
                    cancelScrollAnchorSync()
                    clearSearchHighlightIfNeeded()
                    pushBackStack(currentAnchor)
                    let previousCompanion = companionEditionKey
                    activeEditionKey = editionKey
                    rebuildActiveIndices()
                    refreshCompanionSelection()
                    if let nextCompanion = companionEditionKey, nextCompanion != previousCompanion {
                        onCompanionEditionChange?(nextCompanion)
                    }
                    currentAnchor = TaiyakuBookAnchor(
                        editionKey: activeEditionKey,
                        blockIndex: Self.clampBlockIndex(blockIndex, blockCount: activeBlockCount),
                        charOffsetInBlock: 0
                    )
                    currentSentenceHighlight = nil
                    pendingHighlightLanding = true
                    progressReportGate.reset()
                    emitSnapshot()
                    reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: false)
                } else {
                    onNotice?("Download this edition to follow this link.")
                }
            } else {
                navigateToBlock(blockIndex, charOffset: 0, recordBackStack: true, highlight: true)
            }

        case .openExternalURL:
            // External <a href> activations are forwarded once from WKNavigationDelegate.decidePolicyFor
            // so pointer taps do not open twice while keyboard and VoiceOver activations still work.
            break

        case let .openFigure(editionKey, imageIndex, alt):
            onOpenFigure?(editionKey, imageIndex, alt)

        case let .toggleInterlinearReveal(sentenceIndex):
            webView.evaluateJavaScript(
                "window.__taiyakuBookBridge && window.__taiyakuBookBridge.toggleInterlinearReveal(\(sentenceIndex))",
                in: nil,
                in: Self.bridgeWorld,
                completionHandler: nil
            )

        case let .highlightSentencePair(editionKey, sentenceIndex):
            highlightSentencePair(editionKey: editionKey, sentenceIndex: sentenceIndex)

        case .clearSentenceHighlight:
            clearSentenceHighlight()

        case .none:
            break
        }
    }

    private func parseTapHit(_ payload: [String: Any]) -> TaiyakuBookTapHit {
        let kind = (payload["kind"] as? String) ?? "page"
        switch kind {
        case "interlinear":
            if let sentenceIndex = (payload["sentenceIndex"] as? NSNumber)?.intValue {
                let isHidden = (payload["hidden"] as? Bool) ?? false
                return .interlinear(sentenceIndex: sentenceIndex, isHidden: isHidden)
            }
            return .page(hasSelection: false)

        case "link":
            if let rawURL = payload["url"] as? String,
               !rawURL.isEmpty,
               let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return .linkExternal(url)
            }
            if let blockIndex = (payload["block"] as? NSNumber)?.intValue, blockIndex >= 0 {
                let editionKey = (payload["edition"] as? String) ?? activeEditionKey
                let isNote = (payload["isNote"] as? Bool) ?? false
                return .linkInternal(editionKey: editionKey, blockIndex: blockIndex, isNote: isNote)
            }
            return .page(hasSelection: false)

        case "image":
            if let src = payload["src"] as? String,
               let url = URL(string: src),
               case let .image(editionKey, imageIndex) = TaiyakuBookRoute.parse(url)
            {
                let alt = (payload["alt"] as? String) ?? ""
                let isFullPage = (payload["isFullPage"] as? Bool) ?? false
                return .image(editionKey: editionKey, imageIndex: imageIndex, alt: alt, isFullPage: isFullPage)
            }
            return .page(hasSelection: false)

        case "sentence":
            if let sentenceIndex = (payload["sentenceIndex"] as? NSNumber)?.intValue {
                let blockIndex = (payload["blockIndex"] as? NSNumber)?.intValue ?? currentAnchor.blockIndex
                let editionKey = (payload["edition"] as? String) ?? activeEditionKey
                return .sentence(editionKey: editionKey, blockIndex: blockIndex, sentenceIndex: sentenceIndex)
            }
            return .page(hasSelection: false)

        default:
            let hasSelection = (payload["hasSelection"] as? Bool) ?? false
            return .page(hasSelection: hasSelection)
        }
    }

    private func highlightSentencePair(editionKey: String, sentenceIndex: Int) {
        let targetEdition = (editionKey == activeEditionKey) ? companionEditionKey : activeEditionKey
        let targetRange: Range<Int>
        if let targetEdition {
            targetRange = TaiyakuBookEngine.sentenceSpan(
                in: book,
                from: editionKey,
                to: targetEdition,
                sentenceIndex: sentenceIndex
            )
        } else {
            targetRange = 0..<0
        }
        let sourceLiteral = Self.jsStringLiteral(editionKey)
        let targetLiteral = targetEdition.map(Self.jsStringLiteral) ?? "null"
        let js = "window.__taiyakuBookBridge && window.__taiyakuBookBridge.highlightSentencePair(\(sourceLiteral), \(sentenceIndex), \(targetLiteral), \(targetRange.lowerBound), \(targetRange.upperBound))"
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld, completionHandler: nil)
        currentSentenceHighlight = TaiyakuBookSentenceRef(editionKey: editionKey, sentenceIndex: sentenceIndex)
        emitSnapshot()
    }

    private func clearSentenceHighlight() {
        webView.evaluateJavaScript(
            "window.__taiyakuBookBridge && window.__taiyakuBookBridge.clearSentenceHighlight()",
            in: nil,
            in: Self.bridgeWorld,
            completionHandler: nil
        )
        currentSentenceHighlight = nil
        emitSnapshot()
    }

    /// The end of a finger's drag on a paged book, with the scroll view about to run to `targetOffsetX`.
    ///
    /// The page counts as turned here and not once it is at rest: a tap that comes during the run turns the
    /// page after it, and a book closed during the run opens at it.
    private func pagedDragWillEnd(offsetX: CGFloat, velocityX: CGFloat, targetOffsetX: CGFloat, fingerAt: CGPoint) {
        guard !isCleanedUp, isDocumentReady, preferences.layoutMode == .paged, !isOffsetUnsettled,
              swipe != .overtaken
        else {
            return
        }
        // UIKit has a pull past an end run to that end, so this holds for pulls as well. From a page out of reach
        // `fingerScrollDidRest` takes the scroll view back.
        guard isInReachOfASwipe(offsetX: targetOffsetX) else { return }
        if let isNext = BookPagedRest.pullPastEnd(
            offsetX: Double(offsetX),
            velocityX: Double(velocityX),
            viewportWidth: max(1.0, Double(webView.bounds.width)),
            contentWidth: pagedContentWidth,
            isRTL: isVerticalMode()
        ) {
            lastSwipeTurn = ProcessInfo.processInfo.systemUptime
            let anchor = VolumeBoundaryAnchor(
                normalizedX: Double(fingerAt.x / max(1, view.bounds.width)),
                normalizedY: Double(fingerAt.y / max(1, view.bounds.height))
            )
            onReachVolumeBoundary?(isNext ? .next : .previous, anchor, .swipe)
            return
        }
        let page = pagedPageIndex(atOffsetX: targetOffsetX)
        if page != currentPageIndex {
            lastSwipeTurn = ProcessInfo.processInfo.systemUptime
            if let earlyDragBegan {
                markUserNavigationBegan(earlyDragBegan)
            }
        }
        restOnPagedPage(page)
    }

    /// Takes `page` as the page the book is at, when a swipe has turned to it.
    private func restOnPagedPage(_ page: Int) {
        guard page != currentPageIndex else { return }
        currentPageIndex = page
        syncAnchorFromWebView(pageOverride: page, emitProgress: true)
    }

    private func isInReachOfASwipe(offsetX: CGFloat) -> Bool {
        BookPagedRest.isInReachOfASwipe(page: pagedPageIndex(atOffsetX: offsetX), currentPage: currentPageIndex)
    }

    /// How a swipe stands, from the start of its drag until the scroll view is at rest.
    private enum Swipe {
        case over
        case underWay
        /// A relayout has begun since the drag did. The swipe turns no page from here on.
        case overtaken
    }

    /// Voids a swipe that a relayout overtakes, be it still a drag or already a run: the book stays at the
    /// reader's page, and the relayout puts the scroll view there, which ends a run.
    ///
    /// After a relayout UIKit resumes the drag of a finger that is still down, at the offset the drag had in the
    /// old layout. In the new one that is another page's place, often many pages away, where the book would
    /// stand until the lift. Switching the pan recogniser off ends the drag, and the finger begins no other
    /// before it is lifted. UIKit tells of that end from inside the call and names a page as at any lift;
    /// `overtaken` has the reader pass over it. UIKit is not asked whether a finger drags: at a relayout's end
    /// it can say no of a drag that it resumes.
    private func voidSwipe() {
        guard preferences.layoutMode == .paged else { return }
        if swipe == .underWay {
            swipe = .overtaken
        }
        let pan = webView.scrollView.panGestureRecognizer
        guard pan.isEnabled else { return }
        pan.isEnabled = false
        pan.isEnabled = true
    }

    /// Whether a paged book's scroll offset says nothing, for the moment, about the page the book is at.
    ///
    /// So it is while the web page is asked for a place, and from a new width of the view until the pages are
    /// laid out for it and the scroll view has followed. The offsets in between are no page's place, and
    /// taking one for a page would lose the reader's own before the web page has noted it. The width is
    /// compared because UIKit can move the scroll view before `viewDidLayoutSubviews` tells of the new size.
    private var isOffsetUnsettled: Bool {
        if isProgrammaticScroll || isRelayingOut { return true }
        guard let laidOut = resizeDebounceState.lastAppliedMetrics else { return true }
        return abs(laidOut.width - Double(webView.bounds.width)) > 1
    }

    /// Keeps a paged book at a page: a move of the scroll view that `BookPagedRest` does not let stand is put
    /// back in the call that tells of it, which also ends the animation it belongs to.
    ///
    /// WebKit scrolls the book by itself, as when it brings a double-tapped paragraph to the middle, and
    /// would leave it between two pages.
    private func keepAtAPage(_ scrollView: UIScrollView) {
        guard !isCleanedUp, isDocumentReady, !isCorrectingOffset, !isOffsetUnsettled else { return }
        isCorrectingOffset = true
        defer { isCorrectingOffset = false }
        // The content is as tall as the view, and the scroll view bounces that way all the same.
        if scrollView.contentOffset.y != 0 {
            scrollView.contentOffset.y = 0
        }
        let action = BookPagedRest.action(
            offsetX: Double(scrollView.contentOffset.x),
            viewportWidth: max(1.0, Double(webView.bounds.width)),
            contentWidth: pagedContentWidth,
            currentPage: currentPageIndex,
            pageCount: currentPageCount,
            isRTL: isVerticalMode(),
            isDragging: isMovedByFinger(scrollView),
            isDecelerating: scrollView.isDecelerating,
            isTurningByTap: isPageTransitioning
        )
        switch action {
        case .leave:
            break
        case let .putBack(toX: x), let .stop(atX: x):
            scrollView.setContentOffset(CGPoint(x: x, y: 0), animated: false)
        }
    }

    /// `isDragging` alone does not say so: it stays set while the scroll view runs on after the finger's lift.
    private func isMovedByFinger(_ scrollView: UIScrollView) -> Bool {
        scrollView.isDragging && !scrollView.isDecelerating
    }

    /// Puts the scroll view at the reader's page once its offset is settled again, unless a finger moves it.
    ///
    /// Nothing is put back while the offset is unsettled, and a scroll view that something moved in that
    /// time tells of no further move that could be.
    private func returnToCurrentPage() {
        guard preferences.layoutMode == .paged, isDocumentReady, !isOffsetUnsettled else { return }
        let scrollView = webView.scrollView
        guard !isMovedByFinger(scrollView) else { return }
        isCorrectingOffset = true
        defer { isCorrectingOffset = false }
        scrollView.setContentOffset(CGPoint(x: pagedOffsetX(forPage: currentPageIndex), y: 0), animated: false)
        // After a change of size UIKit can go on counting a swipe's page from where the scroll view stood
        // before it, many pages away. Switching paging off and on has it count from here.
        scrollView.isPagingEnabled = false
        scrollView.isPagingEnabled = true
    }

    private func pagedOffsetX(forPage page: Int) -> CGFloat {
        CGFloat(BookChapterBoundaryDetector.contentOffsetX(
            forPage: page,
            viewportWidth: max(1.0, Double(webView.bounds.width)),
            contentWidth: pagedContentWidth,
            pageCount: currentPageCount,
            isRTL: isVerticalMode()
        ))
    }

    private func pagedPageIndex(atOffsetX offsetX: CGFloat) -> Int {
        BookChapterBoundaryDetector.pageIndex(
            forOffsetX: Double(offsetX),
            viewportWidth: max(1.0, Double(webView.bounds.width)),
            contentWidth: pagedContentWidth,
            pageCount: currentPageCount,
            isRTL: isVerticalMode()
        )
    }

    // MARK: - Helpers

    private var selectableEditions: [Edition] {
        TaiyakuBookPolicy.selectableEditions(from: editions, in: book, isOffline: isOffline)
    }

    private var activeBlockCount: Int {
        book.editions[activeEditionKey]?.blocks.count ?? 0
    }

    private func effectiveViewMode(selectable: [Edition]? = nil) -> BookEditionViewMode {
        TaiyakuBookPolicy.effectiveViewMode(
            preferred: preferences.editionViewMode,
            selectableEditions: selectable ?? selectableEditions,
            hasBookDocument: true
        )
    }

    private func isVerticalMode(effectiveMode: BookEditionViewMode? = nil) -> Bool {
        guard let activeEdition = book.editions[activeEditionKey] else { return false }
        return TaiyakuBookPolicy.resolvesToVertical(
            mode: effectiveMode ?? effectiveViewMode(),
            writingDirection: preferences.writingDirection,
            activeEdition: activeEdition
        )
    }

    private func refreshCompanionSelection() {
        companionEditionKey = TaiyakuBookPolicy.resolvedCompanionEdition(
            activeEditionKey: activeEditionKey,
            preferredCompanionKey: preferredCompanionEditionKey,
            selectableEditions: selectableEditions
        )?.key
    }

    private func rebuildActiveIndices() {
        let blocks = book.editions[activeEditionKey]?.blocks ?? []
        activeCharStarts = TaiyakuBookEngine.characterStarts(of: blocks)
        activeSentenceStarts = TaiyakuBookEngine.sentenceStarts(in: blocks)
        activeTOCEntries = TaiyakuBookEngine.contents(of: blocks)
    }

    private func resolvedViewportMetrics() -> BookViewportMetrics {
        let bounds = view.bounds
        let safe = view.safeAreaInsets
        return BookViewportMetrics.resolve(
            width: Double(bounds.width),
            height: Double(bounds.height),
            safeAreaTop: Double(safe.top),
            safeAreaBottom: Double(safe.bottom),
            previous: resizeDebounceState.lastAppliedMetrics
        )
    }

    private func currentBookProgress(blockIndex: Int) -> Double {
        TaiyakuBookEngine.bookProgress(starts: activeCharStarts, blockIndex: blockIndex)
    }

    private func isAtBookEnd() -> Bool {
        let progress: Double = preferences.layoutMode == .scroll
            ? currentScrollProgress
            : currentBookProgress(blockIndex: currentAnchor.blockIndex)
        return BookChapterBoundaryDetector.isAtBookEnd(
            chapterIndex: 0,
            chapterCount: 1,
            layoutMode: preferences.layoutMode,
            pageInChapter: currentPageIndex,
            pagesInChapter: currentPageCount,
            chapterProgress: progress,
            scrollMaxOffset: currentScrollMaxOffset
        )
    }

    private func updateMetrics(from dict: [String: Any]) {
        if let pageCount = (dict["pageCount"] as? NSNumber)?.intValue {
            currentPageCount = max(1, pageCount)
        }
        if let currentPage = (dict["currentPage"] as? NSNumber)?.intValue {
            currentPageIndex = min(max(0, currentPage), max(0, currentPageCount - 1))
        }
        if let maxScroll = (dict["maxScroll"] as? NSNumber)?.doubleValue, maxScroll.isFinite {
            currentScrollMaxOffset = max(0, maxScroll)
        }
        if let progress = (dict["progress"] as? NSNumber)?.doubleValue, progress.isFinite {
            currentScrollProgress = min(max(0.0, progress), 1.0)
        }
    }

    private func pushBackStack(_ anchor: TaiyakuBookAnchor) {
        if backStack.last == anchor { return }
        backStack.append(anchor)
        if backStack.count > Self.maxBackStackDepth {
            backStack.removeFirst(backStack.count - Self.maxBackStackDepth)
        }
    }

    private func cancelDelayedTurn() {
        pendingDelayedTurnWorkItem?.cancel()
        pendingDelayedTurnWorkItem = nil
    }

    private func cancelScrollAnchorSync() {
        scrollAnchorWorkItem?.cancel()
        scrollAnchorWorkItem = nil
    }

    private func clearSearchHighlightIfNeeded() {
        guard pendingSearchHit != nil || hasActiveSearchHighlight else { return }
        clearSearchHighlight()
    }

    private func scheduleScrollAnchorSync(after delay: TimeInterval) {
        scrollAnchorWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isCleanedUp else { return }
            self.isProgrammaticScroll = false
            self.syncAnchorFromWebView(emitProgress: true)
        }
        scrollAnchorWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func markUserNavigationBegan(_ uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lastTurnBeganUptime = uptime
    }

    private func emitSnapshot() {
        onStateChange?(currentSnapshot)
    }

    private func emitProgressUpdate() {
        let blockCount = activeBlockCount
        guard blockCount > 0 else { return }
        let safeBlock = Self.clampBlockIndex(currentAnchor.blockIndex, blockCount: blockCount)
        let isCompleted = isAtBookEnd()
        let bookProgress = isCompleted ? 1.0 : currentBookProgress(blockIndex: safeBlock)

        // Key the gate by blockIndex because /book documents flatten all chapters into chapterIndex 0.
        guard progressReportGate.shouldEmit(
            editionKey: activeEditionKey,
            chapterIndex: safeBlock,
            chapterProgress: bookProgress,
            isCompleted: isCompleted,
            layoutMode: preferences.layoutMode,
            pageInChapter: currentPageIndex
        ) else {
            return
        }

        let now = Date()
        let locator = BookLocator(
            chapterIndex: 0,
            chapterProgress: 0,
            bookProgress: bookProgress,
            blockIndex: safeBlock,
            charOffsetInBlock: max(0, currentAnchor.charOffsetInBlock)
        )
        let progress = ReadingProgress(
            volumeID: volumeID,
            editionKey: activeEditionKey,
            pageIndex: safeBlock,
            totalPages: blockCount,
            isCompleted: isCompleted,
            updatedAt: now,
            bookLocator: locator
        )
        onProgressChange?(progress, lastTurnBeganUptime)
    }

    private static func clampBlockIndex(_ raw: Int, blockCount: Int) -> Int {
        guard blockCount > 0 else { return 0 }
        return min(max(0, raw), blockCount - 1)
    }

    private static func jsStringLiteral(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arrayLiteral = String(data: data, encoding: .utf8),
              arrayLiteral.count >= 2
        else {
            return "\"\""
        }
        return String(arrayLiteral.dropFirst().dropLast())
    }

    private static func color(fromHex hex: String) -> UIColor {
        let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return .systemBackground
        }
        return UIColor(
            red: CGFloat((value >> 16) & 0xFF) / 255.0,
            green: CGFloat((value >> 8) & 0xFF) / 255.0,
            blue: CGFloat(value & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}

extension TaiyakuBookReaderViewController: WKNavigationDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let policy = resolveNavigationPolicy(
            url: url,
            isLinkActivated: navigationAction.navigationType == .linkActivated,
            isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true
        )
        decisionHandler(policy)
    }

    private func resolveNavigationPolicy(
        url: URL,
        isLinkActivated: Bool,
        isMainFrame: Bool
    ) -> WKNavigationActionPolicy {
        if isLinkActivated {
            if TaiyakuBookTapRouter.isSafeExternalURL(url) {
                onOpenExternalURL?(url)
            }
            return .cancel
        }
        guard url.scheme?.lowercased() == TaiyakuBookHTMLGenerator.scheme else {
            return .cancel
        }
        if isMainFrame {
            guard url == currentDocumentURL else {
                return .cancel
            }
        }
        return .allow
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !isCleanedUp else { return }
        onNotice?("Reader content restarted. Restoring your place.")
        reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: true)
    }
}

extension TaiyakuBookReaderViewController: UIScrollViewDelegate {
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard !isCleanedUp else { return }
        // Such a drag can end once the document is ready, and turn a page. It is not marked here, or the report
        // of the place that the document opens at would carry its start, though no finger turned to that place.
        earlyDragBegan = isDocumentReady ? nil : ProcessInfo.processInfo.systemUptime
        if preferences.layoutMode == .paged {
            swipe = .underWay
        }
        guard isDocumentReady else { return }
        if preferences.layoutMode == .paged {
            // The finger moves the page itself, which a cover would hide.
            settlePageTransition(liftingCover: true)
            cancelDelayedTurn()
            markUserNavigationBegan()
            return
        }
        guard !isProgrammaticScroll else { return }
        markUserNavigationBegan()
    }

    public func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        pagedDragWillEnd(
            offsetX: scrollView.contentOffset.x,
            velocityX: velocity.x,
            targetOffsetX: targetContentOffset.pointee.x,
            fingerAt: scrollView.panGestureRecognizer.location(in: view)
        )
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if preferences.layoutMode == .paged {
            keepAtAPage(scrollView)
            return
        }
        guard !isCleanedUp,
              isDocumentReady,
              !isProgrammaticScroll,
              scrollView.isDragging || scrollView.isDecelerating
        else {
            return
        }
        let isVertical = isVerticalMode()
        let maxOffset = isVertical
            ? max(0.0, Double(scrollView.contentSize.width - scrollView.bounds.width))
            : max(0.0, Double(scrollView.contentSize.height - scrollView.bounds.height))
        currentScrollMaxOffset = maxOffset
        if maxOffset > 0 {
            let rawOffset = isVertical
                ? (maxOffset - Double(scrollView.contentOffset.x))
                : Double(scrollView.contentOffset.y)
            currentScrollProgress = min(max(0.0, rawOffset / maxOffset), 1.0)
        } else {
            currentScrollProgress = 0.0
        }
        scheduleScrollAnchorSync(after: 0.12)
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        guard !decelerate else { return }
        fingerScrollDidRest(scrollView)
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        fingerScrollDidRest(scrollView)
    }

    private func fingerScrollDidRest(_ scrollView: UIScrollView) {
        guard !isCleanedUp, isDocumentReady, !isProgrammaticScroll else { return }
        if preferences.layoutMode == .paged {
            if swipe == .underWay {
                swipe = .over
            }
            // A run that the reader cuts short, for a tap's turn or to correct the offset, ends between pages.
            guard !isOffsetUnsettled, !isPageTransitioning, !isCorrectingOffset else { return }
            guard swipe != .overtaken, isInReachOfASwipe(offsetX: scrollView.contentOffset.x) else {
                returnToCurrentPage()
                return
            }
            // A page caught in flight and let go again can rest elsewhere than the swipe was heading.
            restOnPagedPage(pagedPageIndex(atOffsetX: scrollView.contentOffset.x))
            return
        }
        syncAnchorFromWebView(emitProgress: true)
    }

    public func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        guard !isCleanedUp, isDocumentReady, !isProgrammaticScroll, !isPageTransitioning else { return }
        syncAnchorFromWebView(emitProgress: true)
    }
}

extension TaiyakuBookReaderViewController: UIGestureRecognizerDelegate {
    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer === tapGesture
    }

    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === tapGesture {
            prepareForTouch()
        }
        return true
    }
}
#endif
