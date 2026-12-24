import CoreModels
import Foundation

/// Shared horizontal tap-zone thresholds and double-tap exclusion rules for the manga reader.
///
/// Unzoomed taps in the left/right page-turn edges exclude double-tap recognition so single-tap
/// page turns fire immediately on touch-up without waiting ~350 ms for double-tap failure.
public enum ReaderTapZone {
    public static let leadingEdgeThreshold: Double = 0.28
    public static let trailingEdgeThreshold: Double = 0.72
    public static let centerTapDebounceMilliseconds: Int = 160

    public static func isPageTurnEdge(normalizedX: Double) -> Bool {
        normalizedX < leadingEdgeThreshold || normalizedX > trailingEdgeThreshold
    }

    public static func shouldAcceptDoubleTap(normalizedX: Double, isZoomedIn: Bool) -> Bool {
        if isZoomedIn {
            return true
        }
        return !isPageTurnEdge(normalizedX: normalizedX)
    }
}

/// Horizontal slot side inside `MangaPageCell` (`left` is also the sole side for `.single` slots).
public enum MangaPageSide: Sendable, Hashable {
    case left
    case right
}

/// Pure-Swift per-side loading, error, and placeholder state for a single page, dual-page spread,
/// or side-by-side edition comparison cell.
///
/// Tracks left and right halves independently by side so a failed half shows its error and retry
/// control even when the sibling half is loaded or shares the same numeric page index (`.compare`).
struct PageSlotStatusState: Sendable, Equatable {
    private(set) var slot: PageSlot = .single(0)
    private(set) var readingDirection: ReadingDirection = .rtl
    private(set) var loadedSides: Set<MangaPageSide> = []
    private(set) var loadingSides: Set<MangaPageSide> = []
    private(set) var errorsBySide: [MangaPageSide: String] = [:]
    private(set) var placeholdersBySide: [MangaPageSide: String] = [:]
    /// The sides of a pair that have not loaded or failed yet. One that failed is not among them again when
    /// it is retried, or the retry would hide the other.
    private var awaitedSides: Set<MangaPageSide> = []

    /// Whether a pair still waits to be shown. Its pages appear together, once each has loaded or failed:
    /// one shown as it arrives stands beside an empty half, and the turn flashes.
    var isHoldingPair: Bool { !awaitedSides.isEmpty }

    var showsAnyError: Bool { !errorsBySide.isEmpty }

    func activeSide(for readingDirection: ReadingDirection) -> MangaPageSide {
        MangaComparePolicy.sideOrder(readingDirection: readingDirection).leftIsCompanion ? .right : .left
    }

    func companionSide(for readingDirection: ReadingDirection) -> MangaPageSide {
        MangaComparePolicy.sideOrder(readingDirection: readingDirection).leftIsCompanion ? .left : .right
    }

    /// Whether a page has loaded or failed, shown yet or not.
    var hasSettledSide: Bool { !(loadedSides.isEmpty && errorsBySide.isEmpty) }

    /// Whether a page or an error is in view, and not only spinners.
    var showsSomething: Bool {
        guard !isHoldingPair, hasSettledSide else { return false }
        guard case .compare = slot else { return true }
        // An edition that is not on the device fails at once on every slot, while the page being read still loads.
        return !loadedSides.isEmpty || errorsBySide[activeSide(for: readingDirection)] != nil
    }

    /// Both halves of a pair that is held keep their spinners, so that neither is left blank.
    func showsSpinner(on side: MangaPageSide) -> Bool {
        isHoldingPair || loadingSides.contains(side)
    }

    func side(forPage pageIndex: Int) -> MangaPageSide? {
        switch slot {
        case let .single(page):
            return page == pageIndex ? .left : nil
        case let .pair(leading, trailing):
            if pageIndex == leading {
                return readingDirection == .rtl ? .right : .left
            }
            if pageIndex == trailing {
                return readingDirection == .rtl ? .left : .right
            }
            return nil
        case let .compare(activePage, _):
            // Legacy page-indexed helpers address only the active edition so they cannot mutate the companion pane.
            return pageIndex == activePage ? activeSide(for: readingDirection) : nil
        }
    }

    func pageIndex(for side: MangaPageSide) -> Int? {
        switch slot {
        case let .single(page):
            return side == .left ? page : nil
        case let .pair(leading, trailing):
            switch (readingDirection, side) {
            case (.rtl, .right), (.ltr, .left):
                return leading
            case (.rtl, .left), (.ltr, .right):
                return trailing
            }
        case let .compare(activePage, companion):
            if side == activeSide(for: readingDirection) {
                return activePage
            }
            if case let .aligned(companionPage, _) = companion {
                return companionPage
            }
            return nil
        }
    }

    func errorMessage(for side: MangaPageSide) -> String? {
        errorsBySide[side]
    }

    func isLoading(for side: MangaPageSide) -> Bool {
        loadingSides.contains(side)
    }

    func placeholderMessage(for side: MangaPageSide) -> String? {
        placeholdersBySide[side]
    }

    func errorMessage(forPage pageIndex: Int) -> String? {
        guard let side = side(forPage: pageIndex) else { return nil }
        return errorsBySide[side]
    }

    func isLoading(forPage pageIndex: Int) -> Bool {
        guard let side = side(forPage: pageIndex) else { return false }
        return loadingSides.contains(side)
    }

    mutating func reset() {
        loadedSides.removeAll()
        loadingSides.removeAll()
        errorsBySide.removeAll()
        placeholdersBySide.removeAll()
        awaitedSides.removeAll()
    }

    mutating func configure(
        slot: PageSlot,
        readingDirection: ReadingDirection,
        hasLeadingImage: Bool,
        hasTrailingImage: Bool,
        unreliablePages: Set<Int> = []
    ) {
        self.slot = slot
        self.readingDirection = readingDirection
        loadedSides.removeAll()
        loadingSides.removeAll()
        errorsBySide.removeAll()
        placeholdersBySide.removeAll()

        switch slot {
        case .single:
            if hasLeadingImage {
                loadedSides.insert(.left)
            } else {
                loadingSides.insert(.left)
            }
        case .pair:
            let hasLeft = readingDirection == .rtl ? hasTrailingImage : hasLeadingImage
            let hasRight = readingDirection == .rtl ? hasLeadingImage : hasTrailingImage
            if hasLeft {
                loadedSides.insert(.left)
            } else {
                loadingSides.insert(.left)
            }
            if hasRight {
                loadedSides.insert(.right)
            } else {
                loadingSides.insert(.right)
            }
        case let .compare(_, companion):
            let active = activeSide(for: readingDirection)
            let companionPane = companionSide(for: readingDirection)
            if hasLeadingImage {
                loadedSides.insert(active)
            } else {
                loadingSides.insert(active)
            }
            switch companion {
            case .aligned:
                if hasTrailingImage {
                    loadedSides.insert(companionPane)
                } else {
                    loadingSides.insert(companionPane)
                }
            case let .gap(label):
                placeholdersBySide[companionPane] = MangaComparePolicy.gapMessage(companionLabel: label)
            case let .unaligned(companionLabel, activeLabel):
                placeholdersBySide[companionPane] = MangaComparePolicy.unalignedMessage(
                    companionLabel: companionLabel,
                    activeLabel: activeLabel
                )
            }
        }
        guard slot.pageIndices.count > 1 else {
            awaitedSides = []
            return
        }
        // Waiting for one that failed can take a whole timeout. Two that did are as likely to come as each other.
        awaitedSides = loadingSides.filter { side in
            pageIndex(for: side).map { !unreliablePages.contains($0) } ?? false
        }
        if awaitedSides.isEmpty, loadedSides.isEmpty {
            awaitedSides = loadingSides
        }
    }

    mutating func stopHoldingPair() {
        awaitedSides.removeAll()
    }

    func isValidSide(_ side: MangaPageSide) -> Bool {
        if case .single = slot {
            return side == .left
        }
        return true
    }

    /// Starts loading on `side` (clearing any prior error on that side) unless it is already loaded
    /// or holds a non-interactive placeholder.
    mutating func markLoading(side: MangaPageSide) {
        guard isValidSide(side), !loadedSides.contains(side), placeholdersBySide[side] == nil else { return }
        errorsBySide.removeValue(forKey: side)
        loadingSides.insert(side)
    }

    /// Marks `side` as loaded, clearing only its own spinner and error.
    mutating func markLoaded(side: MangaPageSide) {
        guard isValidSide(side), placeholdersBySide[side] == nil else { return }
        loadedSides.insert(side)
        loadingSides.remove(side)
        errorsBySide.removeValue(forKey: side)
        awaitedSides.remove(side)
    }

    /// Records a load failure for `side` if that half does not already hold an image or placeholder.
    mutating func markError(_ message: String, side: MangaPageSide) {
        guard isValidSide(side) else { return }
        loadingSides.remove(side)
        awaitedSides.remove(side)
        guard !loadedSides.contains(side), placeholdersBySide[side] == nil else { return }
        errorsBySide[side] = message
    }

    /// Marks `pageIndex` as loaded, clearing only its own spinner and error.
    @discardableResult
    mutating func markLoaded(pageIndex: Int) -> MangaPageSide? {
        guard let side = side(forPage: pageIndex), placeholdersBySide[side] == nil else { return nil }
        markLoaded(side: side)
        return side
    }

    /// Records a load failure for `pageIndex` if that half does not already hold an image,
    /// regardless of whether the sibling half is loaded.
    @discardableResult
    mutating func markFailed(_ message: String, pageIndex: Int) -> MangaPageSide? {
        guard let side = side(forPage: pageIndex) else { return nil }
        loadingSides.remove(side)
        awaitedSides.remove(side)
        guard !loadedSides.contains(side), placeholdersBySide[side] == nil else { return nil }
        errorsBySide[side] = message
        return side
    }

    /// Clears `pageIndex`'s error and resumes its loading indicator without disturbing a sibling half.
    @discardableResult
    mutating func beginRetry(pageIndex: Int) -> MangaPageSide? {
        guard let side = side(forPage: pageIndex),
              !loadedSides.contains(side),
              placeholdersBySide[side] == nil
        else { return nil }
        markLoading(side: side)
        return side
    }
}

#if canImport(UIKit)
import CoreModels
import UIKit

/// Non-blocking error overlay shown inside a single page or one half of a dual-page spread.
///
/// Only touches inside `retryButton` are claimed; taps and drags anywhere else pass through to
/// the underlying scroll view so edge page turns, center HUD toggles, and swiping keep working.
@MainActor
private final class PageErrorOverlayView: UIView {
    let messageLabel = UILabel()
    let retryButton = UIButton(type: .system)
    var onRetry: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        messageLabel.textColor = .secondaryLabel
        messageLabel.font = .preferredFont(forTextStyle: .footnote)
        messageLabel.textAlignment = .center
        messageLabel.numberOfLines = 0
        addSubview(messageLabel)

        retryButton.setTitle("Retry", for: .normal)
        retryButton.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
        retryButton.setTitleColor(.white, for: .normal)
        retryButton.backgroundColor = UIColor.white.withAlphaComponent(0.18)
        retryButton.layer.cornerRadius = 10
        retryButton.layer.borderWidth = 0.5
        retryButton.layer.borderColor = UIColor.white.withAlphaComponent(0.3).cgColor
        retryButton.clipsToBounds = true
        retryButton.accessibilityIdentifier = "MangaPageRetryButton"
        retryButton.addAction(UIAction { [weak self] _ in
            self?.onRetry?()
        }, for: .touchUpInside)
        addSubview(retryButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let buttonPoint = convert(point, to: retryButton)
        if !retryButton.isHidden,
           retryButton.isUserInteractionEnabled,
           retryButton.point(inside: buttonPoint, with: event)
        {
            return retryButton.hitTest(buttonPoint, with: event) ?? retryButton
        }
        return nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let boundsSize = bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }

        let horizontalInset: CGFloat = min(24, boundsSize.width * 0.1)
        let maxTextWidth = max(boundsSize.width - horizontalInset * 2, 0)
        let labelSize = messageLabel.sizeThatFits(
            CGSize(width: maxTextWidth, height: max(boundsSize.height * 0.5, 44))
        )

        let intrinsicButton = retryButton.intrinsicContentSize
        let buttonWidth = min(max(intrinsicButton.width + 32, 96), max(boundsSize.width - horizontalInset * 2, 44))
        let buttonHeight = max(intrinsicButton.height + 16, 44)
        let spacing: CGFloat = 12

        let totalHeight = labelSize.height + spacing + buttonHeight
        let startY = max((boundsSize.height - totalHeight) / 2.0, 16)

        messageLabel.frame = CGRect(
            x: horizontalInset,
            y: startY,
            width: maxTextWidth,
            height: labelSize.height
        )
        retryButton.frame = CGRect(
            x: (boundsSize.width - buttonWidth) / 2.0,
            y: messageLabel.frame.maxY + spacing,
            width: buttonWidth,
            height: buttonHeight
        )
    }
}

/// Zoomable, pannable `UICollectionViewCell` rendering either a single manga page or a
/// spine-aligned dual-page spread respecting RTL and LTR reading directions.
@MainActor
public final class MangaPageCell: UICollectionViewCell, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    public static let reuseIdentifier = "MangaPageCell"

    struct ZoomState: Equatable {
        let zoomScale: CGFloat
        let contentOffset: CGPoint
    }

    private let scrollView = UIScrollView()
    private let contentContainerView = UIView()
    /// Each fills its half of the cell, or all of it for a single page, and holds that side's image view.
    private let leftPaneView = UIView()
    private let rightPaneView = UIView()
    private let leftImageView = UIImageView()
    private let rightImageView = UIImageView()
    private var corrections: [MangaPageSide: PageCorrection] = [:]
    private let leftActivityIndicator = UIActivityIndicatorView(style: .medium)
    private let rightActivityIndicator = UIActivityIndicatorView(style: .medium)
    private let leftErrorOverlay = PageErrorOverlayView()
    private let rightErrorOverlay = PageErrorOverlayView()
    private let leftPlaceholderLabel = UILabel()
    private let rightPlaceholderLabel = UILabel()
    private var statusState = PageSlotStatusState()

    private lazy var doubleTapGesture: UITapGestureRecognizer = {
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        recognizer.numberOfTapsRequired = 2
        recognizer.delegate = self
        return recognizer
    }()

    private lazy var singleTapGesture: UITapGestureRecognizer = {
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        recognizer.numberOfTapsRequired = 1
        recognizer.delegate = self
        return recognizer
    }()

    private var slot: PageSlot { statusState.slot }
    private var readingDirection: ReadingDirection { statusState.readingDirection }
    private var pendingCenterTapTask: Task<Void, Never>?

    /// How long a page that has loaded or failed waits for its partner. One that takes longer has stalled, and
    /// may not end before it times out.
    static let longestWaitForPartner: Duration = .seconds(2)
    private var waitForPartner: Task<Void, Never>?

    /// Whether the cell is on screen. A page waits for its partner only there: the partner's load stops when the
    /// cell leaves, and a cell filled ahead has nobody waiting.
    var isInView = false {
        didSet { limitWaitForPartner() }
    }

    /// Whether an earlier turn's pages are over the cell. Touches go through them, so nothing here may answer one
    /// that the reader cannot see: no zoom, and no Retry button.
    var isCovered = false {
        didSet {
            scrollView.pinchGestureRecognizer?.isEnabled = !isCovered
            leftErrorOverlay.retryButton.isHidden = isCovered
            rightErrorOverlay.retryButton.isHidden = isCovered
        }
    }

    /// Invoked with the pages that took too long, when the other of the pair is shown without them.
    var onStopWaitingForPartner: (([Int]) -> Void)?

    /// Monotonic token updated on each `configure` and `prepareForReuse` to fence stale async image loads.
    public private(set) var configurationToken = UUID()

    /// Invoked on single tap with the normalized horizontal tap position in `0...1`.
    public var onSingleTap: ((CGFloat) -> Void)?

    /// Invoked on single tap with both the normalized horizontal tap position and point in cell bounds.
    public var onSingleTapPoint: ((_ normalizedX: CGFloat, _ locationInCell: CGPoint) -> Void)?

    /// Invoked when the reader taps Retry on a failed page inside this cell.
    public var onRetryPage: ((Int) -> Void)?

    /// Invoked when the reader taps Retry on a failed pane side (`.left` or `.right`) inside this cell.
    public var onRetrySide: ((MangaPageSide) -> Void)?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setupHierarchy()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupHierarchy() {
        backgroundColor = .black
        contentView.backgroundColor = .black

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.backgroundColor = .black
        contentView.addSubview(scrollView)

        contentContainerView.backgroundColor = .black
        scrollView.addSubview(contentContainerView)

        for (paneView, imageView) in [(leftPaneView, leftImageView), (rightPaneView, rightImageView)] {
            imageView.contentMode = .scaleAspectFit
            imageView.clipsToBounds = true
            imageView.backgroundColor = .clear
            paneView.addSubview(imageView)
            contentContainerView.addSubview(paneView)
        }

        for indicator in [leftActivityIndicator, rightActivityIndicator] {
            indicator.color = .white
            indicator.hidesWhenStopped = true
            contentView.addSubview(indicator)
        }

        for label in [leftPlaceholderLabel, rightPlaceholderLabel] {
            label.textColor = UIColor.white.withAlphaComponent(0.7)
            label.font = .preferredFont(forTextStyle: .callout)
            label.textAlignment = .center
            label.numberOfLines = 0
            label.isUserInteractionEnabled = false
            label.isHidden = true
            contentView.addSubview(label)
        }

        leftErrorOverlay.onRetry = { [weak self] in
            self?.triggerRetry(for: .left)
        }
        rightErrorOverlay.onRetry = { [weak self] in
            self?.triggerRetry(for: .right)
        }

        scrollView.addGestureRecognizer(doubleTapGesture)
        scrollView.addGestureRecognizer(singleTapGesture)
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        pendingCenterTapTask?.cancel()
        pendingCenterTapTask = nil
        configurationToken = UUID()
        onSingleTap = nil
        onSingleTapPoint = nil
        onRetryPage = nil
        onRetrySide = nil
        onStopWaitingForPartner = nil
        resetZoom(animated: false)
        leftImageView.image = nil
        rightImageView.image = nil
        corrections = [:]
        statusState.reset()
        syncSideViews()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let boundsSize = contentView.bounds.size
        guard boundsSize.width > 0, boundsSize.height > 0 else { return }

        if scrollView.frame != contentView.bounds {
            let wasZoomed = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
            scrollView.frame = contentView.bounds
            if !wasZoomed {
                contentContainerView.frame = CGRect(origin: .zero, size: boundsSize)
                scrollView.contentSize = boundsSize
            }
        } else if scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01 {
            contentContainerView.frame = CGRect(origin: .zero, size: boundsSize)
            scrollView.contentSize = boundsSize
        }

        layoutImageViews()
        centerContentContainer()
        layoutStatusOverlays(in: contentView.bounds)
    }

    /// Configures the cell for a single page or dual-page spread and returns the new fence token.
    ///
    /// The pages of a pair are shown together, but neither waits for one of `unreliablePages` unless both are.
    /// A side with none of the `corrections` is drawn plain, whatever it was drawn with before.
    @discardableResult
    func configure(
        slot: PageSlot,
        readingDirection: ReadingDirection,
        leadingImage: UIImage?,
        trailingImage: UIImage?,
        unreliablePages: Set<Int> = [],
        corrections: [MangaPageSide: PageCorrection] = [:]
    ) -> UUID {
        let token = UUID()
        configurationToken = token
        waitForPartner?.cancel()
        waitForPartner = nil

        resetZoom(animated: false)
        statusState.configure(
            slot: slot,
            readingDirection: readingDirection,
            hasLeadingImage: leadingImage != nil,
            hasTrailingImage: trailingImage != nil,
            unreliablePages: unreliablePages
        )
        self.corrections = corrections

        switch slot {
        case .single:
            leftImageView.image = leadingImage
            rightImageView.image = nil

        case .pair:
            applyPairImages(leading: leadingImage, trailing: trailingImage)

        case let .compare(_, companion):
            let companionImage: UIImage?
            if case .aligned = companion {
                companionImage = trailingImage
            } else {
                companionImage = nil
            }
            applyPairImages(leading: leadingImage, trailing: companionImage)
        }

        syncSideViews()
        setNeedsLayout()
        layoutIfNeeded()
        return token
    }

    var pages: [Int] { slot.pageIndices }

    /// What a cell shows, to be shown again by another once this one is reused.
    struct Contents {
        fileprivate let statusState: PageSlotStatusState
        fileprivate let leftImage: UIImage?
        fileprivate let rightImage: UIImage?
        fileprivate let corrections: [MangaPageSide: PageCorrection]
        fileprivate let zoomState: ZoomState
    }

    /// Whether a page or an error is in view, and not only spinners.
    var showsSomething: Bool { statusState.showsSomething }

    /// What is in view, down to the error beside a page, or `nil` when no page is.
    var contents: Contents? {
        guard showsSomething, leftImageView.image != nil || rightImageView.image != nil else { return nil }
        return Contents(
            statusState: statusState,
            leftImage: leftImageView.image,
            rightImage: rightImageView.image,
            corrections: corrections,
            zoomState: currentZoomState
        )
    }

    /// Shows them without a Retry button, since nothing here can be tapped.
    func show(_ contents: Contents) {
        statusState = contents.statusState
        leftImageView.image = contents.leftImage
        rightImageView.image = contents.rightImage
        corrections = contents.corrections
        syncSideViews()
        leftErrorOverlay.retryButton.isHidden = true
        rightErrorOverlay.retryButton.isHidden = true
        setNeedsLayout()
        layoutIfNeeded()
        restoreZoomState(contents.zoomState)
    }

    var showsError: Bool { statusState.showsAnyError }

    var currentZoomState: ZoomState {
        ZoomState(zoomScale: scrollView.zoomScale, contentOffset: scrollView.contentOffset)
    }

    var singleTapRecognizer: UITapGestureRecognizer { singleTapGesture }

    var doubleTapRecognizer: UITapGestureRecognizer { doubleTapGesture }

    func restoreZoomState(_ state: ZoomState) {
        let clampedScale = min(max(state.zoomScale, scrollView.minimumZoomScale), scrollView.maximumZoomScale)
        if abs(scrollView.zoomScale - clampedScale) > 0.001 {
            scrollView.setZoomScale(clampedScale, animated: false)
        }
        centerContentContainer()
        let maxOffsetX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
        let maxOffsetY = max(0, scrollView.contentSize.height - scrollView.bounds.height)
        scrollView.contentOffset = CGPoint(
            x: min(max(state.contentOffset.x, 0), maxOffsetX),
            y: min(max(state.contentOffset.y, 0), maxOffsetY)
        )
    }

    /// Pages of the cell's slot that have no image yet.
    var pagesWithoutImage: [Int] {
        pages.filter { image(forPage: $0) == nil }
    }

    /// The image the cell holds for a page, which can outlive the one in the cache.
    func image(forPage pageIndex: Int) -> UIImage? {
        imageView(forPage: pageIndex)?.image
    }

    func showsError(forPage pageIndex: Int) -> Bool {
        statusState.errorMessage(forPage: pageIndex) != nil
    }

    func errorMessage(forPage pageIndex: Int) -> String? {
        statusState.errorMessage(forPage: pageIndex)
    }

    func isLoading(forPage pageIndex: Int) -> Bool {
        statusState.isLoading(forPage: pageIndex)
    }

    func retryButton(forPage pageIndex: Int) -> UIButton? {
        guard let targetSide = statusState.side(forPage: pageIndex),
              statusState.errorMessage(forPage: pageIndex) != nil
        else {
            return nil
        }
        return errorOverlay(for: targetSide).retryButton
    }

    func errorOverlayFrame(forPage pageIndex: Int) -> CGRect? {
        guard let targetSide = statusState.side(forPage: pageIndex),
              statusState.errorMessage(forPage: pageIndex) != nil
        else {
            return nil
        }
        return errorOverlay(for: targetSide).frame
    }

    func image(forSide side: MangaPageSide) -> UIImage? {
        imageView(for: side).image
    }

    /// In the container's coordinates.
    func imageFrame(forSide side: MangaPageSide) -> CGRect {
        let view = imageView(for: side)
        return view.convert(view.bounds, to: contentContainerView)
    }

    func correction(forSide side: MangaPageSide) -> PageCorrection? {
        corrections[side]
    }

    /// The page beside the one read in Compare Editions, once it has loaded, and how it is drawn.
    var companion: (page: Int, correction: PageCorrection?)? {
        guard case let .compare(_, .aligned(page, _)) = slot else { return nil }
        let side = statusState.companionSide(for: readingDirection)
        return image(forSide: side) == nil ? nil : (page, corrections[side])
    }

    /// Only for a cell that is not on screen: on screen, the page would move under the reader.
    func setCorrection(_ correction: PageCorrection?, forSide side: MangaPageSide) {
        corrections[side] = correction
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// Where the page's art is painted, in the container's coordinates, and before its pane clips it. `nil` without
    /// an image.
    func artFrame(forSide side: MangaPageSide) -> CGRect? {
        let view = imageView(for: side)
        guard let image = view.image else { return nil }
        let fitted = aspectFitSize(for: image.size, inside: view.bounds.size)
        let art = CGRect(
            x: (view.bounds.width - fitted.width) / 2.0,
            y: (view.bounds.height - fitted.height) / 2.0,
            width: fitted.width,
            height: fitted.height
        )
        return view.convert(art, to: contentContainerView)
    }

    func showsError(forSide side: MangaPageSide) -> Bool {
        statusState.errorMessage(for: side) != nil
    }

    func errorMessage(forSide side: MangaPageSide) -> String? {
        statusState.errorMessage(for: side)
    }

    func isLoading(forSide side: MangaPageSide) -> Bool {
        statusState.isLoading(for: side)
    }

    func visiblePlaceholderLabel(forSide side: MangaPageSide) -> UILabel? {
        let label = placeholderLabel(for: side)
        return label.isHidden ? nil : label
    }

    func retryButton(forSide side: MangaPageSide) -> UIButton? {
        guard statusState.errorMessage(for: side) != nil else { return nil }
        return errorOverlay(for: side).retryButton
    }

    func errorOverlayFrame(forSide side: MangaPageSide) -> CGRect? {
        guard statusState.errorMessage(for: side) != nil else { return nil }
        return errorOverlay(for: side).frame
    }

    private func imageView(for side: MangaPageSide) -> UIImageView {
        side == .left ? leftImageView : rightImageView
    }

    private func paneView(for side: MangaPageSide) -> UIView {
        side == .left ? leftPaneView : rightPaneView
    }

    private func activityIndicator(for side: MangaPageSide) -> UIActivityIndicatorView {
        side == .left ? leftActivityIndicator : rightActivityIndicator
    }

    private func errorOverlay(for side: MangaPageSide) -> PageErrorOverlayView {
        side == .left ? leftErrorOverlay : rightErrorOverlay
    }

    private func placeholderLabel(for side: MangaPageSide) -> UILabel {
        side == .left ? leftPlaceholderLabel : rightPlaceholderLabel
    }

    private func imageView(forPage pageIndex: Int) -> UIImageView? {
        statusState.side(forPage: pageIndex).map(imageView(for:))
    }

    private func syncSideViews() {
        limitWaitForPartner()
        for side in [MangaPageSide.left, MangaPageSide.right] {
            imageView(for: side).isHidden = statusState.isHoldingPair || statusState.pageIndex(for: side) == nil

            let indicator = activityIndicator(for: side)
            if statusState.showsSpinner(on: side) {
                indicator.startAnimating()
            } else {
                indicator.stopAnimating()
            }

            let placeholder = placeholderLabel(for: side)
            if let message = statusState.placeholderMessage(for: side) {
                placeholder.text = message
                placeholder.isHidden = false
            } else {
                placeholder.text = nil
                placeholder.isHidden = true
            }

            let overlay = errorOverlay(for: side)
            // Not on a pair that is held: its Retry button would take touches where nothing shows it.
            if !statusState.isHoldingPair, let message = statusState.errorsBySide[side] {
                overlay.messageLabel.text = message
                if let page = statusState.pageIndex(for: side) {
                    overlay.retryButton.accessibilityLabel = "Retry page \(page + 1)"
                }
                if overlay.superview == nil {
                    contentView.addSubview(overlay)
                }
            } else {
                overlay.messageLabel.text = nil
                if overlay.superview != nil {
                    overlay.removeFromSuperview()
                }
            }
        }
    }

    private func limitWaitForPartner() {
        guard isInView, statusState.isHoldingPair, statusState.hasSettledSide else {
            waitForPartner?.cancel()
            waitForPartner = nil
            return
        }
        guard waitForPartner == nil else { return }
        waitForPartner = Task { [weak self] in
            try? await Task.sleep(for: Self.longestWaitForPartner)
            guard !Task.isCancelled, let self else { return }
            waitForPartner = nil
            let latePages = pages.filter(isLoading(forPage:))
            statusState.stopHoldingPair()
            syncSideViews()
            setNeedsLayout()
            onStopWaitingForPartner?(latePages)
        }
    }

    private func triggerRetry(for side: MangaPageSide) {
        onRetrySide?(side)
        switch slot {
        case .single, .pair:
            if let page = statusState.pageIndex(for: side) {
                onRetryPage?(page)
            }
        case .compare:
            // Compare sides may share the same numeric page index, so retries dispatch by side only.
            break
        }
    }

    /// Applies an asynchronously decoded image to `side` if `token` matches the cell,
    /// clearing only that side's loading indicator and error UI. The page is drawn with `correction`, or plain
    /// without one.
    func setImage(_ image: UIImage, forSide side: MangaPageSide, token: UUID, correction: PageCorrection? = nil) {
        guard configurationToken == token,
              statusState.isValidSide(side),
              statusState.placeholderMessage(for: side) == nil
        else { return }

        statusState.markLoaded(side: side)
        imageView(for: side).image = image
        corrections[side] = correction
        syncSideViews()
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// Clears `side`'s error UI and restarts its loading spinner without disturbing the sibling half.
    public func setLoading(forSide side: MangaPageSide, token: UUID) {
        guard configurationToken == token else { return }
        statusState.markLoading(side: side)
        syncSideViews()
    }

    /// Shows an error message and retry control on `side` without disturbing the sibling half.
    public func showError(_ message: String, forSide side: MangaPageSide, token: UUID) {
        guard configurationToken == token else { return }
        statusState.markError(message, side: side)
        syncSideViews()
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// Puts the same page at another resolution in place of the image shown. The layout and the zoom stay
    /// as they are, so nothing moves under the reader.
    func replaceImage(_ image: UIImage, forPage pageIndex: Int) {
        guard let imageView = imageView(forPage: pageIndex), imageView.image != nil else { return }
        imageView.image = image
    }

    /// Applies an asynchronously decoded image if `expectedToken` still matches the cell,
    /// clearing only that page's loading and error state. One half of a pair stays hidden until the other settles.
    /// The correction `setCorrection` gave stays, where `setImage` without one drops it.
    public func applyImage(_ image: UIImage, forPage pageIndex: Int, expectedToken: UUID) {
        guard configurationToken == expectedToken,
              let targetSide = statusState.markLoaded(pageIndex: pageIndex)
        else { return }

        imageView(for: targetSide).image = image
        syncSideViews()

        setNeedsLayout()
        layoutIfNeeded()
    }

    /// Clears `pageIndex`'s error UI and restarts its loading spinner without disturbing a sibling page.
    public func showLoading(forPage pageIndex: Int, expectedToken: UUID) {
        guard configurationToken == expectedToken,
              statusState.beginRetry(pageIndex: pageIndex) != nil
        else { return }

        syncSideViews()
    }

    /// Shows an error message and retry control for `pageIndex` even when the sibling half of a spread is loaded.
    public func showError(_ message: String, forPage pageIndex: Int, expectedToken: UUID) {
        guard configurationToken == expectedToken else { return }
        _ = statusState.markFailed(message, pageIndex: pageIndex)
        syncSideViews()
        setNeedsLayout()
        layoutIfNeeded()
    }

    /// Shows an error message and retry control for every page in this slot that has not loaded yet.
    public func showError(_ message: String, expectedToken: UUID) {
        guard configurationToken == expectedToken else { return }
        for page in pagesWithoutImage {
            showError(message, forPage: page, expectedToken: expectedToken)
        }
    }

    /// Resets any active pinch or double-tap zoom back to 1.0x.
    public func resetZoom(animated: Bool) {
        if scrollView.zoomScale != 1.0 {
            scrollView.setZoomScale(1.0, animated: animated)
        }
        scrollView.contentOffset = .zero
    }

    private func applyPairImages(leading: UIImage?, trailing: UIImage?) {
        switch readingDirection {
        case .rtl:
            // In RTL manga spreads, the leading (earlier) page is on the right
            // and the trailing (next) page is on the left.
            rightImageView.image = leading
            leftImageView.image = trailing
        case .ltr:
            leftImageView.image = leading
            rightImageView.image = trailing
        }
    }

    private func layoutStatusOverlays(in bounds: CGRect) {
        let leftRect: CGRect
        let rightRect: CGRect
        switch slot {
        case .single:
            leftRect = bounds
            rightRect = .zero
        case .pair, .compare:
            let halfWidth = bounds.width / 2.0
            leftRect = CGRect(x: 0, y: 0, width: halfWidth, height: bounds.height)
            rightRect = CGRect(x: halfWidth, y: 0, width: halfWidth, height: bounds.height)
        }

        leftActivityIndicator.center = CGPoint(x: leftRect.midX, y: leftRect.midY)
        rightActivityIndicator.center = CGPoint(x: rightRect.midX, y: rightRect.midY)

        layoutPlaceholderLabel(leftPlaceholderLabel, in: leftRect)
        layoutPlaceholderLabel(rightPlaceholderLabel, in: rightRect)

        if leftErrorOverlay.superview != nil {
            leftErrorOverlay.frame = leftRect
            leftErrorOverlay.layoutIfNeeded()
        }
        if rightErrorOverlay.superview != nil {
            rightErrorOverlay.frame = rightRect
            rightErrorOverlay.layoutIfNeeded()
        }
    }

    private func layoutPlaceholderLabel(_ label: UILabel, in rect: CGRect) {
        guard !label.isHidden, rect.width > 0, rect.height > 0 else {
            label.frame = .zero
            return
        }
        let horizontalInset: CGFloat = min(24, rect.width * 0.1)
        let maxWidth = max(rect.width - horizontalInset * 2, 0)
        let fitted = label.sizeThatFits(CGSize(width: maxWidth, height: max(rect.height - 32, 0)))
        let height = min(fitted.height, rect.height)
        label.frame = CGRect(
            x: rect.minX + horizontalInset,
            y: rect.minY + (rect.height - height) / 2.0,
            width: maxWidth,
            height: height
        )
    }

    private func layoutImageViews() {
        let size = contentContainerView.bounds.size
        guard size.width > 0, size.height > 0 else { return }

        switch slot {
        case .single:
            layoutImageView(on: .left, inPane: CGRect(origin: .zero, size: size), hug: .centre)
            layoutImageView(on: .right, inPane: .zero, hug: .centre)

        case .pair, .compare:
            let halfWidth = size.width / 2.0
            let leftPane = CGRect(x: 0, y: 0, width: halfWidth, height: size.height)
            let rightPane = CGRect(x: halfWidth, y: 0, width: halfWidth, height: size.height)
            layoutImageView(on: .left, inPane: leftPane, hug: .rightEdge)
            layoutImageView(on: .right, inPane: rightPane, hug: .leftEdge)
        }
    }

    /// Puts the art against the edge of the pane that `hug` names, then lines it up with its anchor's.
    private func layoutImageView(on side: MangaPageSide, inPane pane: CGRect, hug: PageCorrection.Hug) {
        let paneView = paneView(for: side)
        let imageView = imageView(for: side)
        let image = imageView.image
        paneView.frame = pane

        // A centred view fills the pane, and centres the art itself.
        let size = hug == .centre ? pane.size : aspectFitSize(for: image?.size ?? .zero, inside: pane.size)
        // Not the frame, which is undefined under a transform. Taking the transform off for it would let a turn of the
        // device animate that too, and draw the page beside its place on the way.
        imageView.bounds.size = size
        imageView.center = CGPoint(
            x: (hug == .rightEdge ? pane.width - size.width : 0) + size.width / 2.0,
            y: pane.height / 2.0
        )

        let transform = image.flatMap { image in
            corrections[side]?.transform(
                box: pane.size, drawnAspect: image.size.width / image.size.height, hug: hug
            )
        }
        imageView.transform = transform ?? .identity
        // Enlarged art would cover the other page. Any other page is left unclipped, so that no mask touches the spine.
        paneView.clipsToBounds = transform != nil
    }

    private func aspectFitSize(for imageSize: CGSize, inside boundingSize: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0,
              boundingSize.width > 0, boundingSize.height > 0
        else {
            return boundingSize
        }
        let scale = min(boundingSize.width / imageSize.width, boundingSize.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }

    private func centerContentContainer() {
        let boundsSize = scrollView.bounds.size
        let contentSize = scrollView.contentSize
        let offsetX = max((boundsSize.width - contentSize.width) * 0.5, 0)
        let offsetY = max((boundsSize.height - contentSize.height) * 0.5, 0)
        contentContainerView.center = CGPoint(
            x: contentSize.width * 0.5 + offsetX,
            y: contentSize.height * 0.5 + offsetY
        )
    }

    func excludesGestureRecognition(for touchView: UIView?) -> Bool {
        guard let touchView else { return false }
        return isRetryControlView(touchView)
    }

    private func isRetryControlView(_ view: UIView) -> Bool {
        view === leftErrorOverlay.retryButton
            || view === rightErrorOverlay.retryButton
            || view.isDescendant(of: leftErrorOverlay.retryButton)
            || view.isDescendant(of: rightErrorOverlay.retryButton)
    }

    // MARK: - Gestures

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        pendingCenterTapTask?.cancel()
        pendingCenterTapTask = nil
        guard !isCovered else { return }
        if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
            scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
        } else {
            let targetScale: CGFloat = 2.5
            let tapPoint = recognizer.location(in: contentContainerView)
            let rect = zoomRect(forScale: targetScale, center: tapPoint)
            scrollView.zoom(to: rect, animated: true)
        }
    }

    @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
        let width = max(bounds.width, 1)
        let location = recognizer.location(in: self)
        let normalizedX = min(max(location.x / width, 0), 1)
        let isZoomedIn = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01

        if !ReaderTapZone.shouldAcceptDoubleTap(normalizedX: Double(normalizedX), isZoomedIn: isZoomedIn) {
            pendingCenterTapTask?.cancel()
            pendingCenterTapTask = nil
            onSingleTap?(normalizedX)
            onSingleTapPoint?(normalizedX, location)
            return
        }

        // Use a short debounce instead of UIKit's ~350 ms require(toFail:) so center taps
        // toggle the HUD quickly while double-tap zoom still cancels it cleanly.
        pendingCenterTapTask?.cancel()
        pendingCenterTapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(ReaderTapZone.centerTapDebounceMilliseconds))
            guard !Task.isCancelled, let self else { return }
            self.pendingCenterTapTask = nil
            self.onSingleTap?(normalizedX)
            self.onSingleTapPoint?(normalizedX, location)
        }
    }

    private func zoomRect(forScale scale: CGFloat, center: CGPoint) -> CGRect {
        let width = scrollView.bounds.width / scale
        let height = scrollView.bounds.height / scale
        return CGRect(
            x: center.x - width / 2.0,
            y: center.y - height / 2.0,
            width: width,
            height: height
        )
    }

    // MARK: - UIGestureRecognizerDelegate

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        if excludesGestureRecognition(for: touch.view) {
            return false
        }
        if gestureRecognizer === doubleTapGesture {
            let isZoomedIn = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
            let width = max(bounds.width, 1)
            let normalizedX = Double(min(max(touch.location(in: self).x / width, 0), 1))
            return ReaderTapZone.shouldAcceptDoubleTap(normalizedX: normalizedX, isZoomedIn: isZoomedIn)
        }
        return true
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }

    // MARK: - UIScrollViewDelegate

    public func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        contentContainerView
    }

    public func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContentContainer()
    }
}
#endif
