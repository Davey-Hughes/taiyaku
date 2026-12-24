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
    private var pagedPanGesture: UIPanGestureRecognizer!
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
    private var isProgrammaticScroll = false
    private var isPageTransitioning = false
    private var hasStartedInitialLoad = false
    private var hasReportedFirstContentReady = false
    private var isCleanedUp = false
    private var panStartOffsetX: CGFloat = 0

    internal var isDocumentReadyForTesting: Bool {
        isDocumentReady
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
        let decision = resizeDebounceState.noteLayoutMetrics(metrics)
        if decision.shouldCapturePlace {
            needsResizePlaceCapture = true
        }
        if decision.shouldScheduleDebounce {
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
            applyStyleLive(keepsPlace: false)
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

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePagedPan(_:)))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        self.pagedPanGesture = pan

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
        let isPaged = preferences.layoutMode == .paged
        pagedPanGesture?.isEnabled = isPaged
        webView?.scrollView.isScrollEnabled = !isPaged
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
        documentGeneration &+= 1
        lastHandledReadyGeneration = nil
        isDocumentReady = false
        currentScrollProgress = 0.0
        needsResizePlaceCapture = false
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
            guard let metrics = self.resizeDebounceState.consumePendingFlush() else { return }
            guard self.isDocumentReady else { return }
            let keepsPlace = !self.needsResizePlaceCapture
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
        isProgrammaticScroll = true
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            self.isProgrammaticScroll = false
            if case let .success(value) = result, let dict = value as? [String: Any] {
                self.updateMetrics(from: dict)
            }
            self.emitSnapshot()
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
                self.isDocumentReady = true
                self.applySearchHitJS(searchHit, emitProgress: shouldEmit)
                self.notifyFirstContentReadyIfNeeded()
                if let pending = self.scrubCoordinator.chapterDidBecomeReady(loadedChapterIndex: 0) {
                    self.applyScrubAction(pending)
                }
                return
            }

            self.scrollToAnchor(target, highlightLanding: highlightLanding, emitProgress: false) { [weak self] in
                guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
                self.isProgrammaticScroll = false
                self.isDocumentReady = true
                self.currentAnchor = target
                self.emitSnapshot()
                if shouldEmit {
                    self.emitProgressUpdate()
                }
                self.notifyFirstContentReadyIfNeeded()
                if let pending = self.scrubCoordinator.chapterDidBecomeReady(loadedChapterIndex: 0) {
                    self.applyScrubAction(pending)
                }
            }
        }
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
          return bridge.computeAnchor();
        })()
        """
        isProgrammaticScroll = true
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            self.isProgrammaticScroll = false
            self.adoptAnchor(from: result, emitProgress: emitProgress)
        }
    }

    private func syncAnchorFromWebView(pageOverride: Int? = nil, emitProgress: Bool) {
        guard isDocumentReady, !isCleanedUp else { return }
        let expectedGeneration = documentGeneration
        let js = pageOverride.map {
            "window.__taiyakuBookBridge && window.__taiyakuBookBridge.computeAnchor(\($0))"
        } ?? "window.__taiyakuBookBridge && window.__taiyakuBookBridge.computeAnchor()"
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            self.adoptAnchor(from: result, emitProgress: emitProgress)
        }
    }

    /// Makes the bridge's `computeAnchor` answer the current place, in the active edition's blocks.
    private func adoptAnchor(from result: Result<Any, any Error>, emitProgress: Bool) {
        guard isDocumentReady else { return }
        if case let .success(value) = result, let dict = value as? [String: Any] {
            updateMetrics(from: dict)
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
        guard isDocumentReady, !isCleanedUp, !isPageTransitioning else { return }
        let isVertical = isVerticalMode()
        let scrollView = webView.scrollView

        if preferences.layoutMode == .paged {
            let targetPage = forward ? currentPageIndex + 1 : currentPageIndex - 1
            if targetPage < 0 || targetPage >= currentPageCount {
                onReachVolumeBoundary?(forward ? .next : .previous, anchor, interaction)
                return
            }
            markUserNavigationBegan(beganUptime ?? ProcessInfo.processInfo.systemUptime)
            let width = max(1.0, Double(webView.bounds.width))
            let contentWidth = max(Double(scrollView.contentSize.width), Double(currentPageCount) * width)
            let targetX = BookChapterBoundaryDetector.contentOffsetX(
                forPage: targetPage,
                viewportWidth: width,
                contentWidth: contentWidth,
                pageCount: currentPageCount,
                isRTL: isVertical
            )
            let targetOffset = CGPoint(x: targetX, y: 0)
            let transition = UIAccessibility.isReduceMotionEnabled ? .instant : preferences.pageTransition

            switch transition {
            case .instant:
                isProgrammaticScroll = true
                scrollView.setContentOffset(targetOffset, animated: false)
                currentPageIndex = targetPage
                isProgrammaticScroll = false
                syncAnchorFromWebView(pageOverride: targetPage, emitProgress: true)

            case .slide:
                isPageTransitioning = true
                isProgrammaticScroll = true
                UIView.animate(
                    withDuration: 0.24,
                    delay: 0,
                    options: [.curveEaseOut, .beginFromCurrentState]
                ) {
                    scrollView.setContentOffset(targetOffset, animated: false)
                } completion: { [weak self] _ in
                    guard let self, !self.isCleanedUp else { return }
                    self.isPageTransitioning = false
                    self.isProgrammaticScroll = false
                    self.currentPageIndex = targetPage
                    self.syncAnchorFromWebView(pageOverride: targetPage, emitProgress: true)
                }

            case .fade:
                let snapshot = webView.snapshotView(afterScreenUpdates: false)
                if let snapshot {
                    snapshot.frame = webView.frame
                    view.addSubview(snapshot)
                }
                isPageTransitioning = true
                isProgrammaticScroll = true
                scrollView.setContentOffset(targetOffset, animated: false)
                currentPageIndex = targetPage
                UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut]) {
                    snapshot?.alpha = 0
                } completion: { [weak self] _ in
                    snapshot?.removeFromSuperview()
                    guard let self, !self.isCleanedUp else { return }
                    self.isPageTransitioning = false
                    self.isProgrammaticScroll = false
                    self.syncAnchorFromWebView(pageOverride: targetPage, emitProgress: true)
                }
            }
            return
        }

        // Scroll mode page-step along the active reading axis.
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

    // MARK: - Tap & Gesture Handling

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, !isCleanedUp, isDocumentReady else { return }
        let viewPoint = gesture.location(in: view)
        let webPoint = gesture.location(in: webView)
        let timestampMs = Int((ProcessInfo.processInfo.systemUptime * 1_000.0).rounded())
        let expectedGeneration = documentGeneration
        let js = "window.__taiyakuBookBridge && window.__taiyakuBookBridge.handleTapAt(\(webPoint.x), \(webPoint.y))"

        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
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

    @objc private func handlePagedPan(_ pan: UIPanGestureRecognizer) {
        guard preferences.layoutMode == .paged, isDocumentReady, !isPageTransitioning else { return }
        let scrollView = webView.scrollView
        let width = max(1.0, webView.bounds.width)
        let isVertical = isVerticalMode()

        switch pan.state {
        case .began:
            cancelDelayedTurn()
            markUserNavigationBegan()
            panStartOffsetX = scrollView.contentOffset.x

        case .changed:
            let translationX = pan.translation(in: view).x
            let rawOffset = panStartOffsetX - translationX
            let contentWidth = max(scrollView.contentSize.width, CGFloat(currentPageCount) * width)
            // UIScrollView maps both LTR and vertical-rl content across 0...(contentWidth - width).
            let minX: CGFloat = 0
            let maxX = max(0, contentWidth - width)
            let clamped: CGFloat
            if rawOffset < minX {
                clamped = minX + (rawOffset - minX) * 0.25
            } else if rawOffset > maxX {
                clamped = maxX + (rawOffset - maxX) * 0.25
            } else {
                clamped = rawOffset
            }
            isProgrammaticScroll = true
            scrollView.contentOffset = CGPoint(x: clamped, y: 0)
            isProgrammaticScroll = false

        case .ended, .cancelled, .failed:
            let velocityX = Double(pan.velocity(in: view).x) / 1_000.0
            let effectiveVelocity = isVertical ? velocityX : -velocityX
            let translationForward = isVertical ? Double(pan.translation(in: view).x) : -Double(pan.translation(in: view).x)
            let commitThreshold = Double(width) * 0.2
            let delta: Int
            if pan.state == .ended && (effectiveVelocity > 0.35 || translationForward > commitThreshold) {
                delta = 1
            } else if pan.state == .ended && (effectiveVelocity < -0.35 || translationForward < -commitThreshold) {
                delta = -1
            } else {
                delta = 0
            }

            let targetPage = currentPageIndex + delta
            if targetPage < 0 || targetPage >= currentPageCount {
                let anchor = VolumeBoundaryAnchor(
                    normalizedX: Double(pan.location(in: view).x / max(1, view.bounds.width)),
                    normalizedY: Double(pan.location(in: view).y / max(1, view.bounds.height))
                )
                snapToPage(currentPageIndex, animated: true)
                onReachVolumeBoundary?(targetPage >= currentPageCount ? .next : .previous, anchor, .swipe)
                return
            }
            snapToPage(targetPage, animated: !UIAccessibility.isReduceMotionEnabled)

        default:
            break
        }
    }

    private func snapToPage(_ page: Int, animated: Bool) {
        let clampedPage = min(max(0, page), max(0, currentPageCount - 1))
        let width = max(1.0, Double(webView.bounds.width))
        let contentWidth = max(Double(webView.scrollView.contentSize.width), Double(currentPageCount) * width)
        let targetX = BookChapterBoundaryDetector.contentOffsetX(
            forPage: clampedPage,
            viewportWidth: width,
            contentWidth: contentWidth,
            pageCount: currentPageCount,
            isRTL: isVerticalMode()
        )
        let targetOffset = CGPoint(x: targetX, y: 0)
        if !animated {
            isProgrammaticScroll = true
            webView.scrollView.setContentOffset(targetOffset, animated: false)
            isProgrammaticScroll = false
            currentPageIndex = clampedPage
            syncAnchorFromWebView(pageOverride: clampedPage, emitProgress: true)
            return
        }
        isPageTransitioning = true
        isProgrammaticScroll = true
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseOut]) {
            self.webView.scrollView.setContentOffset(targetOffset, animated: false)
        } completion: { [weak self] _ in
            guard let self, !self.isCleanedUp else { return }
            self.isPageTransitioning = false
            self.isProgrammaticScroll = false
            self.currentPageIndex = clampedPage
            self.syncAnchorFromWebView(pageOverride: clampedPage, emitProgress: true)
        }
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
        guard !isCleanedUp, isDocumentReady, !isProgrammaticScroll else { return }
        markUserNavigationBegan()
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isCleanedUp,
              isDocumentReady,
              !isProgrammaticScroll,
              preferences.layoutMode == .scroll,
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
        guard !isCleanedUp, isDocumentReady, !isProgrammaticScroll, !decelerate else { return }
        syncAnchorFromWebView(emitProgress: true)
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        guard !isCleanedUp, isDocumentReady, !isProgrammaticScroll else { return }
        syncAnchorFromWebView(emitProgress: true)
    }

    public func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        guard !isCleanedUp, isDocumentReady, !isProgrammaticScroll else { return }
        syncAnchorFromWebView(emitProgress: true)
    }
}

extension TaiyakuBookReaderViewController: UIGestureRecognizerDelegate {
    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === pagedPanGesture {
            guard preferences.layoutMode == .paged, isDocumentReady, !isPageTransitioning else {
                return false
            }
            let velocity = pagedPanGesture.velocity(in: view)
            return abs(velocity.x) > abs(velocity.y) * 0.85
        }
        return true
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer === tapGesture
    }
}
#endif
