import CoreModels
import Foundation
import TaiyakuAPI

/// Canonical reading position inside a `/book` document, always scoped to the active edition when
/// persisted or emitted as reading progress.
public struct TaiyakuBookAnchor: Sendable, Equatable {
    public let editionKey: String
    public let blockIndex: Int
    public let charOffsetInBlock: Int
    /// Whether the place is the picture that the edition begins with, a cover say. It belongs to no block, so the block
    /// alone would lead past it.
    public let isBookStart: Bool

    public init(editionKey: String, blockIndex: Int, charOffsetInBlock: Int = 0, isBookStart: Bool = false) {
        self.editionKey = editionKey
        self.blockIndex = max(0, blockIndex)
        self.charOffsetInBlock = max(0, charOffsetInBlock)
        self.isBookStart = isBookStart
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
    public let canReturnToSearchStart: Bool
    public let hasHighlightedSentencePair: Bool
    public let isHighlightMatchModeOn: Bool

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
        hasHighlightedSentencePair: Bool,
        isHighlightMatchModeOn: Bool,
        canReturnToSearchStart: Bool = false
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
        self.canReturnToSearchStart = canReturnToSearchStart
        self.hasHighlightedSentencePair = hasHighlightedSentencePair
        self.isHighlightMatchModeOn = isHighlightMatchModeOn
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

public struct TaiyakuBookTapContext: Sendable, Equatable {
    public let location: TaiyakuBookTapPoint
    public let viewportWidth: Double
    public let mode: BookEditionViewMode
    public let layoutMode: BookLayoutMode
    public let isRTL: Bool
    public let hasHighlightedSentencePair: Bool
    public let isHighlightMatchModeOn: Bool
    public let isMenuOpen: Bool
    public let hideInterlinearTranslation: Bool
    public let hit: TaiyakuBookTapHit

    public init(
        location: TaiyakuBookTapPoint,
        viewportWidth: Double,
        mode: BookEditionViewMode,
        layoutMode: BookLayoutMode,
        isRTL: Bool,
        hasHighlightedSentencePair: Bool,
        isHighlightMatchModeOn: Bool = false,
        isMenuOpen: Bool = false,
        hideInterlinearTranslation: Bool = false,
        hit: TaiyakuBookTapHit
    ) {
        self.location = location
        self.viewportWidth = viewportWidth
        self.mode = mode
        self.layoutMode = layoutMode
        self.isRTL = isRTL
        self.hasHighlightedSentencePair = hasHighlightedSentencePair
        self.isHighlightMatchModeOn = isHighlightMatchModeOn
        self.isMenuOpen = isMenuOpen
        self.hideInterlinearTranslation = hideInterlinearTranslation
        self.hit = hit
    }
}

public enum TaiyakuBookTapDecision: Sendable, Equatable {
    case turnPage(forward: Bool)
    case toggleHUD
    case followInternalLink(editionKey: String, blockIndex: Int, isNote: Bool)
    case openExternalURL(URL)
    case openFigure(editionKey: String, imageIndex: Int, alt: String)
    case toggleInterlinearReveal(sentenceIndex: Int)
    case lightSentencePair(editionKey: String, sentenceIndex: Int)
    case clearSentenceHighlight
    case none
}

/// Pure-Swift tap decision engine for `/book` reading modes: links, figures and hidden interlinear lines
/// take their own taps, and every other tap goes by its place on the page.
///
/// In the highlight match mode no tap turns a page. A sentence is lit, a tap off the text does nothing where it would
/// turn and opens the menu elsewhere, and while the menu is open either one closes it.
public enum TaiyakuBookTapRouter: Sendable {
    /// A touch held this long on text, a link or margin is a hold and not a tap: the finger is choosing a word. It is
    /// UIKit's default for a long press. `TouchDownRecorder.longestTap` is another limit, for telling a tap made
    /// without a touch.
    public static let longestTap: TimeInterval = 0.5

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
            // Text can fill the page between the menu's bars, and a tap there has to close the menu.
            guard context.isHighlightMatchModeOn else { return zoneDecision(for: context) }
            if context.isMenuOpen { return .toggleHUD }
            return .lightSentencePair(editionKey: editionKey, sentenceIndex: sentenceIndex)

        case .page(hasSelection: false):
            let byPlace = zoneDecision(for: context)
            guard context.isHighlightMatchModeOn else { return byPlace }
            if context.isMenuOpen { return .toggleHUD }
            // A tap that just misses a sentence must not take the reader off its page.
            if case .turnPage = byPlace { return .none }
            return byPlace
        }
    }

    public static func isSafeExternalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    private static func zoneDecision(for context: TaiyakuBookTapContext) -> TaiyakuBookTapDecision {
        // In the mode a pair is lit nearly all the time, and putting it out first would leave the menu two taps away.
        let putsLightOut = context.hasHighlightedSentencePair && !context.isHighlightMatchModeOn
        let middle: TaiyakuBookTapDecision = putsLightOut ? .clearSentenceHighlight : .toggleHUD
        guard context.layoutMode == .paged else {
            return middle
        }
        let safeWidth = (context.viewportWidth.isFinite && context.viewportWidth > 0) ? context.viewportWidth : 1.0
        let xFraction = context.location.x / safeWidth
        switch BookTapZoneCalculator.action(forXFraction: xFraction, isRTL: context.isRTL) {
        case .toggleHUD:
            return middle
        case .nextPage:
            return .turnPage(forward: true)
        case .previousPage:
            return .turnPage(forward: false)
        }
    }
}

#if canImport(UIKit)
import UIKit
import WebKit

/// The reader's tap, which knows how long its finger was down by the touch's own times. The moment the reader gets
/// to act on the tap can come much later, when the main thread is busy.
class TaiyakuBookTapRecognizer: UITapGestureRecognizer {
    private var began: TimeInterval?
    private var ended: TimeInterval?

    /// How long the finger that made the tap was down. Nil when no finger did: assistive technologies can tap
    /// without a touch.
    var touchDuration: TimeInterval? {
        guard let began, let ended else { return nil }
        return ended - began
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        began = touches.map(\.timestamp).min()
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        ended = touches.map(\.timestamp).max()
        super.touchesEnded(touches, with: event)
    }

    /// UIKit calls this once the tap has been acted on, and once a touch has turned out to be none.
    override func reset() {
        super.reset()
        began = nil
        ended = nil
    }
}

/// Tells of a new size before its subviews take it, while the web page still has the lines of the old one.
private final class ResizeNoticeView: UIView {
    var willResize: (() -> Void)?

    override var frame: CGRect {
        willSet {
            if newValue.size != frame.size { willResize?() }
        }
    }

    override var bounds: CGRect {
        willSet {
            if newValue.size != bounds.size { willResize?() }
        }
    }
}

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
    /// `began` is nil while nobody has moved the book since it opened. The report then says where it stands.
    public var onProgressChange: (@MainActor (_ progress: ReadingProgress, _ began: TimeInterval?) -> Void)?
    public var onCompanionEditionChange: (@MainActor (String) -> Void)?
    public var onOpenFootnote: (@MainActor (_ editionKey: String, _ blockIndex: Int) -> Void)?
    public var onOpenFigure: (@MainActor (_ editionKey: String, _ imageIndex: Int, _ alt: String) -> Void)?
    public var onOpenExternalURL: (@MainActor (URL) -> Void)?
    public var onNotice: (@MainActor (String) -> Void)?
    public var onReachVolumeBoundary: (@MainActor (VolumeBoundaryDirection, VolumeBoundaryAnchor?, VolumeBoundaryInteraction) -> Void)?
    public var onFirstContentReady: (@MainActor () -> Void)?

    public private(set) var preferences: BookReaderPreferences

    private let volumeID: String
    private var book: TaiyakuBookDocument {
        didSet { isJapaneseByEditionKey = [:] }
    }
    /// `TaiyakuBookEngine.isJapanese(edition:)` of each edition of `book` asked about so far. Not private, so that a test
    /// can put a wrong answer here and see that it is the one used.
    internal var isJapaneseByEditionKey: [String: Bool] = [:]
    private var editions: [Edition]
    private var isOffline: Bool
    private var activeEditionKey: String
    private var preferredCompanionEditionKey: String?
    private var companionEditionKey: String?
    private let schemeHandler: TaiyakuBookURLSchemeHandler

    private var webView: WKWebView!
    private var tapGesture: TaiyakuBookTapRecognizer!
    private var hasNetworkBlock = false
    private var networkBlockTask: Task<Void, Never>?
    private var isSystemChromeVisible = false
    /// Apart from `isSystemChromeVisible`, which a sheet over the page sets as well: the menu alone decides what a tap
    /// on the page does.
    var isMenuOpen = false

    private var activeCharStarts: [Int] = [0]
    private var activeSentenceStarts: [Int] = [0]
    private var activeTOCEntries: [TaiyakuBookTOCEntry] = []

    private var currentAnchor: TaiyakuBookAnchor
    private var currentPageIndex: Int = 0
    private var currentPageCount: Int = 1
    private var currentScrollMaxOffset: Double?
    private var currentScrollProgress: Double = 0.0
    private var currentSentenceHighlight: TaiyakuBookSentenceRef?
    /// Whether one tap on a sentence lights it and its match. A state of its own and not the light's: an exchange of the
    /// sides, a new document, another companion and a landing with nothing to light put the light out and leave the mode
    /// on.
    private var isHighlightMatchModeOn = false
    /// Goes up with every Highlight match, every search result that opens and every end of the mode by its ✕, so that the
    /// web page's answer to a Highlight match is dropped when one of them has come since.
    private var highlightMatchRequest: UInt64 = 0
    private var savedPlaces = BookWayBack<TaiyakuBookAnchor>()
    private var progressReportGate = BookProgressReportGate()
    private let openedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    /// Nil until the reader has moved the book.
    private var lastTurnBeganUptime: TimeInterval?
    /// When the last drag of a scrolling book began that may still become the reader's first move.
    private var firstDragBegan: TimeInterval?
    private var resizeDebounceState = BookResizeDebounceState()
    private var resizeDebounceWorkItem: DispatchWorkItem?
    private var scrubCoordinator = BookScrubCoordinator()
    private var sameChapterScrubThrottleWorkItem: DispatchWorkItem?
    private var scrollAnchorWorkItem: DispatchWorkItem?
    /// How far into the text the reader has scrolled a scrolling book, until the web page has answered with the place
    /// there. While `scrollAnchorWorkItem` runs, it has not been asked.
    private var unreadScroll: Double?
    /// How far into the text a scrolling book stood when its place was last set or asked for. The scroll view comes to
    /// it by itself after a jump or a relayout; anywhere else it was moved to.
    private var placeOffset: Double?

    private var currentDocumentURL: URL?
    /// What the document asked for last has been given, by its HTML or by a later style pass.
    private var givenStyle: (
        css: String, geometry: BookPageGeometry, metrics: BookViewportMetrics, hidesTranslation: Bool
    )?
    /// How the document asked for last is laid out. A change of either loads another one.
    private var documentLayout: (isPaged: Bool, isVertical: Bool)?
    private var pendingNavigationAnchor: TaiyakuBookAnchor?
    private var pendingSearchHit: TaiyakuBookSearchHit?
    private var hasActiveSearchHighlight = false
    private var pendingHighlightLanding = false
    private var suppressNextProgressEmit = false
    private var documentGeneration: UInt64 = 0
    private var lastHandledReadyGeneration: UInt64?
    private var isDocumentReady = false
    /// The two editions that the document on screen compares, once it has been prepared. Nil in every other view.
    private var loadedPair: Set<String>?
    /// Whether the reader's place is what the page shows while its sides are exchanged. A jump asked for meanwhile is
    /// somewhere else. Only looked at while the document is not ready.
    private var pageHoldsThePlace = false
    /// The place in the edition before the last change of editions, and the place in the new one that the change came
    /// to. A mapped place is no way back: it is the start of a sentence, which can be on the page before.
    private var wayBack: (left: TaiyakuBookAnchor, landed: TaiyakuBookAnchor)?
    /// Whether the page is known to show `currentAnchor`. It is not until the place of a turn has been read, nor where
    /// the page has no text of the active edition: the place is then pages away, and going back to it would leave the
    /// page. A place gone back to counts as shown before its page has opened, for the reader left it on the page.
    private var placeIsOnPage = true
    /// Where a tap's step through a scrolling book takes the scroll view, until its place is read.
    private var unreadStep: CGPoint?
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
    /// When the last swipe of a paged book began, by the system's uptime. Nil once it counts as a turn, or once another
    /// gesture has moved the book.
    private var swipeBegan: TimeInterval?
    /// How often the scroll view is still brought back to where the document opened (`bringBackToTheLanding`,
    /// `bringBackToThePlace`). Nil once the reader has moved the book.
    private var landingReturnsLeft: Int?
    /// Whether an assistive technology runs that can scroll the web view to any page, without a finger and without
    /// telling the reader.
    internal var canAssistanceScroll: @MainActor () -> Bool = {
        UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning
    }
    /// When a swipe last turned a page or pulled past the first or the last one, by the system's uptime.
    private var lastSwipeTurn: TimeInterval?
    /// The longest a turn waits for WebKit to paint the new page before it shows it anyway.
    private var paintWait: TimeInterval = 0.18
    /// The cover on its way out, fading or sliding.
    private var leavingPageCover: UIView?
    /// Stands over the web view from a change of editions, or from a load, until the reader is ready again. Unlike
    /// `pageCover`, which a turn lays and lifts.
    private var editionPicture: BookEditionPicture?
    /// Stands over the page while a docked panel moves. The view holds it until it has faded.
    private(set) weak var panelCover: BookPanelCover?
    private let panelMovement = BookPanelMovement()
    /// The size of the view when a load, or an exchange of the sides, began to wait until the page in view has been
    /// painted at its place. That page is in view until the wait is over. Nil while neither waits.
    private var awaitedPageSize: CGSize?
    /// The edition in the first column of the document on screen, once the web page has done all it has been asked for.
    /// Nil until the document has been prepared.
    private var firstEditionOnPage: String?
    /// Whether the document asked for last has not come. No other one is on its way then.
    private var hasDocumentFailed = false
    /// The load asked for last. One that it replaces fails too.
    private var documentNavigation: WKNavigation?
    private var hasStartedInitialLoad = false
    /// How many documents have been asked for; tests read it to tell a reload from a redraw.
    private(set) var documentLoadCount = 0
    /// How often a document has been given another style or size; tests read it to count the layouts.
    private(set) var liveStyleUpdateCount = 0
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

    /// What the menu's Highlight match sets off.
    internal func highlightSelectedMatchForTesting() {
        highlightSelectedMatch()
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
        let isActiveJapanese = activeEdition.map { isJapanese($0, editionKey: activeEditionKey) } ?? false
        let showsFurigana = activeEdition.map {
            TaiyakuBookPolicy.showsFuriganaToggle(
                mode: effectiveMode,
                activeEdition: $0,
                companionEdition: companionEdition,
                knownActiveIsJapanese: isActiveJapanese,
                knownCompanionIsJapanese: companionEditionKey.flatMap { key in companionEdition.map { isJapanese($0, editionKey: key) } }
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
            canGoBack: !savedPlaces.places.isEmpty,
            hasHighlightedSentencePair: currentSentenceHighlight != nil,
            isHighlightMatchModeOn: isHighlightMatchModeOn,
            canReturnToSearchStart: savedPlaces.searchStart != nil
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
            charOffsetInBlock: startOffset,
            isBookStart: initialLocator == nil && Self.beginsWithAPicture(book.editions[self.activeEditionKey])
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
        let root = ResizeNoticeView()
        root.willResize = { [weak self] in self?.readUnreadScroll() }
        root.backgroundColor = Self.color(fromHex: preferences.theme.backgroundHex)
        // While a panel moves, the web view can be wider than the view.
        root.clipsToBounds = true
        self.view = root
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        configureWebView()
        applyThemeBackdrop()
        emitSnapshot()
        // The reading line grows with the text size, and a new size alone lays nothing out.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: Self, _) in
            controller.view.setNeedsLayout()
        }
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Entering a window at the size the view already has runs no layout pass, and the one before it ran
        // outside a window, where it neither starts the load nor restyles the page.
        if view.window != nil {
            view.setNeedsLayout()
            view.layoutIfNeeded()
            // A size taken and given back out there has gone unnoticed, but UIKit may have moved the page for it.
            returnToCurrentPage()
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        panelCover?.fitPage()
        let frame = panelMovement.pageFrame(in: view)
        if let editionPicture, editionPicture.frame.size != frame.size {
            liftEditionPicture()
        }
        guard !isCleanedUp, frame.width >= 200, frame.height >= 200 else { return }
        webView.frame = frame
        editionPicture?.frame.origin = frame.origin
        // Outside a window the safe area is still zero, and the top inset recorded then is kept.
        guard view.window != nil else { return }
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
        if decision.shouldScheduleDebounce {
            voidSwipe()
            scheduleResizeStyleFlush()
        }
    }

    /// Covers the page with a picture of itself and lays the text out beneath for the size that the page will end at.
    ///
    /// To be called before the view gets another size. A panel turned back on its way keeps the picture that is up.
    func dockedPanelWillMove(opens: Bool, side: BookPanelCover.Side) {
        guard hasReportedFirstContentReady, !isCleanedUp, view.window != nil else { return }
        // Of one picture fading over another page, a picture of the screen would show both for as long as it stands.
        let isCoverFading = panelCover?.isFading == true
        // Before the page goes to its place, which WebKit has not painted. A page caught between two stands still there.
        let swipedPage = endOfSlide != nil && !isCoverFading ? view.snapshotView(afterScreenUpdates: false) : nil
        let showsTwoPages = endTurn() || isCoverFading
        // Without a document nothing would take the picture down but its cap.
        if panelCover?.isFading != false, !hasDocumentFailed {
            panelCover = BookPanelCover.lay(
                over: view,
                panelOn: side,
                background: pageColor,
                picture: swipedPage ?? (showsTwoPages ? pictureOfOnePage() : nil)
            )
        }
        panelCover?.slideBegan()
        endTouchOnThePage()
        tapGesture.dropTouch()
        endScroll()
        readStepAtOnce()
        // The web page still has the lines that the reader has scrolled.
        readUnreadScroll()

        panelMovement.begin(opens: opens, side: side, in: view) { [weak self] in
            self?.dockedPanelDidMove()
        }
        webView.autoresizingMask = side == .leading ? .flexibleLeftMargin : .flexibleRightMargin
        view.setNeedsLayout()
        view.layoutIfNeeded()
        // The size can be the one laid out already, and a layout pass then asks for nothing that would end in a page
        // that is ready.
        scheduleResizeStyleFlush()
    }

    private func dockedPanelDidMove() {
        guard !isCleanedUp else { return }
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // Before the cover hears of the end: a view that has come to another size has the text laid out once more.
        view.setNeedsLayout()
        view.layoutIfNeeded()
        panelCover?.slideEnded()
    }

    /// Whether the cover of a moving panel hides the page. One that fades already lets it be seen and touched.
    private var isPageCovered: Bool {
        panelCover?.isFading == false
    }

    /// Lets the cover of a moving panel go once WebKit has painted the page.
    ///
    /// If another document, layout or size has been asked for by then, the painted page is not the one to show. This is
    /// called again when that one is there.
    private func uncoverOncePainted() {
        guard panelCover != nil else { return }
        let expectedGeneration = documentGeneration
        let relayout = relayoutGeneration
        webView.afterPaintCommit(fallbackWorld: Self.bridgeWorld) { [weak self] in
            guard let self, !self.isCleanedUp, self.isDocumentReady,
                  self.documentGeneration == expectedGeneration,
                  self.relayoutGeneration == relayout,
                  self.resizeDebounceState.pendingMetrics == nil
            else { return }
            self.panelCover?.pageIsReady()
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
            putOutSentenceHighlight()
        }

        let needsReload = nextEffective != previousEffective
            || newPreferences.layoutMode != previous.layoutMode
            || nextIsVertical != previousIsVertical

        if needsReload {
            emitSnapshot()
            guard hasStartedInitialLoad else { return }
            reloadAtTheReadersPlace()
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
            || newPreferences.showsReadingLine != previous.showsReadingLine

        if !hideTranslationChanged
            && !styleChanged
            && !editionModeChanged
            && !(hadHighlight && nextEffective != .compare)
        {
            return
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
            readUnreadScroll()
            applyStyleLive(keepsPlace: true)
        }
    }

    public func setEditionViewMode(_ mode: BookEditionViewMode) {
        let previousEffective = effectiveViewMode()
        preferences.editionViewMode = mode
        refreshCompanionSelection()
        let nextEffective = effectiveViewMode()

        if nextEffective != .compare {
            putOutSentenceHighlight()
        }
        emitSnapshot()
        guard previousEffective != nextEffective || !isDocumentReady else { return }
        reloadAtTheReadersPlace()
    }

    public func setHideInterlinearTranslation(_ hidden: Bool) {
        preferences.hideInterlinearTranslation = hidden
        emitSnapshot()
        guard effectiveViewMode() == .interlinear, isDocumentReady else { return }
        sendHideTranslation(hidden)
    }

    private func sendHideTranslation(_ hidden: Bool) {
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
        // The companion trades places with the active edition. The rule for a missing companion would take the next
        // edition instead, which the page does not hold.
        if effectiveViewMode() == .compare, editionKey == companionEditionKey {
            pendingHighlightLanding = highlightLanding
            swapEditions()
            return
        }
        markUserNavigationBegan()

        let left = currentAnchor
        let place = place(inOtherEdition: editionKey)
        let previousCompanion = companionEditionKey
        activeEditionKey = editionKey
        rebuildActiveIndices()
        refreshCompanionSelection()
        if let nextCompanion = companionEditionKey, nextCompanion != previousCompanion {
            onCompanionEditionChange?(nextCompanion)
        }

        currentAnchor = place
        currentSentenceHighlight = nil
        pendingHighlightLanding = highlightLanding
        progressReportGate.reset()
        emitSnapshot()
        showActiveEdition(comingFrom: left)
    }

    public func selectCompanionEdition(_ editionKey: String) {
        guard editionKey != activeEditionKey,
              book.editions[editionKey] != nil,
              selectableEditions.contains(where: { $0.key == editionKey })
        else {
            return
        }
        let isAlreadyShown = editionKey == companionEditionKey && effectiveViewMode() != .oneEdition
        preferredCompanionEditionKey = editionKey
        companionEditionKey = editionKey
        onCompanionEditionChange?(editionKey)
        // Reloading what is already on screen would only lose the highlight.
        guard !isAlreadyShown else { return }
        putOutSentenceHighlight()
        emitSnapshot()
        guard effectiveViewMode() != .oneEdition else { return }
        reloadAtTheReadersPlace()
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
        let left = currentAnchor
        let place = place(inOtherEdition: oldCompanion)
        activeEditionKey = oldCompanion
        companionEditionKey = oldActive
        preferredCompanionEditionKey = oldActive
        rebuildActiveIndices()

        currentAnchor = place
        currentSentenceHighlight = nil
        progressReportGate.reset()
        onCompanionEditionChange?(oldActive)
        emitSnapshot()
        showActiveEdition(comingFrom: left)
    }

    /// Where another edition opens: at the place the reader left there, if they have not moved since, or else at the
    /// sentence that matches the one they are at.
    private func place(inOtherEdition editionKey: String) -> TaiyakuBookAnchor {
        if let wayBack, wayBack.left.editionKey == editionKey, wayBack.landed == currentAnchor {
            return wayBack.left
        }
        return counterpart(of: currentAnchor, in: editionKey)
    }

    private func counterpart(of anchor: TaiyakuBookAnchor, in editionKey: String) -> TaiyakuBookAnchor {
        if anchor.isBookStart, Self.beginsWithAPicture(book.editions[editionKey]) {
            return TaiyakuBookAnchor(editionKey: editionKey, blockIndex: 0, isBookStart: true)
        }
        let place = TaiyakuBookEngine.counterpartPlace(
            in: book,
            from: anchor.editionKey,
            to: editionKey,
            blockIndex: anchor.blockIndex,
            utf16Offset: anchor.charOffsetInBlock
        )
        return TaiyakuBookAnchor(
            editionKey: editionKey,
            blockIndex: Self.clampBlockIndex(place.blockIndex, blockCount: book.editions[editionKey]?.blocks.count ?? 0),
            charOffsetInBlock: place.utf16Offset
        )
    }

    private static func beginsWithAPicture(_ edition: TaiyakuBookEdition?) -> Bool {
        edition?.figures.contains { $0.before == 0 } ?? false
    }

    /// Shows the edition that has just become the active one, at `currentAnchor`.
    ///
    /// A Compare page that holds both editions already has its sides exchanged and is not loaded anew. Until the web
    /// page has answered, the reader is as little ready as during a load, so what is asked for meanwhile takes the
    /// same way.
    ///
    /// - Parameter left: The reader's place in the edition before.
    private func showActiveEdition(comingFrom left: TaiyakuBookAnchor) {
        let goesBack = wayBack.map { $0.left == currentAnchor && $0.landed == left } ?? false
        wayBack = placeIsOnPage ? (left, currentAnchor) : nil
        placeIsOnPage = goesBack
        guard effectiveViewMode() == .compare, let companionEditionKey,
              loadedPair == [activeEditionKey, companionEditionKey]
        else {
            reloadAtTheReadersPlace()
            return
        }
        endScroll()
        let hasEndedASlide = endSlide()
        readUnreadScroll()
        let unanswered = unreadScroll
        let unseenOffset = unseenOffset
        // Laid out for another width than the view has, the page is on its way to a new layout, and its scroll offset
        // says nothing. In a document that is still being opened it can be anywhere.
        let hasItsWidth = givenStyle.map { abs($0.metrics.width - Double(webView.bounds.width)) <= 1 } ?? false
        let holdsThePlace = hasItsWidth && (isDocumentReady || pageHoldsThePlace)
        let isPaintUnderWay = hasEndedASlide || pageCover != nil || isRelayingOut || isProgrammaticScroll
        beginOpening(at: currentAnchor, suppressProgressEmit: false)
        // The document says "ready" once for its load and once when it is prepared, and the second can still be on
        // its way. No load is under way that it could stand for.
        lastHandledReadyGeneration = documentGeneration
        unreadScroll = unanswered
        pageHoldsThePlace = holdsThePlace
        // A load that replaces the exchange before then makes its picture of the same page.
        awaitedPageSize = holdsThePlace && isPaintUnderWay ? webView.bounds.size : nil
        showExchangedSides(
            ofPageInView: holdsThePlace,
            unseenOffset: unseenOffset,
            waitingForAPaint: isPaintUnderWay
        ) { [weak self] in
            self?.exchangeSides(comingFrom: left.editionKey, unseenOffset: unseenOffset, goesBack: goesBack)
        }
    }

    /// Lays a picture of the page as it will be once its sides are exchanged, then runs `exchange`.
    ///
    /// The web page is asked where its columns stand before it is asked to exchange them, because from then on it
    /// answers nothing until it has laid out the whole book.
    ///
    /// - Parameters:
    ///   - isPageInView: Whether the page on screen is the one to exchange. A document that is still being opened, or
    ///     laid out for another width, shows some other page.
    ///   - unseenOffset: Where the page is to stand for the answer, if the web page may not know it. Columns of a page
    ///     that is still sliding are somewhere else.
    ///   - waitsForAPaint: Whether what is on screen is about to change, by a turn or a new style just asked for.
    private func showExchangedSides(
        ofPageInView isPageInView: Bool,
        unseenOffset: CGPoint?,
        waitingForAPaint waitsForAPaint: Bool,
        then exchange: @escaping @MainActor () -> Void
    ) {
        if let editionPicture {
            // The web page is busy with the exchange that this one undoes, and the picture has both halves.
            editionPicture.exchangeHalves()
            exchange()
            return
        }
        // Swapped back before the web page has been asked to exchange anything, the page is right as it is.
        guard isPageInView, firstEditionOnPage != activeEditionKey else {
            exchange()
            return
        }
        let expectedGeneration = documentGeneration
        let size = webView.bounds.size
        isProgrammaticScroll = true
        webView.evaluateJavaScript(
            """
            \(Self.scrollScript(to: unseenOffset))
            window.__taiyakuBookBridge && window.__taiyakuBookBridge.sidesOnScreen()
            """,
            in: nil,
            in: Self.bridgeWorld
        ) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            let answer = try? result.get()
            let hasAnswered = answer != nil
            let sides = Self.sides(from: answer)
            let layAndExchange: @MainActor () -> Void = { [weak self] in
                guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
                if hasAnswered, self.webView.bounds.size == size {
                    self.layEditionPicture(self.pictureOfThePage(with: sides))
                }
                exchange()
            }
            if waitsForAPaint {
                self.webView.afterPaintCommit(fallbackWorld: Self.bridgeWorld, layAndExchange)
            } else {
                layAndExchange()
            }
        }
    }

    /// Tells the web page where the scroll view has taken it.
    private static func scrollScript(to unseenOffset: CGPoint?) -> String {
        unseenOffset.map { "window.scrollTo(\($0.x), \($0.y));" } ?? ""
    }

    /// Reads the answer of `sidesOnScreen`, which is null where the columns are not side by side.
    private static func sides(from answer: Any?) -> [ClosedRange<CGFloat>] {
        (answer as? [[String: Any]] ?? []).compactMap { side in
            guard let x = (side["x"] as? NSNumber)?.doubleValue,
                  let width = (side["width"] as? NSNumber)?.doubleValue,
                  x.isFinite, width.isFinite, width > 0
            else {
                return nil
            }
            return CGFloat(x)...CGFloat(x + width)
        }
    }

    /// The page with its columns exchanged or, without two of them, as it is.
    private func pictureOfThePage(with sides: [ClosedRange<CGFloat>]) -> BookEditionPicture? {
        guard sides.count == 2 else { return .unchanged(of: webView, background: pageColor) }
        return .exchanged(of: webView, sides: (sides[0], sides[1]), background: pageColor)
    }

    private var pageColor: UIColor {
        Self.color(fromHex: preferences.theme.backgroundHex)
    }

    /// Lays `picture` over the page and under everything that a view around the reader shows over it. No other one may
    /// be there.
    private func layEditionPicture(_ picture: BookEditionPicture?) {
        guard let picture else { return }
        endTouchOnThePage()
        view.insertSubview(picture, aboveSubview: webView)
        editionPicture = picture
    }

    /// A picture over the page gets no touch of a finger that is down already, and its drag would move the page unseen.
    private func endTouchOnThePage() {
        if preferences.layoutMode == .paged {
            voidSwipe()
        } else {
            endDrag()
        }
    }

    /// Puts a scrolling book where a step is taking it, and stops one that runs on after a finger: it would carry the
    /// page away from the place that is about to be read.
    private func endScroll() {
        let scrollView = webView.scrollView
        if let unreadStep {
            scrollView.setContentOffset(unreadStep, animated: false)
        } else if preferences.layoutMode == .scroll, scrollView.isDecelerating {
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        }
    }

    /// Puts the page that a turn or a swipe brings in at its place. After a turn by tap a picture taken now shows one
    /// whole page.
    ///
    /// A turn that WebKit has not painted yet goes on: until then its cover shows the page before, and that one is
    /// whole.
    ///
    /// - Returns: Whether the screen still shows two pages.
    private func endTurn() -> Bool {
        let isTurning = leavingPageCover != nil
        if isTurning {
            settlePageTransition()
        }
        return endSlide() || isTurning
    }

    /// One whole page, for when the screen shows two.
    private func pictureOfOnePage() -> UIView? {
        // The cover of a turn and an edition's picture stand over text that is not painted yet or is about to go.
        if let cover = view.subviews.last(where: { $0 === pageCover || $0 === editionPicture }) {
            return cover.snapshotView(afterScreenUpdates: false)
        }
        return webView.pictureOfTheTextInPlace()
    }

    private func liftEditionPicture() {
        editionPicture?.removeFromSuperview()
        editionPicture = nil
    }

    /// Where the scroll view has taken the page, if the web page may not have been told yet.
    private var unseenOffset: CGPoint? {
        guard isDocumentReady else { return nil }
        guard preferences.layoutMode == .paged else { return unreadScroll.map { CGPoint(x: 0, y: $0) } ?? unreadStep }
        return isOffsetUnsettled ? nil : CGPoint(x: pagedOffsetX(forPage: currentPageIndex), y: 0)
    }

    /// Has the web page put the active edition first, and goes on as with a document that has been prepared.
    ///
    /// The page stays where it is, and the place in the active edition is read from it, unless the reader comes back to
    /// a page that has not changed. Where the page shows no text of that edition, the place stays the counterpart of the
    /// old one: the web page would answer with the next text, or the last before the end, which can be many pages off.
    /// A page with the picture that the edition begins with is the place of that picture, and no other page is.
    ///
    /// - Parameters:
    ///   - editionLeft: The edition that was the active one before.
    ///   - unseenOffset: Where the page is to stand for the exchange, if the web page may not know it.
    ///   - goesBack: Whether the reader comes back to a place they left. In pages, the text of stacked rows may have
    ///     moved to another page since, so the page of that place is opened. Side by side the page has not moved.
    private func exchangeSides(comingFrom editionLeft: String, unseenOffset: CGPoint?, goesBack: Bool) {
        awaitedPageSize = nil
        let expectedGeneration = documentGeneration
        let edition = Self.jsStringLiteral(activeEditionKey)
        let language = book.editions[activeEditionKey]?.language.map(Self.jsStringLiteral) ?? "null"
        let place = currentAnchor
        let placeLeft = goesBack
            ? "{ editionKey: \(edition), blockIndex: \(place.blockIndex), charOffsetInBlock: \(place.charOffsetInBlock), isBookStart: \(place.isBookStart) }"
            : "null"
        let js = """
        (function () {
          var bridge = window.__taiyakuBookBridge;
          if (!bridge) { return null; }
          \(Self.scrollScript(to: unseenOffset))
          return bridge.putFirst(\(edition), \(language), \(placeLeft));
        })()
        """
        isProgrammaticScroll = true
        firstEditionOnPage = activeEditionKey
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            guard case let .success(value) = result, let dict = value as? [String: Any] else {
                self.reloadDocument(
                    targetAnchor: self.currentAnchor,
                    suppressProgressEmit: self.suppressNextProgressEmit
                )
                return
            }
            self.updateMetrics(from: dict)
            let isSideBySide = TaiyakuBookPolicy.usesSideBySideColumns(
                mode: .compare,
                viewportWidth: self.givenStyle?.metrics.width ?? 0
            )
            let returnsToItsPage = goesBack && self.preferences.layoutMode == .paged && !isSideBySide
            guard self.pageHoldsThePlace, self.pendingSearchHit == nil, !returnsToItsPage else {
                self.openDocument()
                return
            }
            self.placeIsOnPage = dict["isOnPage"] as? Bool ?? false
            if self.placeIsOnPage {
                // The answer is the first text of the page, and the place left can stand further down on it.
                if !goesBack || dict["isUnmoved"] as? Bool != true {
                    self.currentAnchor = self.anchor(from: dict)
                }
            } else if !goesBack {
                let showsThePicture = dict["isBookStart"] as? Bool ?? false
                if showsThePicture {
                    self.currentAnchor = TaiyakuBookAnchor(editionKey: self.activeEditionKey, blockIndex: 0, isBookStart: true)
                } else if self.currentAnchor.isBookStart {
                    // The place left was a cover too, and the first text is the one that follows it.
                    let text = TaiyakuBookAnchor(editionKey: editionLeft, blockIndex: 0)
                    self.currentAnchor = self.counterpart(of: text, in: self.activeEditionKey)
                }
            }
            if self.placeIsOnPage || !goesBack {
                self.pendingNavigationAnchor = self.currentAnchor
                self.wayBack?.landed = self.currentAnchor
            }
            self.finishOpeningOnceTheScrollViewFollows(at: self.currentAnchor)
        }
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
        // The same block can hold other text in the new copy.
        wayBack = nil
        if effectiveViewMode() != .compare {
            putOutSentenceHighlight()
        }
        currentAnchor = TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: Self.clampBlockIndex(currentAnchor.blockIndex, blockCount: activeBlockCount),
            charOffsetInBlock: currentAnchor.charOffsetInBlock,
            isBookStart: currentAnchor.isBookStart
        )
        emitSnapshot()
        guard hasStartedInitialLoad else { return }
        reloadAtTheReadersPlace(suppressProgressEmit: true)
    }

    public func navigateToBlock(
        _ blockIndex: Int,
        charOffset: Int = 0,
        recordBackStack: Bool = false,
        highlight: Bool = false
    ) {
        navigate(
            to: TaiyakuBookAnchor(editionKey: activeEditionKey, blockIndex: blockIndex, charOffsetInBlock: charOffset),
            recordBackStack: recordBackStack,
            highlight: highlight
        )
    }

    /// - Parameter place: A place in the active edition.
    private func navigate(to place: TaiyakuBookAnchor, recordBackStack: Bool, highlight: Bool) {
        markUserNavigationBegan()
        dropWaitingScrub()
        cancelScrollAnchorSync()
        clearSearchHighlightIfNeeded()
        wayBack = nil
        if recordBackStack {
            pushBackStack(currentAnchor)
        }
        currentAnchor = TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: Self.clampBlockIndex(place.blockIndex, blockCount: activeBlockCount),
            charOffsetInBlock: place.charOffsetInBlock,
            isBookStart: place.isBookStart
        )
        // The highlight match mode's pair stays lit, for the reader to come back to. A landing takes its place, and so
        // does one that has nothing to light.
        if !isHighlightMatchModeOn || highlight {
            putOutSentenceHighlight()
        }
        progressReportGate.reset()
        emitSnapshot()

        guard isDocumentReady else {
            pendingNavigationAnchor = currentAnchor
            pageHoldsThePlace = false
            pendingHighlightLanding = highlight
            // The load may be one that saves nothing, but a place the reader asked for is saved.
            suppressNextProgressEmit = false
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
        guard let previous = savedPlaces.pop() else { return }
        goBack(to: previous)
    }

    /// Returns to where the reader was before the first search result.
    public func returnToSearchStart() {
        guard let start = savedPlaces.returnToSearchStart() else { return }
        goBack(to: start)
    }

    /// Lets go of the place where the search began. The places that Back leads to stay.
    public func forgetSearchStart() {
        guard savedPlaces.searchStart != nil else { return }
        savedPlaces.forgetSearchStart()
        emitSnapshot()
    }

    private func goBack(to previous: TaiyakuBookAnchor) {
        markUserNavigationBegan()
        if previous.editionKey != activeEditionKey {
            if book.editions[previous.editionKey] != nil,
               selectableEditions.contains(where: { $0.key == previous.editionKey })
            {
                dropWaitingScrub()
                wayBack = nil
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
                    charOffsetInBlock: previous.charOffsetInBlock,
                    isBookStart: previous.isBookStart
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
        navigate(to: previous, recordBackStack: false, highlight: false)
    }

    public func navigateToSearchHit(_ hit: TaiyakuBookSearchHit, recordBackStack: Bool = true) {
        cancelScrollAnchorSync()
        if hit.editionKey != activeEditionKey {
            guard book.editions[hit.editionKey] != nil,
                  selectableEditions.contains(where: { $0.key == hit.editionKey })
            else {
                onNotice?("Download this edition to view this search result.")
                return
            }
            highlightMatchRequest &+= 1
            leaveHighlightMatchMode()
            dropWaitingScrub()
            wayBack = nil
            savedPlaces.noteSearchStart(currentAnchor)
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

        highlightMatchRequest &+= 1
        leaveHighlightMatchMode()
        dropWaitingScrub()
        wayBack = nil
        savedPlaces.noteSearchStart(currentAnchor)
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
            pageHoldsThePlace = false
            suppressNextProgressEmit = false
            return
        }
        applySearchHitJS(hit, emitProgress: true)
    }

    /// Ends the mode that Highlight match starts, and puts the light out. With the mode off it does nothing, and the
    /// light of a landing stays.
    public func endHighlightMatchMode() {
        guard isHighlightMatchModeOn else { return }
        highlightMatchRequest &+= 1
        leaveHighlightMatchMode()
        emitSnapshot()
    }

    public func clearSearchHighlight() {
        pendingSearchHit = nil
        hasActiveSearchHighlight = false
        // Also before the reader is ready: a landing may just have marked the match.
        webView?.evaluateJavaScript(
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
        let clamped = progress.isFinite ? min(max(progress, 0.0), 1.0) : 0.0
        guard isDocumentReady else {
            // The document opens there, as after a jump. Kept back until the reader is ready, the slider's place would
            // win over a jump or a search result asked for later.
            navigateToBlock(TaiyakuBookEngine.blockIndex(starts: activeCharStarts, progress: clamped))
            markUserNavigationBegan(began ?? ProcessInfo.processInfo.systemUptime)
            return
        }
        markUserNavigationBegan(began ?? ProcessInfo.processInfo.systemUptime)
        let target = BookScrubTarget(chapterIndex: 0, chapterProgress: clamped)
        let action = scrubCoordinator.commit(
            target: target,
            currentChapterIndex: 0,
            isChapterReady: isDocumentReady
        )
        applyScrubAction(action)
    }

    /// The place under a slider still held can wait for the document or for the throttle. A place asked for since wins.
    private func dropWaitingScrub() {
        scrubCoordinator.reset()
        sameChapterScrubThrottleWorkItem?.cancel()
        sameChapterScrubThrottleWorkItem = nil
    }

    public func applyReconciledPosition(
        editionKey: String,
        blockIndex: Int?,
        bookProgress: Double?,
        landAtEnd: Bool = false
    ) {
        dropWaitingScrub()
        cancelScrollAnchorSync()
        wayBack = nil
        // The reader has accepted this position since. A page still loading would open at the match.
        if pendingSearchHit != nil {
            pendingSearchHit = nil
            hasActiveSearchHighlight = false
        }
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
        panelMovement.cancel()
        sameChapterScrubThrottleWorkItem?.cancel()
        sameChapterScrubThrottleWorkItem = nil
        cancelScrollAnchorSync()
        schemeHandler.cancelAllTasks()
        liftEditionPicture()
        panelCover?.remove()
        if let webView {
            settlePageTransition(liftingCover: true)
            webView.configuration.userContentController.removeAllUserScripts()
            webView.configuration.userContentController.removeScriptMessageHandler(
                forName: TaiyakuBookHTMLGenerator.messageName,
                contentWorld: Self.bridgeWorld
            )
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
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

        let bookWebView = TaiyakuBookWebView(frame: view.bounds, configuration: configuration)
        bookWebView.offersHighlightMatch = { [weak self] in self?.effectiveViewMode() == .compare }
        bookWebView.onHighlightMatch = { [weak self] in self?.highlightSelectedMatch() }
        webView = bookWebView
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.scrollView.delegate = self
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = true
        webView.scrollView.showsHorizontalScrollIndicator = false
        webView.scrollView.showsVerticalScrollIndicator = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        view.addSubview(webView)

        let tap = TaiyakuBookTapRecognizer(target: self, action: #selector(handleTap(_:)))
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

    /// Ends what is under way on the page. From here on the reader is not ready, until `finishOpeningDocument` has
    /// taken a new document, or the one on screen with its sides exchanged, to `targetAnchor`.
    private func beginOpening(at targetAnchor: TaiyakuBookAnchor, suppressProgressEmit: Bool) {
        // The page that is leaving belongs to the document that goes.
        settlePageTransition(liftingCover: true)
        panelCover?.pageWillChange()
        // A load that saves nothing by itself leaves the report of the one it replaces to be made.
        suppressNextProgressEmit = suppressProgressEmit && (isDocumentReady || suppressNextProgressEmit)
        documentGeneration &+= 1
        isDocumentReady = false
        hasDocumentFailed = false
        pageHoldsThePlace = false
        // Nothing is lit in a new document, and an exchange of the sides puts out what is.
        currentSentenceHighlight = nil
        currentScrollProgress = 0.0
        placeOffset = nil
        isRelayingOut = false
        // A page without the match's edition would mark the block of the same number in another one.
        if pendingSearchHit?.editionKey != activeEditionKey {
            pendingSearchHit = nil
            hasActiveSearchHighlight = false
        }
        cancelScrollAnchorSync()
        pendingNavigationAnchor = TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: Self.clampBlockIndex(targetAnchor.blockIndex, blockCount: activeBlockCount),
            charOffsetInBlock: max(0, targetAnchor.charOffsetInBlock),
            isBookStart: targetAnchor.isBookStart
        )
        currentAnchor = pendingNavigationAnchor!
    }

    /// - Parameter keepsPageInView: Whether the page that leaves is still there to be shown until the new one is.
    private func reloadDocument(
        targetAnchor: TaiyakuBookAnchor,
        suppressProgressEmit: Bool,
        keepsPageInView: Bool = true
    ) {
        guard !isCleanedUp, webView != nil else { return }
        let hasAPageInView = keepsPageInView && (isDocumentReady || pageHoldsThePlace || awaitedPageSize != nil)
        // Under a turn's cover the web view shows a page that WebKit may not have painted.
        let coveringPage = pageCover
        // Before the document counts as gone: from then on the scroll view is put at no page.
        let waitsForAPaint = hasAPageInView && (awaitedPageSize != nil || endSlide())
        // A load that replaces a waiting one takes over its page, and the size which that page is laid out for.
        let pageSize = awaitedPageSize ?? webView.bounds.size
        awaitedPageSize = waitsForAPaint ? pageSize : nil
        beginOpening(at: targetAnchor, suppressProgressEmit: suppressProgressEmit)
        // The page it shows may be another than the one to come, and that one takes longer.
        editionPicture?.fade(to: pageColor)
        documentLoadCount += 1
        lastHandledReadyGeneration = nil
        loadedPair = nil
        firstEditionOnPage = nil

        let host = schemeHandler.rotateHost()
        let metrics = resolvedViewportMetrics()
        resizeDebounceState.recordApplied(metrics)
        givenStyle = (
            styleCSS(for: metrics), pageGeometry(for: metrics), metrics, preferences.hideInterlinearTranslation
        )
        let effectiveMode = effectiveViewMode()
        let isVertical = isVerticalMode(effectiveMode: effectiveMode)
        documentLayout = (preferences.layoutMode == .paged, isVertical)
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
        let expectedGeneration = documentGeneration
        let layAndLoad: @MainActor () -> Void = { [weak self] in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            self.awaitedPageSize = nil
            if hasAPageInView, self.editionPicture == nil, self.webView.bounds.size == pageSize {
                self.layEditionPicture(.fading(of: self.webView, background: self.pageColor, page: coveringPage))
            }
            self.documentNavigation = self.webView.load(URLRequest(url: url))
        }
        if waitsForAPaint {
            // A snapshot has what is on screen, and there the page still slides.
            afterPaint(ofPage: currentPageIndex, layAndLoad)
        } else {
            layAndLoad()
        }
    }

    private func scheduleResizeStyleFlush() {
        panelCover?.pageWillChange()
        resizeDebounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isCleanedUp else { return }
            guard self.isDocumentReady else { return }
            guard let metrics = self.resizeDebounceState.consumePendingFlush() else {
                // The size changed and changed back. UIKit pulls a page near the content's end inwards when
                // the view grows, and does not bring it back.
                self.returnToCurrentPage()
                self.returnToScrolledPlace()
                self.uncoverOncePainted()
                return
            }
            // Safe areas can change without the view's size, which is what has a scroll read.
            self.readUnreadScroll()
            self.applyStyleLive(keepsPlace: true, metricsOverride: metrics)
        }
        resizeDebounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    /// - Parameter keepsPlace: Whether the page goes back to the place that the bridge has of the reader's last scroll,
    ///   turn or jump. Read anew each time, the place would move with every change: a scrolling book shows 24 points of
    ///   the text before it.
    private func applyStyleLive(keepsPlace: Bool, metricsOverride: BookViewportMetrics? = nil) {
        liveStyleUpdateCount += 1
        panelCover?.pageWillChange()
        let metrics = metricsOverride ?? resolvedViewportMetrics()
        // Otherwise the next layout pass sees a difference and reflows the page again.
        resizeDebounceState.recordApplied(metrics)
        let effectiveMode = effectiveViewMode()
        let isVertical = isVerticalMode(effectiveMode: effectiveMode)
        let css = styleCSS(for: metrics)
        let geometry = pageGeometry(for: metrics)
        // An exchange of the sides keeps the document, and compares what is wanted by then with what it has.
        givenStyle = (css, geometry, metrics, preferences.hideInterlinearTranslation)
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
          \(keepsPlace ? "true" : "false"),
          \(Self.jsLiteral(geometry))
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
            guard isPaged else {
                if self.relayoutGeneration == relayout { self.uncoverOncePainted() }
                return
            }
            // A newer relayout waits for a page of its own, and each wait asks WebKit for paint after paint.
            self.afterScrollViewFollows(orOnce: { [weak self] in self?.relayoutGeneration != relayout }) { [weak self] in
                guard let self, self.relayoutGeneration == relayout else { return }
                self.endRelayout()
                self.returnToCurrentPage()
                self.uncoverOncePainted()
            }
        }
    }

    /// Also ends the wait of the relayout under way, if there is one.
    private func endRelayout() {
        relayoutGeneration &+= 1
        // A swipe can have begun since the relayout did.
        voidSwipe()
        isRelayingOut = false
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
            // A document that is being replaced can still finish loading and say "ready". Each load has a host of
            // its own, and WebKit names the sender's: nothing the document does can change it.
            guard message.frameInfo.isMainFrame,
                  message.frameInfo.securityOrigin.host == currentDocumentURL?.host
            else {
                return
            }
            // bridge.prepare(...) emits a second "ready" event; handle it once per document load.
            guard lastHandledReadyGeneration != documentGeneration else { return }
            lastHandledReadyGeneration = documentGeneration
            handleDocumentReady(initialMetrics: body)
        } else if type == "key" {
            landingReturnsLeft = nil
        }
    }

    private func handleDocumentReady(initialMetrics: [String: Any]) {
        guard !isCleanedUp else { return }
        let expectedGeneration = documentGeneration
        // The size that the page's CSS has. The bridge counts pages by its width, and a size changed since then
        // reaches both together (`applyChangesMadeWhileLoading`).
        let metrics = givenStyle?.metrics ?? resolvedViewportMetrics()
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
            if effectiveMode == .compare, let companion = self.companionEditionKey {
                self.loadedPair = [self.activeEditionKey, companion]
                self.firstEditionOnPage = self.activeEditionKey
            }

            self.openDocument()
        }
    }

    /// Gives a prepared document what has changed since it was asked for, then takes it to the reader's place.
    private func openDocument() {
        applyChangesMadeWhileLoading()
        let target = pendingNavigationAnchor ?? currentAnchor
        if let searchHit = pendingSearchHit {
            openDocument(at: target, searchHit: searchHit)
        } else {
            openDocument(at: target)
        }
    }

    private func openDocument(at target: TaiyakuBookAnchor, searchHit: TaiyakuBookSearchHit) {
        applySearchHitJS(searchHit, emitProgress: false) { [weak self] place in
            guard let self else { return }
            // The page to wait for is the one that the match is on.
            if case let .success(value) = place, let dict = value as? [String: Any] {
                self.updateMetrics(from: dict)
            }
            self.finishOpeningOnceTheScrollViewFollows(at: target, searchHit: searchHit, place: place)
        }
    }

    private func openDocument(at target: TaiyakuBookAnchor) {
        let expectedGeneration = documentGeneration
        scrollToAnchor(target, highlightLanding: false, emitProgress: false) { [weak self] in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            self.finishOpeningOnceTheScrollViewFollows(at: target)
        }
    }

    /// The web page scrolls first and the scroll view follows with one of WebKit's next commits: a turn
    /// made before then would be undone by it.
    private func finishOpeningOnceTheScrollViewFollows(
        at target: TaiyakuBookAnchor,
        searchHit: TaiyakuBookSearchHit? = nil,
        place: Result<Any, any Error>? = nil
    ) {
        isProgrammaticScroll = true
        // At another width the scroll view stands at no page, and the document is laid out anew anyway.
        let hasAnotherWidth: @MainActor () -> Bool = { [weak self] in
            guard let self, let given = self.givenStyle else { return false }
            return Double(self.webView.bounds.width) != given.metrics.width
        }
        // WebKit leaves the scroll view at the old document's offset until the new one's first paint and sets it to 0
        // with that. In a swap the old offset is about the right page, so only a paint tells the two apart. In a
        // scrolling book the move to 0 is no scroll of the reader's, and before the reader is ready none is noted.
        afterScrollViewFollows(waitingForAPaint: true, orOnce: hasAnotherWidth) { [weak self] in
            guard let self else { return }
            self.isProgrammaticScroll = false
            self.finishOpeningDocument(at: target, searchHit: searchHit, place: place)
        }
    }

    /// Makes the reader ready, or opens the document anew if something else has been asked for by now. Until then
    /// the page and the metrics can belong to a layout or a place that is about to go: a turn made there, or a
    /// report of it, would save a wrong place.
    private func finishOpeningDocument(
        at target: TaiyakuBookAnchor,
        searchHit: TaiyakuBookSearchHit? = nil,
        place: Result<Any, any Error>? = nil
    ) {
        let isStillWanted = pendingSearchHit == searchHit && (pendingNavigationAnchor ?? target) == target
        // The place is pages away from a page without text of the active edition. The page stays all the same.
        let keepsPage = isStillWanted && pageHoldsThePlace && !placeIsOnPage
        let isLaidOutAnew = applyChangesMadeWhileLoading(keepsPage: keepsPage)
        guard isStillWanted, !isLaidOutAnew else {
            if keepsPage {
                // Laying out a long book can take longer than the wait for the scroll view. WebKit answers in the
                // order it is asked, and this answer comes also after a pass that has failed.
                let expectedGeneration = documentGeneration
                webView.evaluateJavaScript("true", in: nil, in: Self.bridgeWorld) { [weak self] _ in
                    guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
                    self.finishOpeningOnceTheScrollViewFollows(at: target)
                }
            } else {
                openDocument()
            }
            return
        }
        let emitsProgress = !suppressNextProgressEmit
        let highlightsLanding = pendingHighlightLanding
        pendingNavigationAnchor = nil
        pendingSearchHit = nil
        suppressNextProgressEmit = false
        pendingHighlightLanding = false
        isDocumentReady = true
        // A late change can still wait for the scroll view to come to the page where this opening has seen it. A turn
        // asked for until then would be refused.
        if isRelayingOut {
            endRelayout()
        }
        // A drag under way is a move of the reader's own.
        landingReturnsLeft = webView.scrollView.isDragging ? nil : BookPagedRest.landingReturns
        if preferences.layoutMode == .paged {
            returnToCurrentPage()
        } else {
            // WebKit can have set the scroll view to 0 during the wait, and tells of no further move.
            bringBackToThePlace(webView.scrollView, isOpening: true)
        }
        liftEditionPicture()
        uncoverOncePainted()

        if let place {
            adoptAnchor(from: place, emitProgress: emitsProgress)
        } else {
            currentAnchor = target
            if highlightsLanding {
                highlightLandingSentence(in: target.blockIndex)
            }
            emitSnapshot()
            if emitsProgress {
                emitProgressUpdate()
            }
        }
        if pageHoldsThePlace, preferences.layoutMode == .scroll {
            // The page stays in view while its sides are exchanged, and a finger can have scrolled it since the place
            // was read.
            noteScroll(of: webView.scrollView)
        }
        notifyFirstContentReadyIfNeeded()
        if let pending = scrubCoordinator.chapterDidBecomeReady(loadedChapterIndex: 0) {
            applyScrubAction(pending)
        }
    }

    /// Runs `action` once the scroll view stands at the page that the web page has scrolled to, or after
    /// `Self.scrollFollowWait` when that takes longer. It also runs once `isPointless` says so. Both are asked only
    /// after a paint, or once the wait for one has been given up.
    ///
    /// - Parameter waitingForAPaint: Whether the first paint is waited for as long as `Self.scrollFollowWait`.
    ///   Otherwise it is given up as soon as any other.
    private func afterScrollViewFollows(
        waitingForAPaint: Bool = false,
        orOnce isPointless: @escaping @MainActor () -> Bool = { false },
        _ action: @escaping @MainActor () -> Void
    ) {
        let expectedGeneration = documentGeneration
        let deadline = ProcessInfo.processInfo.systemUptime + Self.scrollFollowWait
        func check(paintTimeoutMilliseconds: Int = 180) {
            webView.afterPaintCommit(
                fallbackWorld: Self.bridgeWorld,
                timeoutMilliseconds: paintTimeoutMilliseconds
            ) { [weak self] in
                guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
                if self.scrollViewStandsAtCurrentPage
                    || isPointless()
                    || ProcessInfo.processInfo.systemUptime >= deadline
                {
                    action()
                } else {
                    check()
                }
            }
        }
        if waitingForAPaint {
            check(paintTimeoutMilliseconds: Int(Self.scrollFollowWait * 1_000))
        } else {
            check()
        }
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

    /// Settings and sizes go only to a page that is ready, so one changed before that is missing from the document.
    /// Returns whether the page is laid out anew.
    ///
    /// - Parameter keepsPage: Whether the page goes back to the place that the bridge has saved, as in `applyStyleLive`.
    @discardableResult
    private func applyChangesMadeWhileLoading(keepsPage: Bool = false) -> Bool {
        guard let given = givenStyle else { return false }
        let hidesTranslation = preferences.hideInterlinearTranslation
        if effectiveViewMode() == .interlinear, given.hidesTranslation != hidesTranslation {
            sendHideTranslation(hidesTranslation)
        }
        // Outside a window the safe area is zero. The layout pass on entering one brings the size.
        var metrics = view.window == nil ? given.metrics : resolvedViewportMetrics()
        // Page n stands at n times the width laid out, so in pages a width that is a point off counts too.
        let hasOtherPageWidth = preferences.layoutMode == .paged && metrics.width != given.metrics.width
        if !hasOtherPageWidth, !BookResizeDebounceState.differsSignificantly(given.metrics, metrics) {
            metrics = given.metrics
        }
        let css = styleCSS(for: metrics)
        let geometry = pageGeometry(for: metrics)
        givenStyle = (css, geometry, metrics, hidesTranslation)
        guard metrics != given.metrics || css != given.css || geometry != given.geometry else {
            // A size noted during the load would hide the same size from the next layout pass.
            resizeDebounceState.cancelPending()
            return false
        }
        applyStyleLive(keepsPlace: keepsPage, metricsOverride: metrics)
        return true
    }

    private func styleCSS(for metrics: BookViewportMetrics) -> String {
        let effectiveMode = effectiveViewMode()
        return TaiyakuBookHTMLGenerator.makeStyleCSS(
            mode: effectiveMode,
            preferences: preferences,
            viewport: metrics,
            isVertical: isVerticalMode(effectiveMode: effectiveMode),
            hideInterlinearTranslation: preferences.hideInterlinearTranslation,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
    }

    private func pageGeometry(for metrics: BookViewportMetrics) -> BookPageGeometry {
        let effectiveMode = effectiveViewMode()
        return TaiyakuBookHTMLGenerator.makePageGeometry(
            mode: effectiveMode,
            preferences: preferences,
            viewport: metrics,
            isVertical: isVerticalMode(effectiveMode: effectiveMode)
        )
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
        cancelScrollAnchorSync()
        landingReturnsLeft = nil
        let expectedGeneration = documentGeneration
        let escapedEdition = Self.jsStringLiteral(anchor.editionKey)
        // A swap back opens the page that the reader left, where the web page holds its text already. A jump is a move.
        let keepsText = !isDocumentReady && pageHoldsThePlace
        let js = "window.__taiyakuBookBridge && window.__taiyakuBookBridge.scrollToBlock(\(anchor.blockIndex), \(anchor.charOffsetInBlock), { editionKey: \(escapedEdition), keepsText: \(keepsText), isBookStart: \(anchor.isBookStart) })"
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
            // A jump asked for on the way here is where the document goes next, and a document that replaces this one
            // starts from `currentAnchor`.
            self.currentAnchor = self.pendingNavigationAnchor ?? anchor
            self.placeIsOnPage = true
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

    /// Adopts the place it lands on, or hands it to `landing` instead.
    private func applySearchHitJS(
        _ hit: TaiyakuBookSearchHit,
        emitProgress: Bool,
        landing: ((Result<Any, any Error>) -> Void)? = nil
    ) {
        let expectedGeneration = documentGeneration
        hasActiveSearchHighlight = true
        landingReturnsLeft = nil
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
            if let landing {
                landing(result)
            } else {
                self.adoptAnchor(from: result, emitProgress: emitProgress)
            }
        }
    }

    /// Reads the anchor of `pageOverride`, the page the reader has just turned to, or of the page on screen.
    ///
    /// WebKit hands the web page a new scroll offset some time after the scroll view takes it. The page
    /// number that comes back with a turn's anchor can therefore be that of the page before, and taking it
    /// would undo the turn.
    private func syncAnchorFromWebView(pageOverride: Int? = nil, emitProgress: Bool) {
        guard isDocumentReady, !isCleanedUp else { return }
        // The reader has moved, though the place is not known before the web page answers.
        wayBack = nil
        placeIsOnPage = false
        let expectedGeneration = documentGeneration
        webView.evaluateJavaScript(savePlaceJS(pageOverride.map(Double.init)), in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            // A later turn has a sync of its own on the way.
            if let pageOverride, self.currentPageIndex != pageOverride { return }
            self.adoptAnchor(from: result, keepingPage: pageOverride, emitProgress: emitProgress)
        }
    }

    /// - Parameter position: A page, or in a scrolling book how far into the text; the web page's own when it is nil.
    private func savePlaceJS(_ position: Double?) -> String {
        "window.__taiyakuBookBridge && window.__taiyakuBookBridge.savePlace(\(position.map { "\($0)" } ?? ""))"
    }

    /// Whether a scrolling book's text runs in lines of a new length while the reader has not yet put it back at its
    /// place. What stands at the scroll offset then is not what the reader scrolled to.
    private var isScrollingBookResizing: Bool {
        guard preferences.layoutMode == .scroll, let laidOut = resizeDebounceState.lastAppliedMetrics else { return false }
        return abs(laidOut.width - Double(webView.bounds.width)) > 1
            || abs(laidOut.height - Double(webView.bounds.height)) > 1
    }

    /// Has the web page note the place of a scroll that it has not been asked about yet. Called before the text is laid
    /// out anew, as the scroll says nothing about the place afterwards.
    ///
    /// The scroll view's offset is sent along, because the web page can still have the one before it.
    private func readUnreadScroll() {
        // Without the timer the web page has been asked. Asked again, it could have laid the text out anew by then.
        guard isDocumentReady, !isCleanedUp, let offset = unreadScroll, let timer = scrollAnchorWorkItem else { return }
        timer.cancel()
        scrollAnchorWorkItem = nil
        placeOffset = offset
        webView.evaluateJavaScript(savePlaceJS(offset), in: nil, in: Self.bridgeWorld) { [weak self] result in
            // A jump or a later scroll has a place of its own.
            guard let self, !self.isCleanedUp, self.unreadScroll == offset else { return }
            self.unreadScroll = nil
            if self.isDocumentReady {
                self.adoptAnchor(from: result, emitProgress: true)
            } else {
                self.openAtThePlace(from: result)
            }
        }
    }

    /// Has the document that is loading open at the place that the one before it has answered, as for a jump.
    private func openAtThePlace(from result: Result<Any, any Error>) {
        guard case let .success(value) = result, let dict = value as? [String: Any],
              let edition = dict["editionKey"] as? String, book.editions[edition] != nil
        else {
            return
        }
        currentAnchor = anchor(from: dict)
        pendingNavigationAnchor = currentAnchor
        // The place noted when the edition changed is the one before the scroll.
        wayBack = wayBack?.left.editionKey == edition ? (readAnchor(from: dict), currentAnchor) : nil
        // The load may be one that saves nothing, but a place the reader scrolled to is saved.
        suppressNextProgressEmit = false
        emitSnapshot()
    }

    /// Loads the document anew at the reader's place, for another layout, view, edition or copy of the book.
    private func reloadAtTheReadersPlace(suppressProgressEmit: Bool = false) {
        readUnreadScroll()
        // The page that leaves answers while the next one loads, or the one after that.
        let unanswered = unreadScroll
        reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: suppressProgressEmit)
        unreadScroll = unanswered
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
            currentAnchor = anchor(from: dict)
            placeIsOnPage = dict["isOnPage"] as? Bool ?? false
        }
        emitSnapshot()
        if emitProgress {
            emitProgressUpdate()
        }
    }

    private func anchor(from dict: [String: Any]) -> TaiyakuBookAnchor {
        let read = readAnchor(from: dict)
        guard read.editionKey == activeEditionKey else {
            return counterpart(of: read, in: activeEditionKey)
        }
        return TaiyakuBookAnchor(
            editionKey: activeEditionKey,
            blockIndex: Self.clampBlockIndex(read.blockIndex, blockCount: activeBlockCount),
            charOffsetInBlock: read.charOffsetInBlock,
            isBookStart: read.isBookStart
        )
    }

    /// The place in the bridge's answer as it is, in whichever edition the web page has first.
    private func readAnchor(from dict: [String: Any]) -> TaiyakuBookAnchor {
        TaiyakuBookAnchor(
            editionKey: (dict["editionKey"] as? String) ?? activeEditionKey,
            blockIndex: (dict["blockIndex"] as? NSNumber)?.intValue ?? currentAnchor.blockIndex,
            charOffsetInBlock: (dict["charOffsetInBlock"] as? NSNumber)?.intValue ?? 0,
            isBookStart: dict["isBookStart"] as? Bool ?? false
        )
    }

    // MARK: - Paging & Scrubbing

    private func applyScrubAction(_ action: BookScrubAction) {
        switch action {
        case let .jumpInCurrentChapter(progress, emitProgress):
            sameChapterScrubThrottleWorkItem?.cancel()
            sameChapterScrubThrottleWorkItem = nil
            wayBack = nil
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
                reachVolumeBoundary(
                    forward ? .next : .previous,
                    anchor,
                    interaction,
                    began: beganUptime ?? ProcessInfo.processInfo.systemUptime
                )
                return
            }
            settlePageTransition()
            landingReturnsLeft = nil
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
                reachVolumeBoundary(
                    forward ? .next : .previous,
                    anchor,
                    interaction,
                    began: beganUptime ?? ProcessInfo.processInfo.systemUptime
                )
                return
            }
            landingReturnsLeft = nil
            if forward || lastTurnBeganUptime != nil || !isAtTheFirstLetter {
                markUserNavigationBegan(beganUptime ?? ProcessInfo.processInfo.systemUptime)
            }
            isProgrammaticScroll = true
            scrollView.setContentOffset(CGPoint(x: targetX, y: 0), animated: !UIAccessibility.isReduceMotionEnabled)
            scheduleScrollAnchorSync(after: 0.25)
            unreadStep = CGPoint(x: targetX, y: 0)
        } else {
            let height = max(120.0, Double(webView.bounds.height))
            let step = height * 0.88
            let maxY = max(0.0, Double(scrollView.contentSize.height) - Double(webView.bounds.height))
            let currentY = Double(scrollView.contentOffset.y)
            let targetY = forward ? min(maxY, currentY + step) : max(0.0, currentY - step)
            if abs(targetY - currentY) < 1.0 {
                reachVolumeBoundary(
                    forward ? .next : .previous,
                    anchor,
                    interaction,
                    began: beganUptime ?? ProcessInfo.processInfo.systemUptime
                )
                return
            }
            landingReturnsLeft = nil
            if forward || lastTurnBeganUptime != nil || !isAtTheFirstLetter {
                markUserNavigationBegan(beganUptime ?? ProcessInfo.processInfo.systemUptime)
            }
            isProgrammaticScroll = true
            scrollView.setContentOffset(CGPoint(x: 0, y: targetY), animated: !UIAccessibility.isReduceMotionEnabled)
            scheduleScrollAnchorSync(after: 0.25)
            unreadStep = CGPoint(x: 0, y: targetY)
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
        // Not on top, where it would show over the cover of a moving panel.
        view.insertSubview(cover, aboveSubview: webView)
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
        if isDocumentReady {
            // WebKit can drop a selection before the web page is asked about the tap.
            webView.evaluateJavaScript(
                "window.__taiyakuBookBridge && window.__taiyakuBookBridge.noteSelection()",
                in: nil,
                in: Self.bridgeWorld,
                completionHandler: nil
            )
        }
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

    @objc private func handleTap(_ gesture: TaiyakuBookTapRecognizer) {
        guard gesture.state == .ended, !isCleanedUp, isDocumentReady else { return }
        let touchDuration = gesture.touchDuration
        if touchDuration != nil {
            // Stopping the page is all that such a touch is for.
            guard !didTouchStopAPage else { return }
        }
        // The web page knows whether the finger was on something that takes a slow press as well.
        let isHold = touchDuration.map { $0 >= TaiyakuBookTapRouter.longestTap } ?? false
        let tapUptime = ProcessInfo.processInfo.systemUptime
        let viewPoint = gesture.location(in: view)
        let webPoint = gesture.location(in: webView)
        let timestampMs = Int((tapUptime * 1_000.0).rounded())
        let expectedGeneration = documentGeneration
        // The note is the last touch's. A tap without a touch takes its own.
        let note = touchDuration == nil ? "window.__taiyakuBookBridge.noteSelection(), " : ""
        let js = "window.__taiyakuBookBridge && (\(note)window.__taiyakuBookBridge.handleTapAt(\(webPoint.x), \(webPoint.y), \(isHold)))"

        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp else { return }
            // One touch can end as a swipe and as a tap: a tap may move 45 points, and a flick need not go
            // that far. The swipe has turned the page, and the tap would turn it again.
            if let turn = self.lastSwipeTurn, abs(tapUptime - turn) <= Self.oneTouchWindow { return }
            let payload: [String: Any]
            if case let .success(value) = result, let dict = value as? [String: Any] {
                payload = dict
            } else {
                payload = ["kind": "page", "hasSelection": isHold]
            }
            self.routeTapPayload(payload, at: viewPoint, timestampMs: timestampMs)
        }
    }

    private func routeTapPayload(_ payload: [String: Any], at viewPoint: CGPoint, timestampMs: Int) {
        let tapPoint = TaiyakuBookTapPoint(x: Double(viewPoint.x), y: Double(viewPoint.y))
        let hit = parseTapHit(payload)
        let effectiveMode = effectiveViewMode()
        let context = TaiyakuBookTapContext(
            location: tapPoint,
            viewportWidth: Double(view.bounds.width),
            mode: effectiveMode,
            layoutMode: preferences.layoutMode,
            isRTL: isVerticalMode(effectiveMode: effectiveMode),
            hasHighlightedSentencePair: currentSentenceHighlight != nil,
            isHighlightMatchModeOn: isHighlightMatchModeOn,
            isMenuOpen: isMenuOpen,
            hideInterlinearTranslation: preferences.hideInterlinearTranslation,
            hit: hit
        )
        let decision = TaiyakuBookTapRouter.decide(context)

        let anchor = VolumeBoundaryAnchor(
            normalizedX: Double(viewPoint.x / max(1, view.bounds.width)),
            normalizedY: Double(viewPoint.y / max(1, view.bounds.height))
        )

        let tapUptime = Double(timestampMs) / 1_000.0
        switch decision {
        case let .turnPage(forward):
            // No page is turned until a relayout or a jump is over, and the pair then stays with its page.
            if currentSentenceHighlight != nil, !isOffsetUnsettled {
                clearSentenceHighlight()
            }
            performPageTurn(forward: forward, anchor: anchor, interaction: .tap, beganUptime: tapUptime)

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

        case let .lightSentencePair(editionKey, sentenceIndex):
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

    private func highlightSelectedMatch() {
        guard !isCleanedUp, isDocumentReady else { return }
        let expectedGeneration = documentGeneration
        highlightMatchRequest &+= 1
        let request = highlightMatchRequest
        let js = "window.__taiyakuBookBridge && window.__taiyakuBookBridge.takeSelectedSentence()"
        webView.evaluateJavaScript(js, in: nil, in: Self.bridgeWorld) { [weak self] result in
            guard let self, self.documentGeneration == expectedGeneration, !self.isCleanedUp,
                  self.highlightMatchRequest == request,
                  case let .success(value) = result,
                  let sentence = value as? [String: Any],
                  let editionKey = sentence["edition"] as? String,
                  let sentenceIndex = (sentence["sentenceIndex"] as? NSNumber)?.intValue
            else {
                return
            }
            // Here and not in `highlightSentencePair`, which also lights the landing of a jump.
            if self.effectiveViewMode() == .compare {
                self.isHighlightMatchModeOn = true
            }
            self.highlightSentencePair(editionKey: editionKey, sentenceIndex: sentenceIndex)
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
        putOutSentenceHighlight()
        emitSnapshot()
    }

    /// Puts out what is lit, on the page as well: no tap would do it once the reader takes nothing to be lit.
    private func putOutSentenceHighlight() {
        guard currentSentenceHighlight != nil else { return }
        webView.evaluateJavaScript(
            "window.__taiyakuBookBridge && window.__taiyakuBookBridge.clearSentenceHighlight()",
            in: nil,
            in: Self.bridgeWorld,
            completionHandler: nil
        )
        currentSentenceHighlight = nil
    }

    /// For a caller that tells of the new state itself.
    private func leaveHighlightMatchMode() {
        guard isHighlightMatchModeOn else { return }
        isHighlightMatchModeOn = false
        putOutSentenceHighlight()
    }

    /// Reading on at the end turns no page and so would report nothing. In a book that opened there it is the first move,
    /// and it finishes the book.
    private func reachVolumeBoundary(
        _ direction: VolumeBoundaryDirection,
        _ anchor: VolumeBoundaryAnchor?,
        _ interaction: VolumeBoundaryInteraction,
        began: TimeInterval
    ) {
        if direction == .next, lastTurnBeganUptime == nil {
            markUserNavigationBegan(began)
            emitProgressUpdate()
        }
        onReachVolumeBoundary?(direction, anchor, interaction)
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
            let began = swipeBegan ?? ProcessInfo.processInfo.systemUptime
            // The reader's own move, though it turns no page. As the first one, it counts only past the end.
            if lastTurnBeganUptime != nil {
                markSwipeAsTurn()
            }
            let anchor = VolumeBoundaryAnchor(
                normalizedX: Double(fingerAt.x / max(1, view.bounds.width)),
                normalizedY: Double(fingerAt.y / max(1, view.bounds.height))
            )
            reachVolumeBoundary(isNext ? .next : .previous, anchor, .swipe, began: began)
            return
        }
        let page = pagedPageIndex(atOffsetX: targetOffsetX)
        if page != currentPageIndex {
            lastSwipeTurn = ProcessInfo.processInfo.systemUptime
        }
        restOnPagedPage(page)
    }

    /// Takes `page` as the page the book is at, when a swipe has turned to it.
    private func restOnPagedPage(_ page: Int) {
        guard page != currentPageIndex else { return }
        currentPageIndex = page
        markSwipeAsTurn()
        syncAnchorFromWebView(pageOverride: page, emitProgress: true)
    }

    /// Not done when the drag begins: a swipe can turn no page, or begin before the document is ready, and the next report
    /// of an opening or a new layout would then pass for the reader's own turn.
    private func markSwipeAsTurn() {
        guard let swipeBegan else { return }
        markUserNavigationBegan(swipeBegan)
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
        endDrag()
    }

    /// Where a swipe is taking a document of pages, or takes it back to once the finger lets go. Nil at a page's place.
    ///
    /// The preferences can be those of the next document already, so they are not asked how this one is laid out.
    private var endOfSlide: CGPoint? {
        guard let documentLayout, documentLayout.isPaged, isDocumentReady, !isOffsetUnsettled else { return nil }
        let scrollView = webView.scrollView
        let place = pagedOffsetX(forPage: currentPageIndex, isRTL: documentLayout.isVertical)
        guard scrollView.isDecelerating || abs(scrollView.contentOffset.x - place) > 1 else { return nil }
        return CGPoint(x: place, y: 0)
    }

    /// Puts a document of pages at the reader's page if a swipe is still taking it there. The picture for a change of
    /// editions, made on the way, would show parts of two pages for as long as it stands.
    ///
    /// - Returns: Whether it did, and the page is still to be painted at its place.
    private func endSlide() -> Bool {
        guard let place = endOfSlide else { return false }
        if swipe == .underWay {
            swipe = .overtaken
        }
        endDrag()
        isCorrectingOffset = true
        defer { isCorrectingOffset = false }
        webView.scrollView.setContentOffset(place, animated: false)
        return true
    }

    private func endDrag() {
        webView.scrollView.panGestureRecognizer.dropTouch()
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
            bringBackToTheLanding(scrollView)
        case let .putBack(toX: x), let .stop(atX: x):
            scrollView.setContentOffset(CGPoint(x: x, y: 0), animated: false)
        }
    }

    /// Brings a scroll view that rests at another page than the one a document opened at back there, until the
    /// reader has moved the book. WebKit can set the offset to 0 after the reader is ready, and 0 is a page's place.
    private func bringBackToTheLanding(_ scrollView: UIScrollView) {
        guard let returnsLeft = landingReturnsLeft, returnsLeft > 0,
              !scrollView.isDragging, !scrollView.isDecelerating
        else { return }
        let page = pagedPageIndex(atOffsetX: scrollView.contentOffset.x)
        guard page != currentPageIndex else { return }
        guard BookPagedRest.isAstray(page: page, currentPage: currentPageIndex), !canAssistanceScroll() else {
            landingReturnsLeft = nil
            return
        }
        landingReturnsLeft = returnsLeft - 1
        scrollView.setContentOffset(CGPoint(x: pagedOffsetX(forPage: currentPageIndex), y: 0), animated: false)
    }

    /// Brings a scrolling book back to its place from the offset 0, where WebKit can set the scroll view for a new
    /// document, until the reader has moved the book. In a vertical book 0 is the end.
    ///
    /// Only one step from more than a screen away counts as WebKit's. A step within a screen can be a key's or an
    /// assistive technology's that the reader is not told of, and a longer move of theirs passes other offsets first,
    /// which ends the hold. While the document opens, no such move counts, as none is noted before the reader is ready.
    ///
    /// - Returns: Whether the scroll view was set to 0 by WebKit. The place there is not the reader's, also when the
    ///   book is brought back no more.
    @discardableResult
    private func bringBackToThePlace(_ scrollView: UIScrollView, isOpening: Bool = false) -> Bool {
        guard let returnsLeft = landingReturnsLeft, let placeOffset, scrollView.contentOffset == .zero,
              !scrollView.isDragging, !scrollView.isDecelerating, isOpening || !canAssistanceScroll()
        else { return false }
        let isVertical = isVerticalMode()
        let screen = Double(isVertical ? scrollView.bounds.width : scrollView.bounds.height)
        let length = Double(isVertical ? scrollView.contentSize.width : scrollView.contentSize.height)
        let farthest = max(0, length - screen)
        guard abs(placeOffset - (isVertical ? farthest : 0)) > (isOpening ? 2 : screen) else { return false }
        // Until the scroll view has the new document's length, the place can lie past its end.
        guard returnsLeft > 0, placeOffset <= farthest + 2 else { return true }
        landingReturnsLeft = returnsLeft - 1
        isCorrectingOffset = true
        defer { isCorrectingOffset = false }
        let offset = min(placeOffset, farthest)
        scrollView.setContentOffset(isVertical ? CGPoint(x: farthest - offset, y: 0) : CGPoint(x: 0, y: offset), animated: false)
        return true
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

    /// Puts a scrolling book back where its place was last set or asked for, for a text that is laid out as it was then.
    private func returnToScrolledPlace() {
        let scrollView = webView.scrollView
        guard preferences.layoutMode == .scroll, isDocumentReady, !isProgrammaticScroll, !isScrollingBookResizing,
              !scrollView.isDragging, !scrollView.isDecelerating, let place = unreadScroll ?? placeOffset
        else { return }
        let isVertical = isVerticalMode()
        let farthest = isVertical
            ? max(0, Double(scrollView.contentSize.width - scrollView.bounds.width))
            : max(0, Double(scrollView.contentSize.height - scrollView.bounds.height))
        let offset = min(place, farthest)
        let target = isVertical ? CGPoint(x: farthest - offset, y: 0) : CGPoint(x: 0, y: offset)
        // The web page counts in whole points and the scroll view in the screen's pixels.
        guard abs(scrollView.contentOffset.x - target.x) > 2 || abs(scrollView.contentOffset.y - target.y) > 2
        else { return }
        isCorrectingOffset = true
        defer { isCorrectingOffset = false }
        scrollView.setContentOffset(target, animated: false)
    }

    private func pagedOffsetX(forPage page: Int, isRTL: Bool? = nil) -> CGFloat {
        CGFloat(BookChapterBoundaryDetector.contentOffsetX(
            forPage: page,
            viewportWidth: max(1.0, Double(webView.bounds.width)),
            contentWidth: pagedContentWidth,
            pageCount: currentPageCount,
            isRTL: isRTL ?? isVerticalMode()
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
            activeEdition: activeEdition,
            knownIsJapanese: isJapanese(activeEdition, editionKey: activeEditionKey)
        )
    }

    /// Whether `edition`, which `book` holds under `editionKey`, is Japanese. Scrolling asks at every event, and an
    /// edition with no usable language tag is classified by sampling its text, so the answer is kept.
    private func isJapanese(_ edition: TaiyakuBookEdition, editionKey: String) -> Bool {
        if let known = isJapaneseByEditionKey[editionKey] {
            return known
        }
        let resolved = TaiyakuBookEngine.isJapanese(edition: edition)
        isJapaneseByEditionKey[editionKey] = resolved
        return resolved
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

    /// Whether the book ends on the page it begins on. No turn could finish it, so showing it does.
    private var isWholeBookInView: Bool {
        BookChapterBoundaryDetector.isAtBookEnd(
            chapterIndex: 0,
            chapterCount: 1,
            layoutMode: preferences.layoutMode,
            pageInChapter: 0,
            pagesInChapter: currentPageCount,
            chapterProgress: 0,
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
        if preferences.layoutMode == .scroll {
            placeOffset = currentScrollProgress * (currentScrollMaxOffset ?? 0)
        }
    }

    private func pushBackStack(_ anchor: TaiyakuBookAnchor) {
        if savedPlaces.places.last == anchor { return }
        savedPlaces.push(anchor)
    }

    /// Reads the place where a step of a scrolling book has ended. It is otherwise read a moment after the step, and the
    /// text can be laid out sooner than that.
    private func readStepAtOnce() {
        guard unreadStep != nil else { return }
        isProgrammaticScroll = false
        // Only a scroll whose reading is scheduled is read, and the reading takes the place of the timer.
        scheduleScrollAnchorSync(after: 0, scrolledTo: currentScrollProgress * (currentScrollMaxOffset ?? 0))
        readUnreadScroll()
    }

    private func cancelScrollAnchorSync() {
        scrollAnchorWorkItem?.cancel()
        scrollAnchorWorkItem = nil
        unreadScroll = nil
        unreadStep = nil
    }

    private func clearSearchHighlightIfNeeded() {
        guard pendingSearchHit != nil || hasActiveSearchHighlight else { return }
        clearSearchHighlight()
    }

    /// - Parameter offset: How far into the text the reader has scrolled. Without it, the place is read where the web
    ///   page stands by then.
    private func scheduleScrollAnchorSync(after delay: TimeInterval, scrolledTo offset: Double? = nil) {
        scrollAnchorWorkItem?.cancel()
        unreadScroll = offset
        unreadStep = nil
        wayBack = nil
        if offset == nil {
            placeIsOnPage = false
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isCleanedUp else { return }
            guard offset == nil else {
                self.readUnreadScroll()
                return
            }
            self.isProgrammaticScroll = false
            self.unreadStep = nil
            self.syncAnchorFromWebView(emitProgress: true)
        }
        scrollAnchorWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func markUserNavigationBegan(_ uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if lastTurnBeganUptime == nil {
            // The first move counts also where it leads to the place that the opening has reported.
            progressReportGate.reset()
        }
        lastTurnBeganUptime = uptime
        swipeBegan = nil
    }

    private func emitSnapshot() {
        // Every change of view, and of the editions that allow it, is told of here.
        if effectiveViewMode() != .compare {
            leaveHighlightMatchMode()
        }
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
        onProgressChange?(progress, lastTurnBeganUptime ?? (isWholeBookInView ? openedUptime : nil))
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

    private static func jsLiteral(_ geometry: BookPageGeometry) -> String {
        func object(_ declarations: [String: String]) -> String {
            let list = declarations.map { "\(jsStringLiteral($0.key)): \(jsStringLiteral($0.value))" }
            return "{ \(list.joined(separator: ", ")) }"
        }
        return "{ html: \(object(geometry.html)), body: \(object(geometry.body)), "
            + "figures: \(object(geometry.figures)) }"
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
        liftEditionPicture()
        panelCover?.remove()
        reloadDocument(targetAnchor: currentAnchor, suppressProgressEmit: true, keepsPageInView: false)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        documentDidFail(navigation)
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        documentDidFail(navigation)
    }

    /// The reader never becomes ready in a document that has not come, so nothing else would take the picture down.
    private func documentDidFail(_ navigation: WKNavigation?) {
        guard let navigation, navigation === documentNavigation else { return }
        hasDocumentFailed = true
        liftEditionPicture()
        panelCover?.remove()
    }
}

extension TaiyakuBookReaderViewController: WKUIDelegate {
    /// A book loads nothing from the network by itself, and WebKit's preview of a held link loads the page it leads to.
    /// Turning link previews off for the whole view would take the menu that saves a picture, too.
    public func webView(
        _ webView: WKWebView,
        contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
        completionHandler: @escaping @MainActor (UIContextMenuConfiguration?) -> Void
    ) {
        completionHandler(Self.menuWithoutPreview(forLink: elementInfo.linkURL))
    }

    /// WebKit's own items for a link to the web, with no preview. Nil, for anything else, leaves the menu to WebKit.
    static func menuWithoutPreview(forLink url: URL?) -> UIContextMenuConfiguration? {
        guard let url, TaiyakuBookTapRouter.isSafeExternalURL(url) else { return nil }
        return UIContextMenuConfiguration(actionProvider: { UIMenu(children: $0) })
    }
}

extension TaiyakuBookReaderViewController: UIScrollViewDelegate {
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard !isCleanedUp else { return }
        landingReturnsLeft = nil
        if preferences.layoutMode == .paged {
            swipe = .underWay
            swipeBegan = ProcessInfo.processInfo.systemUptime
        }
        guard isDocumentReady else { return }
        if preferences.layoutMode == .paged {
            // The finger moves the page itself, which a cover would hide.
            settlePageTransition(liftingCover: true)
            return
        }
        guard !isProgrammaticScroll else { return }
        guard lastTurnBeganUptime != nil else {
            firstDragBegan = ProcessInfo.processInfo.systemUptime
            return
        }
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
        noteScroll(of: scrollView)
    }

    /// Whether a scroll in a scrolling book that nobody has moved yet is a move. A finger that rests on the page is none,
    /// nor is the way up from the first letter, as a book opens a margin below its top. A pull past the end reads on.
    ///
    /// - Parameter offset: Where the scroll view stands, past either end too.
    private func isFirstMove(to offset: Double, end: Double) -> Bool {
        guard let placeOffset, offset <= end + 2 else { return true }
        return offset > placeOffset + 2 || (offset < placeOffset - 2 && !isAtTheFirstLetter)
    }

    private var isAtTheFirstLetter: Bool {
        currentAnchor.blockIndex == 0 && currentAnchor.charOffsetInBlock == 0
    }

    /// Has the place read where a scrolling book was moved to, once it has rested there for a moment.
    private func noteScroll(of scrollView: UIScrollView) {
        guard !isCleanedUp, isDocumentReady else { return }
        let isVertical = isVerticalMode()
        let maxOffset = isVertical
            ? max(0.0, Double(scrollView.contentSize.width - scrollView.bounds.width))
            : max(0.0, Double(scrollView.contentSize.height - scrollView.bounds.height))
        let rawOffset = isVertical
            ? (maxOffset - Double(scrollView.contentOffset.x))
            : Double(scrollView.contentOffset.y)
        let offset = min(max(0.0, rawOffset), maxOffset)
        // True to the screen whoever moves the book, or its end counts as shown when it is not.
        currentScrollMaxOffset = maxOffset
        currentScrollProgress = maxOffset > 0 ? offset / maxOffset : 0.0
        guard !isProgrammaticScroll, !isCorrectingOffset, !isScrollingBookResizing else { return }
        // VoiceOver, a hardware key and WebKit, which brings a double-tapped paragraph to the middle, move the book
        // without a finger. So does the scroll view itself on its way to a place that the web page has scrolled to.
        if !scrollView.isDragging, !scrollView.isDecelerating {
            guard let placeOffset else { return }
            // The web page counts in whole points and the scroll view in the screen's pixels.
            guard abs(offset - placeOffset) > 2 else {
                // A place that the web page has been asked for is this one.
                if scrollAnchorWorkItem != nil {
                    cancelScrollAnchorSync()
                }
                return
            }
            if bringBackToThePlace(scrollView) { return }
            if unreadScroll == nil, lastTurnBeganUptime != nil || isFirstMove(to: rawOffset, end: maxOffset) {
                markUserNavigationBegan()
            }
        }
        if lastTurnBeganUptime == nil, isFirstMove(to: rawOffset, end: maxOffset) {
            // A drag that began before the book was ready has not been noted. It gets the time of the opening, so that
            // it answers no offer that has come up since.
            markUserNavigationBegan(firstDragBegan ?? openedUptime)
        }
        landingReturnsLeft = nil
        scheduleScrollAnchorSync(after: 0.12, scrolledTo: offset)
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
        noteScroll(of: scrollView)
        readUnreadScroll()
    }

    /// A tap on the status bar reaches the scroll view without a touch, so no picture over the page can take it.
    public func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        editionPicture == nil && !isPageCovered
    }

    public func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        guard preferences.layoutMode == .scroll else {
            guard !isCleanedUp, isDocumentReady, !isProgrammaticScroll, !isPageTransitioning else { return }
            syncAnchorFromWebView(emitProgress: true)
            return
        }
        noteScroll(of: scrollView)
        readUnreadScroll()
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
        // The cover takes a touch from the web view beneath, but not from the recognizer of the view that holds both.
        guard !isPageCovered else { return false }
        if gestureRecognizer === tapGesture {
            prepareForTouch()
        }
        return true
    }
}
#endif
