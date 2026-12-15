#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Foundation
import UIKit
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
    public let canGoBack: Bool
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
        isJapanese: Bool = false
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
        case fade
        case none
    }

    private struct PendingSearchHighlight: Equatable {
        let query: String
        let occurrenceInChapter: Int
        let fallbackUTF16Offset: Int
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
    public var onProgressChange: (@MainActor (ReadingProgress) -> Void)?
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
    private var schemeHandler: EPUBURLSchemeHandler!
    private var transitionSnapshotView: UIView?
    private var pageFlipSnapshotView: UIView?
    private var pageFlipGeneration: UInt64 = 0

    private var currentChapterIndex: Int
    private var currentPageInChapter: Int = 0
    private var currentPagesInChapter: Int = 1
    private var currentChapterProgress: Double
    private var pendingTargetProgress: Double?
    private var pendingTargetFragment: String?
    private var pendingSearchHighlight: PendingSearchHighlight?
    private var inFlightReadyTarget: (progress: Double?, fragment: String?, searchHighlight: PendingSearchHighlight?)?
    private var activeSearchHighlight: (chapterIndex: Int, target: PendingSearchHighlight)?
    private var pendingTransitionDirection: ChapterTransitionDirection = .none
    private var isChapterReady: Bool = false
    private var hasLoadedInitialChapter: Bool = false
    private var hasReportedFirstContentReady: Bool = false
    private var lastAppliedMetrics: BookViewportMetrics?
    private var backStack: [BookLocator] = []
    private var lastReportedProgress: ReadingProgress?
    private var suppressProgressEmit = false
    private var chapterLoadGeneration: UInt64 = 0
    private var searchHighlightGeneration: UInt64 = 0
    private var liveStyleGeneration: UInt64 = 0
    private var dragStartPage: Int = 0
    private var scrollDragStartWasAtBottom = false
    private var scrollDragStartWasAtTop = false
    private var lastDragTouchPointInView: CGPoint?
    private var expectedAnimatedOffsetX: CGFloat?
    private var isJapaneseBook: Bool
    private var prefersVerticalLayout: Bool
    private var needsPostDragVerticalSync = false
    private var layoutMetadataDetectionTask: Task<Void, Never>?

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
            isRTL: isVerticalMode,
            canGoBack: !backStack.isEmpty,
            activeEditionKey: activeEditionKey,
            activeEditionLabel: activeEdition?.label ?? activeEditionKey,
            editions: editions,
            isVertical: isVerticalMode,
            isJapanese: isJapaneseBook
        )
    }

    private var isVerticalMode: Bool {
        preferences.writingDirection.resolvesToVertical(
            isJapanese: isJapaneseBook,
            prefersVertical: prefersVerticalLayout
        )
    }

    public override var prefersStatusBarHidden: Bool {
        false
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
        applyThemeChrome()

        let initialMetrics = currentViewportMetrics()
        schemeHandler = EPUBURLSchemeHandler(
            archive: archive,
            preferences: preferences,
            metrics: initialMetrics,
            isVertical: isVerticalMode
        )

        let contentController = WKUserContentController()
        contentController.add(WeakScriptMessageProxy(target: self), name: "taiyakuBook")

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController = contentController
        configuration.setURLSchemeHandler(schemeHandler, forURLScheme: EPUBURLSchemeHandler.scheme)
        configuration.allowsInlineMediaPlayback = true

        webView = WKWebView(frame: view.bounds, configuration: configuration)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        webView.isOpaque = false
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.scrollView.delegate = self
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.decelerationRate = .fast
        configureScrollViewMode()
        applyThemeChrome()

        view.addSubview(webView)
        emitSnapshot()
        resolveBookLayoutMetadataIfNeeded()
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if isActiveSession {
            becomeFirstResponder()
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard view.bounds.width > 10, view.bounds.height > 10 else { return }

        let metrics = currentViewportMetrics()
        schemeHandler.update(metrics: metrics, isVertical: isVerticalMode)

        if !hasLoadedInitialChapter {
            hasLoadedInitialChapter = true
            lastAppliedMetrics = metrics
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

        if let prev = lastAppliedMetrics,
           (abs(prev.width - metrics.width) > 1.0
            || abs(prev.height - metrics.height) > 1.0
            || abs(prev.topInset - metrics.topInset) > 1.0
            || abs(prev.bottomInset - metrics.bottomInset) > 1.0)
        {
            lastAppliedMetrics = metrics
            applyLiveStyleUpdate(metrics: metrics)
        }
    }

    // MARK: - Public Controls

    /// Applies updated theme, font, spacing, margin, layout, or transition settings live without losing position.
    public func applyPreferences(_ updated: BookReaderPreferences) {
        guard updated != preferences else { return }
        let layoutChanged = updated.layoutMode != preferences.layoutMode
        let cssAffectingChange =
            updated.theme != preferences.theme
            || updated.fontFamily != preferences.fontFamily
            || updated.fontSize != preferences.fontSize
            || updated.lineSpacing != preferences.lineSpacing
            || updated.marginSize != preferences.marginSize
            || updated.textAlignment != preferences.textAlignment
            || updated.layoutMode != preferences.layoutMode
            || updated.twoColumnOnWideScreens != preferences.twoColumnOnWideScreens
            || updated.overridePublisherColors != preferences.overridePublisherColors
            || updated.writingDirection != preferences.writingDirection
            || updated.showFurigana != preferences.showFurigana

        let wasVertical = isVerticalMode
        preferences = updated
        let nowVertical = isVerticalMode
        let verticalChanged = wasVertical != nowVertical

        applyThemeChrome()
        configureScrollViewMode()

        let metrics = currentViewportMetrics()
        schemeHandler.update(preferences: updated, metrics: metrics, isVertical: nowVertical)

        if cssAffectingChange && hasLoadedInitialChapter {
            if layoutChanged {
                // Keep exact progress (and re-apply any active chapter highlight) when toggling
                // between Paged and Scroll modes without writing an unsolicited progress event.
                let preservedSearch = (activeSearchHighlight?.chapterIndex == currentChapterIndex)
                    ? activeSearchHighlight?.target
                    : nil
                let preservedProgress = currentChapterProgress
                loadChapter(
                    index: currentChapterIndex,
                    targetProgress: preservedProgress,
                    fragment: nil,
                    transition: .none,
                    recordBackStack: false,
                    suppressProgressOnReady: true
                )
                if let preservedSearch {
                    pendingTargetProgress = nil
                    pendingSearchHighlight = preservedSearch
                }
            } else if verticalChanged && !isChapterReady {
                reloadCurrentChapterPreservingPendingTarget()
            } else {
                applyLiveStyleUpdate(metrics: metrics, withSnapshotReveal: verticalChanged)
            }
        }

        if verticalChanged {
            emitSnapshot()
        }
    }

    /// Swaps to another loaded EPUB edition while preserving proportional book progress.
    public func switchArchive(
        _ newArchive: EPUBArchive,
        editionKey: String,
        editions updatedEditions: [Edition]
    ) {
        clearSearchHighlight()
        let currentBookFraction = archive.bookProgress(
            chapterIndex: currentChapterIndex,
            chapterProgress: currentChapterProgress
        )
        self.archive = newArchive
        self.editions = updatedEditions
        self.activeEditionKey = editionKey
        self.activeEditionTotalBlocks = updatedEditions.first(where: { $0.key == editionKey })?.pageCount ?? 0
        self.backStack.removeAll()

        self.layoutMetadataDetectionTask?.cancel()
        self.layoutMetadataDetectionTask = nil
        self.isJapaneseBook = newArchive.metadataJapaneseHint ?? false
        self.prefersVerticalLayout = newArchive.metadataVerticalHint ?? false
        self.configureScrollViewMode()

        let mapped = newArchive.location(forBookProgress: currentBookFraction)
        schemeHandler.update(archive: newArchive, isVertical: isVerticalMode)
        loadChapter(
            index: mapped.chapterIndex,
            targetProgress: mapped.chapterProgress,
            fragment: nil,
            transition: .none,
            recordBackStack: false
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
                self.schemeHandler.update(metrics: metrics, isVertical: nowVertical)
                self.configureScrollViewMode()
                if self.hasLoadedInitialChapter {
                    if self.isChapterReady {
                        if self.webView.scrollView.isTracking || self.webView.scrollView.isDragging {
                            self.needsPostDragVerticalSync = true
                        } else {
                            self.needsPostDragVerticalSync = false
                            self.applyLiveStyleUpdate(metrics: metrics, withSnapshotReveal: true)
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
        guard archive.spine.indices.contains(locator.spineIndex) else { return }
        let target = PendingSearchHighlight(
            query: query,
            occurrenceInChapter: locator.occurrenceInChapter,
            fallbackUTF16Offset: locator.utf16Start
        )

        if !hasLoadedInitialChapter {
            currentChapterIndex = locator.spineIndex
            pendingTargetFragment = nil
            pendingTargetProgress = nil
            pendingSearchHighlight = target
            emitSnapshot()
            return
        }

        if locator.spineIndex == currentChapterIndex {
            if recordBackStack {
                pushCurrentLocationToBackStack()
            }
            if isChapterReady {
                pendingSearchHighlight = nil
                applySearchHighlightInCurrentChapter(target)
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
            recordBackStack: recordBackStack
        )
        pendingTargetFragment = nil
        pendingTargetProgress = nil
        pendingSearchHighlight = target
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

    /// Jumps to an overall book progress fraction (`0.0...1.0`), e.g. from the bottom scrubber.
    public func scrubToBookProgress(_ fraction: Double) {
        clearSearchHighlight()
        let target = archive.location(forBookProgress: fraction)
        if target.chapterIndex == currentChapterIndex {
            jumpWithinCurrentChapter(toProgress: target.chapterProgress, animated: false)
        } else {
            loadChapter(
                index: target.chapterIndex,
                targetProgress: target.chapterProgress,
                fragment: nil,
                transition: .none,
                recordBackStack: false
            )
        }
    }

    /// Advances to the next page (or next chapter if on the final page of the current chapter).
    public func turnToNextPage(
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap
    ) {
        guard isChapterReady else { return }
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
        guard isChapterReady else { return }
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
        let animated = preferences.pageTransition != .instant
        webView.scrollView.setContentOffset(targetOffset, animated: animated)
        if !animated {
            syncMetricsFromScrollOffset()
        }
    }

    public func turnToNextChapter(
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap
    ) {
        guard isChapterReady else { return }
        guard currentChapterIndex + 1 < archive.spine.count else {
            if let onReachVolumeBoundary {
                onReachVolumeBoundary(.next, anchor, interaction)
            } else if let onReachEndOfBook {
                onReachEndOfBook()
            } else {
                onNotice?("End of book")
            }
            return
        }
        clearSearchHighlight()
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
        guard isChapterReady else { return }
        guard currentChapterIndex > 0 else {
            if let onReachVolumeBoundary {
                onReachVolumeBoundary(.previous, anchor, interaction)
            } else {
                onNotice?("Start of book")
            }
            return
        }
        clearSearchHighlight()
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
        guard let previous = backStack.popLast() else { return }
        clearSearchHighlight()
        if previous.chapterIndex == currentChapterIndex {
            jumpWithinCurrentChapter(toProgress: previous.chapterProgress, animated: false)
            emitSnapshot()
        } else {
            loadChapter(
                index: previous.chapterIndex,
                targetProgress: previous.chapterProgress,
                fragment: nil,
                transition: .none,
                recordBackStack: false
            )
        }
    }

    public func cleanup() {
        chapterLoadGeneration &+= 1
        searchHighlightGeneration &+= 1
        liveStyleGeneration &+= 1
        needsPostDragVerticalSync = false
        inFlightReadyTarget = nil
        layoutMetadataDetectionTask?.cancel()
        layoutMetadataDetectionTask = nil
        removePageFlipSnapshot()
        pendingSearchHighlight = nil
        activeSearchHighlight = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "taiyakuBook")
        webView?.stopLoading()
    }

    // MARK: - Keyboard Actions

    // Arrow keys follow the active reading progression axis (RTL when vertical Japanese mode is active).
    @objc private func handleRightArrowKey() {
        if isVerticalMode {
            turnToPreviousPage(interaction: .keyboard)
        } else {
            turnToNextPage(interaction: .keyboard)
        }
    }

    @objc private func handleLeftArrowKey() {
        if isVerticalMode {
            turnToNextPage(interaction: .keyboard)
        } else {
            turnToPreviousPage(interaction: .keyboard)
        }
    }

    @objc private func handleNextPageKey() {
        turnToNextPage(interaction: .keyboard)
    }

    @objc private func handlePreviousPageKey() {
        turnToPreviousPage(interaction: .keyboard)
    }

    // MARK: - Internal Rendering & Transitions

    private func currentViewportMetrics() -> BookViewportMetrics {
        let safe = view.safeAreaInsets
        let topPad = max(safe.top + 14, 40)
        let bottomPad = max(safe.bottom + 34, 44)
        return BookViewportMetrics(
            width: Double(view.bounds.width),
            height: Double(view.bounds.height),
            topInset: Double(topPad),
            bottomInset: Double(bottomPad)
        )
    }

    private func applyThemeChrome() {
        let rgb = preferences.theme.backgroundRGB
        let bgColor = UIColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
        view.backgroundColor = bgColor
        webView?.backgroundColor = bgColor
        webView?.underPageBackgroundColor = bgColor
        webView?.scrollView.backgroundColor = bgColor
        setNeedsStatusBarAppearanceUpdate()
    }

    private func configureScrollViewMode() {
        guard let scrollView = webView?.scrollView else { return }
        let isPaged = preferences.layoutMode == .paged
        let isHorizontalAxis = isPaged || isVerticalMode
        scrollView.isPagingEnabled = isPaged
        scrollView.alwaysBounceHorizontal = isHorizontalAxis
        scrollView.alwaysBounceVertical = !isHorizontalAxis
        scrollView.showsHorizontalScrollIndicator = !isPaged && isVerticalMode
        scrollView.showsVerticalScrollIndicator = !isPaged && !isVerticalMode
    }

    private func loadChapter(
        index: Int,
        targetProgress: Double,
        fragment: String?,
        transition: ChapterTransitionDirection,
        recordBackStack: Bool,
        suppressProgressOnReady: Bool = false
    ) {
        guard archive.spine.indices.contains(index) else {
            notifyFirstContentReadyOnce()
            return
        }

        if recordBackStack && hasLoadedInitialChapter {
            pushCurrentLocationToBackStack()
        }

        // Stop residual scroll momentum before capturing snapshot / loading next chapter.
        expectedAnimatedOffsetX = nil
        scrollDragStartWasAtBottom = false
        scrollDragStartWasAtTop = false
        lastDragTouchPointInView = nil
        webView.scrollView.setContentOffset(webView.scrollView.contentOffset, animated: false)

        // Capture a lightweight snapshot before loading so chapter changes never flash blank.
        removeTransitionSnapshot()
        if isChapterReady && transition != .none {
            if let snap = webView.snapshotView(afterScreenUpdates: false) {
                snap.frame = webView.frame
                snap.isUserInteractionEnabled = false
                view.addSubview(snap)
                transitionSnapshotView = snap
            }
        }

        chapterLoadGeneration &+= 1
        searchHighlightGeneration &+= 1
        liveStyleGeneration &+= 1
        suppressProgressEmit = suppressProgressOnReady
        isChapterReady = false
        currentChapterIndex = index
        currentChapterProgress = Self.finiteClamp(targetProgress, min: 0.0, max: 1.0, fallback: 0.0)
        inFlightReadyTarget = nil
        pendingTargetProgress = currentChapterProgress
        pendingTargetFragment = fragment
        pendingTransitionDirection = transition

        let metrics = currentViewportMetrics()
        lastAppliedMetrics = metrics
        schemeHandler.update(preferences: preferences, metrics: metrics, isVertical: isVerticalMode)

        let spineItem = archive.spine[index]
        let chapterURL = EPUBURLSchemeHandler.spineURL(for: spineItem, host: schemeHandler.archiveHost)
        webView.load(URLRequest(url: chapterURL))
        emitSnapshot()
    }

    private func reloadCurrentChapterPreservingPendingTarget() {
        let preservedSearch = pendingSearchHighlight ?? inFlightReadyTarget?.searchHighlight
        let preservedFragment = pendingTargetFragment ?? inFlightReadyTarget?.fragment
        let preservedProgress = pendingTargetProgress ?? inFlightReadyTarget?.progress ?? currentChapterProgress
        loadChapter(
            index: currentChapterIndex,
            targetProgress: preservedProgress,
            fragment: preservedFragment,
            transition: .none,
            recordBackStack: false,
            suppressProgressOnReady: suppressProgressEmit
        )
        if let preservedSearch {
            pendingTargetProgress = nil
            pendingTargetFragment = nil
            pendingSearchHighlight = preservedSearch
        }
    }

    private func pageContentOffset(forPage page: Int) -> CGPoint {
        let width = max(1.0, Double(webView.bounds.width))
        let effectiveContentWidth = max(
            Double(webView.scrollView.contentSize.width),
            Double(max(1, currentPagesInChapter)) * width
        )
        let targetX = BookChapterBoundaryDetector.contentOffsetX(
            forPage: page,
            viewportWidth: width,
            contentWidth: effectiveContentWidth,
            pageCount: currentPagesInChapter,
            isRTL: isVerticalMode
        )
        return CGPoint(x: CGFloat(targetX), y: 0)
    }

    private func moveToPage(_ targetPage: Int) {
        let clamped = min(max(targetPage, 0), max(0, currentPagesInChapter - 1))
        guard clamped != currentPageInChapter else { return }
        liveStyleGeneration &+= 1
        let targetOffset = pageContentOffset(forPage: clamped)

        // Stop any residual deceleration before starting a tap-driven page turn so
        // UIScrollView's snap-back never fights the programmatic scroll.
        if webView.scrollView.isDecelerating {
            webView.scrollView.setContentOffset(webView.scrollView.contentOffset, animated: false)
        }

        switch preferences.pageTransition {
        case .slide:
            if expectedAnimatedOffsetX != nil {
                // Rapid tap while a previous slide is still in flight: jump cleanly to the
                // exact page grid so colliding WKScrollView animations never stall mid-page.
                expectedAnimatedOffsetX = nil
                webView.scrollView.setContentOffset(targetOffset, animated: false)
            } else {
                expectedAnimatedOffsetX = targetOffset.x
                webView.scrollView.setContentOffset(targetOffset, animated: true)
            }
            currentPageInChapter = clamped
            updateProgressFromCurrentPage()
        case .fade:
            expectedAnimatedOffsetX = nil
            let snap = captureOrReusePageFlipSnapshot()
            webView.scrollView.setContentOffset(targetOffset, animated: false)
            currentPageInChapter = clamped
            updateProgressFromCurrentPage()
            if let snap {
                revealPageAfterWebKitPaint(snapshot: snap, animatedFade: true)
            }
        case .instant:
            expectedAnimatedOffsetX = nil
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
        snap.isUserInteractionEnabled = false
        view.addSubview(snap)
        pageFlipSnapshotView = snap
        return snap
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
            UIView.animate(withDuration: 0.16, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                snap.alpha = 0
            } completion: { _ in
                snap.removeFromSuperview()
            }
        } else {
            snap.removeFromSuperview()
        }
    }

    private func afterWebKitPaintCommit(_ action: @escaping @MainActor () -> Void) {
        @MainActor
        final class OnceGate {
            var fired = false
        }

        let gate = OnceGate()
        let fireOnce: @MainActor () -> Void = {
            guard !gate.fired else { return }
            gate.fired = true
            action()
        }

        // Wait for WebKit to commit layout and paint a frame at the updated scroll offset so
        // rapid instant/fade jumps and live reflows never read stale contentSize or flash blank.
        webView.callAsyncJavaScript(
            "return await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve(true))));",
            arguments: [:],
            in: nil,
            in: .page
        ) { _ in
            Task { @MainActor in
                fireOnce()
            }
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard self != nil else { return }
            fireOnce()
        }
    }

    private func removePageFlipSnapshot() {
        pageFlipGeneration &+= 1
        pageFlipSnapshotView?.removeFromSuperview()
        pageFlipSnapshotView = nil
    }

    private func completeChapterTransition() {
        guard let snap = transitionSnapshotView else { return }
        transitionSnapshotView = nil

        let direction = pendingTransitionDirection
        pendingTransitionDirection = .none

        switch preferences.pageTransition {
        case .instant:
            snap.removeFromSuperview()
        case .fade:
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                snap.alpha = 0
            } completion: { _ in
                snap.removeFromSuperview()
            }
        case .slide:
            let width = view.bounds.width
            // Slide direction follows the reading progression axis (RTL in vertical Japanese mode).
            let shift: CGFloat
            switch direction {
            case .forward: shift = isVerticalMode ? width : -width
            case .backward: shift = isVerticalMode ? -width : width
            case .fade:
                UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                    snap.alpha = 0
                } completion: { _ in
                    snap.removeFromSuperview()
                }
                return
            case .none: shift = 0
            }
            if shift == 0 {
                snap.removeFromSuperview()
                return
            }
            webView.transform = CGAffineTransform(translationX: -shift, y: 0)
            UIView.animate(
                withDuration: 0.25,
                delay: 0,
                options: [.curveEaseOut, .allowUserInteraction]
            ) {
                snap.transform = CGAffineTransform(translationX: shift, y: 0)
                self.webView.transform = .identity
            } completion: { _ in
                snap.removeFromSuperview()
            }
        }
    }

    private func removeTransitionSnapshot() {
        removePageFlipSnapshot()
        transitionSnapshotView?.removeFromSuperview()
        transitionSnapshotView = nil
        webView?.transform = .identity
    }

    private func applyLiveStyleUpdate(metrics: BookViewportMetrics, withSnapshotReveal: Bool = false) {
        let vertical = isVerticalMode
        let css = BookThemeCSSGenerator.makeCSS(preferences: preferences, metrics: metrics, isVertical: vertical)
        let isPaged = preferences.layoutMode == .paged
        let escapedCSS = jsStringLiteral(css)
        let js = "window.__taiyakuReader && window.__taiyakuReader.applyStyle(\(escapedCSS), \(metrics.width), \(metrics.height), \(isPaged ? "true" : "false"), \(vertical ? "true" : "false"))"

        if withSnapshotReveal {
            expectedAnimatedOffsetX = nil
            if webView.scrollView.isDecelerating {
                webView.scrollView.setContentOffset(webView.scrollView.contentOffset, animated: false)
            }
        }
        liveStyleGeneration &+= 1
        let expectedStyleGeneration = liveStyleGeneration
        let expectedLoadGeneration = chapterLoadGeneration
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
                return
            }
            let metricsDict = result as? [String: Any]
            self.applyMetricsDictionary(metricsDict, emitProgress: false)

            let reportedScrollWidth = (metricsDict?["scrollWidth"] as? Double)
                ?? (metricsDict?["scrollWidth"] as? NSNumber)?.doubleValue
            self.waitForWebKitLayoutAndSyncLiveStyle(
                expectedLoadGeneration: expectedLoadGeneration,
                expectedStyleGeneration: expectedStyleGeneration,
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
                && !self.webView.scrollView.isTracking
                && !self.webView.scrollView.isDragging
                && !self.webView.scrollView.isDecelerating
                && self.expectedAnimatedOffsetX == nil

            let contentSizePending = allowContentSizeRetry
                && canSyncOffset
                && self.isVerticalMode
                && (reportedScrollWidth.map {
                    $0.isFinite && abs(Double(self.webView.scrollView.contentSize.width) - $0) > 4.0
                } ?? false)

            if contentSizePending {
                self.waitForWebKitLayoutAndSyncLiveStyle(
                    expectedLoadGeneration: expectedLoadGeneration,
                    expectedStyleGeneration: expectedStyleGeneration,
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

            guard let snap,
                  let expectedFlipGeneration,
                  self.chapterLoadGeneration == expectedLoadGeneration,
                  self.pageFlipGeneration == expectedFlipGeneration,
                  self.pageFlipSnapshotView === snap
            else {
                return
            }

            if didAdjustOffset {
                self.revealPageAfterWebKitPaint(snapshot: snap, animatedFade: true)
            } else {
                self.fadeOutPageFlipSnapshot(snap, animatedFade: true)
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

    private func jumpWithinCurrentChapter(toProgress fraction: Double, animated: Bool) {
        liveStyleGeneration &+= 1
        let clamped = Self.finiteClamp(fraction, min: 0.0, max: 1.0, fallback: 0.0)
        if preferences.layoutMode == .paged {
            let targetPage = currentPagesInChapter > 1
                ? Int((clamped * Double(currentPagesInChapter - 1)).rounded())
                : 0
            let offset = pageContentOffset(forPage: targetPage)
            webView.scrollView.setContentOffset(offset, animated: animated)
            currentPageInChapter = targetPage
            updateProgressFromCurrentPage()
        } else {
            let js = "window.__taiyakuReader && window.__taiyakuReader.scrollToProgress(\(clamped))"
            webView.evaluateJavaScript(js) { [weak self] result, _ in
                guard let self else { return }
                self.applyMetricsDictionary(result as? [String: Any], emitProgress: true)
            }
        }
    }

    private func scrollToFragment(_ fragment: String) {
        liveStyleGeneration &+= 1
        let escaped = jsStringLiteral(fragment)
        let js = "window.__taiyakuReader && window.__taiyakuReader.scrollToFragment(\(escaped))"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self else { return }
            self.applyMetricsDictionary(result as? [String: Any], emitProgress: true)
        }
    }

    private func makeHighlightSearchMatchJS(_ target: PendingSearchHighlight) -> String {
        let escapedQuery = jsStringLiteral(target.query)
        return "window.__taiyakuReader && window.__taiyakuReader.highlightSearchMatch(\(escapedQuery), \(target.occurrenceInChapter), \(target.fallbackUTF16Offset))"
    }

    private func applySearchHighlightInCurrentChapter(_ target: PendingSearchHighlight) {
        expectedAnimatedOffsetX = nil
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
                        animatedFade: self.preferences.pageTransition == .fade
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

        switch type {
        case "ready":
            handleChapterReady(metricsDict: body)
        case "tap":
            if let xFraction = body["xFraction"] as? Double, xFraction.isFinite {
                let yFraction = (body["yFraction"] as? Double).flatMap { $0.isFinite ? $0 : nil }
                let anchor = yFraction.map { VolumeBoundaryAnchor(normalizedX: xFraction, normalizedY: $0) }
                handleTap(atXFraction: xFraction, anchor: anchor)
            }
        default:
            break
        }
    }

    private func handleChapterReady(metricsDict: [String: Any]) {
        liveStyleGeneration &+= 1
        applyMetricsDictionary(metricsDict, emitProgress: false)
        let expectedGeneration = chapterLoadGeneration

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
        } else if let targetProgress = pendingTargetProgress {
            pendingTargetProgress = nil
            if targetProgress <= 0.0001 && !isVerticalMode {
                // Fast path for forward LTR chapter loads: avoid an extra JS IPC round-trip when landing at start.
                inFlightReadyTarget = nil
                let shouldEmit = !suppressProgressEmit
                suppressProgressEmit = false
                webView.scrollView.setContentOffset(.zero, animated: false)
                currentPageInChapter = 0
                currentChapterProgress = 0.0
                isChapterReady = true
                emitSnapshot()
                if shouldEmit {
                    emitProgressUpdate()
                }
                if !hasReportedFirstContentReady {
                    revealChapterAfterWebKitPaint(expectedGeneration: expectedGeneration)
                } else {
                    completeChapterTransition()
                }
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
            if !hasReportedFirstContentReady {
                revealChapterAfterWebKitPaint(expectedGeneration: expectedGeneration)
            } else {
                completeChapterTransition()
            }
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

        var shouldNotifyHighlightCleared = false
        if let searchApplied {
            if searchHighlightGeneration == searchApplied.expectedHighlightGeneration {
                activeSearchHighlight = searchApplied.found
                    ? (chapterIndex: currentChapterIndex, target: searchApplied.target)
                    : nil
                shouldNotifyHighlightCleared = !searchApplied.found
                applyMetricsDictionary(metricsDict, emitProgress: shouldEmit)
            } else {
                activeSearchHighlight = nil
                applyMetricsDictionary(metricsDict, emitProgress: shouldEmit)
            }
        } else {
            applyMetricsDictionary(metricsDict, emitProgress: shouldEmit)
        }
        if isVerticalMode && currentPageInChapter == 0 && currentChapterProgress <= 0.0001 {
            // In RTL vertical mode, page 0 rests at maxOffsetX; ensure UIScrollView is synced
            // if window.scrollTo(0, 0) was a no-op or settled at a pre-sentinel offset.
            let width = max(1.0, Double(webView.bounds.width))
            let maxOffsetX = max(0.0, Double(webView.scrollView.contentSize.width) - width)
            if maxOffsetX > 2.0 && abs(Double(webView.scrollView.contentOffset.x) - maxOffsetX) > 1.0 {
                webView.scrollView.setContentOffset(CGPoint(x: CGFloat(maxOffsetX), y: 0), animated: false)
            }
        }
        revealChapterAfterWebKitPaint(expectedGeneration: expectedGeneration)
        if shouldNotifyHighlightCleared {
            onSearchHighlightCleared?()
        }
    }

    private func revealChapterAfterWebKitPaint(expectedGeneration: UInt64) {
        guard transitionSnapshotView != nil || !hasReportedFirstContentReady else { return }
        // Wait for WebKit to paint the destination scroll offset (e.g., landing at the end
        // of the previous chapter or jumping to a fragment) before removing the snapshot.
        webView.callAsyncJavaScript(
            "return await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve(true))));",
            arguments: [:],
            in: nil,
            in: .page
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.chapterLoadGeneration == expectedGeneration else { return }
                self.completeChapterTransition()
                self.notifyFirstContentReadyOnce()
            }
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, self.chapterLoadGeneration == expectedGeneration else { return }
            self.completeChapterTransition()
            self.notifyFirstContentReadyOnce()
        }
    }

    private func notifyFirstContentReadyOnce() {
        guard !hasReportedFirstContentReady else { return }
        hasReportedFirstContentReady = true
        onFirstContentReady?()
    }

    private func handleTap(atXFraction xFraction: Double, anchor: VolumeBoundaryAnchor? = nil) {
        guard !webView.scrollView.isTracking, !webView.scrollView.isDragging else { return }
        switch BookTapZoneCalculator.action(forXFraction: xFraction, isRTL: isVerticalMode) {
        case .previousPage:
            turnToPreviousPage(anchor: anchor, interaction: .tap)
        case .nextPage:
            turnToNextPage(anchor: anchor, interaction: .tap)
        case .toggleHUD:
            onToggleHUD?()
        }
    }

    private func recordDragTouchLocation(from scrollView: UIScrollView) {
        let pan = scrollView.panGestureRecognizer
        guard pan.numberOfTouches > 0 else { return }
        lastDragTouchPointInView = pan.location(in: view)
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

    private func applyMetricsDictionary(_ dict: [String: Any]?, emitProgress: Bool) {
        guard let dict else {
            emitSnapshot()
            return
        }
        if let pages = dict["pageCount"] as? Int {
            currentPagesInChapter = max(1, pages)
        } else if let pagesDouble = dict["pageCount"] as? Double, pagesDouble.isFinite {
            let clampedPages = min(max(pagesDouble, 1.0), 1_000_000.0)
            currentPagesInChapter = max(1, Int(clampedPages.rounded()))
        }
        if let page = dict["currentPage"] as? Int {
            currentPageInChapter = min(max(0, page), currentPagesInChapter - 1)
        } else if let pageDouble = dict["currentPage"] as? Double, pageDouble.isFinite {
            let clampedPage = min(max(pageDouble, 0.0), Double(currentPagesInChapter - 1))
            currentPageInChapter = min(max(0, Int(clampedPage.rounded())), currentPagesInChapter - 1)
        }
        if let progress = dict["progress"] as? Double {
            currentChapterProgress = Self.finiteClamp(progress, min: 0.0, max: 1.0, fallback: currentChapterProgress)
        }
        emitSnapshot()
        if emitProgress {
            emitProgressUpdate()
        }
    }

    private func syncMetricsFromScrollOffset() {
        guard isChapterReady else { return }
        if preferences.layoutMode == .paged {
            currentPageInChapter = BookChapterBoundaryDetector.pageIndex(
                forOffsetX: Double(webView.scrollView.contentOffset.x),
                viewportWidth: Double(webView.bounds.width),
                contentWidth: Double(webView.scrollView.contentSize.width),
                pageCount: currentPagesInChapter,
                isRTL: isVerticalMode
            )
            updateProgressFromCurrentPage()
        } else if isVerticalMode {
            let rawMaxX = Double(webView.scrollView.contentSize.width - webView.bounds.width)
            let maxX = rawMaxX.isFinite ? max(0.0, rawMaxX) : 0.0
            let rawCurX = Double(webView.scrollView.contentOffset.x)
            let curX = rawCurX.isFinite ? min(max(0.0, rawCurX), maxX) : maxX
            let ratio = maxX > 0 ? (maxX - curX) / maxX : 0.0
            currentChapterProgress = Self.finiteClamp(ratio, min: 0.0, max: 1.0, fallback: 0.0)
            emitSnapshot()
            emitProgressUpdate()
        } else {
            let rawMaxY = Double(webView.scrollView.contentSize.height - webView.bounds.height)
            let maxY = rawMaxY.isFinite ? max(0.0, rawMaxY) : 0.0
            let rawCurY = Double(webView.scrollView.contentOffset.y)
            let curY = rawCurY.isFinite ? max(0.0, rawCurY) : 0.0
            let ratio = maxY > 0 ? curY / maxY : 0.0
            currentChapterProgress = Self.finiteClamp(ratio, min: 0.0, max: 1.0, fallback: 0.0)
            emitSnapshot()
            emitProgressUpdate()
        }
    }

    private func updateProgressFromCurrentPage() {
        if currentPagesInChapter > 1 {
            currentChapterProgress = Double(currentPageInChapter) / Double(currentPagesInChapter - 1)
        } else {
            currentChapterProgress = 0.0
        }
        emitSnapshot()
        emitProgressUpdate()
    }

    private func pushCurrentLocationToBackStack() {
        let locator = BookLocator(
            chapterIndex: currentChapterIndex,
            chapterProgress: currentChapterProgress,
            bookProgress: archive.bookProgress(
                chapterIndex: currentChapterIndex,
                chapterProgress: currentChapterProgress
            )
        )
        backStack.append(locator)
        if backStack.count > 20 {
            backStack.removeFirst()
        }
    }

    private func emitSnapshot() {
        onStateChange?(currentSnapshot)
    }

    private func emitProgressUpdate() {
        let rawBookProgress = archive.bookProgress(
            chapterIndex: currentChapterIndex,
            chapterProgress: currentChapterProgress
        )
        let bookProgress = Self.finiteClamp(rawBookProgress, min: 0.0, max: 1.0, fallback: 0.0)
        let isAtFinalPage = currentChapterIndex >= archive.spine.count - 1
            && (currentPagesInChapter <= 1 || currentPageInChapter >= currentPagesInChapter - 1)
            && (preferences.layoutMode == .paged || currentChapterProgress >= 0.96)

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

        if let last = lastReportedProgress,
           last.editionKey == progress.editionKey,
           last.bookLocator?.chapterIndex == locator.chapterIndex,
           abs((last.bookLocator?.chapterProgress ?? -1) - locator.chapterProgress) < 0.005,
           last.isCompleted == progress.isCompleted
        {
            return
        }
        lastReportedProgress = progress
        onProgressChange?(progress)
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

    private func handleNavigationFailure(_ error: Error) {
        if isCancellationError(error) {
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
}

// MARK: - WKNavigationDelegate

extension BookReaderViewController: WKNavigationDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }

        if navigationAction.navigationType == .linkActivated {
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
                decisionHandler(.cancel)
                return
            }

            if url.scheme == "http" || url.scheme == "https" || url.scheme == "mailto" {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
        }

        decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let expectedGeneration = chapterLoadGeneration
        guard !isChapterReady else { return }

        webView.evaluateJavaScript("Boolean(window.__taiyakuReader)") { [weak self] result, _ in
            guard let self,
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
            // so a stalled rAF cannot permanently freeze interaction or strand a snapshot.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(450))
                guard let self,
                      self.chapterLoadGeneration == expectedGeneration,
                      !self.isChapterReady
                else {
                    return
                }
                self.recoverFromFailedOrUnbridgedLoad(notice: nil)
            }
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(error)
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        handleNavigationFailure(error)
    }
}

// MARK: - UIScrollViewDelegate

extension BookReaderViewController: UIScrollViewDelegate {
    public func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        expectedAnimatedOffsetX = nil
        liveStyleGeneration &+= 1
        removePageFlipSnapshot()
        scrollDragStartWasAtBottom = false
        scrollDragStartWasAtTop = false
        lastDragTouchPointInView = nil
        recordDragTouchLocation(from: scrollView)
        if isChapterReady, preferences.layoutMode == .scroll {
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
        guard isChapterReady, preferences.layoutMode == .paged else { return }
        // If interrupting an in-flight deceleration from a rapid swipe, keep `currentPageInChapter`
        // (already updated to that swipe's target page in `scrollViewWillEndDragging`).
        if !scrollView.isDecelerating {
            dragStartPage = BookChapterBoundaryDetector.pageIndex(
                forOffsetX: Double(scrollView.contentOffset.x),
                viewportWidth: Double(webView.bounds.width),
                contentWidth: Double(scrollView.contentSize.width),
                pageCount: currentPagesInChapter,
                isRTL: isVerticalMode
            )
            currentPageInChapter = dragStartPage
        } else {
            dragStartPage = currentPageInChapter
        }
    }

    public func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        let startedAtBottom = scrollDragStartWasAtBottom
        let startedAtTop = scrollDragStartWasAtTop
        scrollDragStartWasAtBottom = false
        scrollDragStartWasAtTop = false
        let releaseAnchor = dragReleaseAnchor(from: scrollView)
        lastDragTouchPointInView = nil

        if isChapterReady, preferences.layoutMode == .scroll {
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

        guard isChapterReady, preferences.layoutMode == .paged else { return }

        let action = BookChapterBoundaryDetector.resolveEndDragging(
            dragStartPage: dragStartPage,
            pageCount: currentPagesInChapter,
            viewportWidth: Double(webView.bounds.width),
            contentWidth: Double(scrollView.contentSize.width),
            contentOffsetX: Double(scrollView.contentOffset.x),
            targetOffsetX: Double(targetContentOffset.pointee.x),
            velocityX: Double(velocity.x),
            isRTL: isVerticalMode
        )

        switch action {
        case .nextChapter:
            DispatchQueue.main.async { [weak self] in
                self?.turnToNextChapter(anchor: releaseAnchor, interaction: .swipe)
            }
        case .previousChapter:
            DispatchQueue.main.async { [weak self] in
                self?.turnToPreviousChapter(landAtEnd: true, anchor: releaseAnchor, interaction: .swipe)
            }
        case .stayInChapter(let targetPage):
            if targetPage != currentPageInChapter {
                currentPageInChapter = targetPage
                updateProgressFromCurrentPage()
            }
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        syncMetricsFromScrollOffset()
        flushPostDragVerticalSyncIfNeeded()
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        if let expected = expectedAnimatedOffsetX {
            expectedAnimatedOffsetX = nil
            if abs(scrollView.contentOffset.x - expected) > 2 {
                // Snap cleanly to the intended page boundary if WKScrollView settled off-grid.
                scrollView.setContentOffset(CGPoint(x: expected, y: 0), animated: false)
            }
        }
        syncMetricsFromScrollOffset()
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if scrollView.isTracking {
            recordDragTouchLocation(from: scrollView)
        }
    }

    public func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        lastDragTouchPointInView = nil
        if !decelerate {
            syncMetricsFromScrollOffset()
            flushPostDragVerticalSyncIfNeeded()
        }
    }

    private func flushPostDragVerticalSyncIfNeeded() {
        guard needsPostDragVerticalSync, isChapterReady else { return }
        needsPostDragVerticalSync = false
        let metrics = currentViewportMetrics()
        applyLiveStyleUpdate(metrics: metrics, withSnapshotReveal: true)
    }
}
#endif
