import CoreModels
import Foundation

/// Normalized chapter destination produced from a book progress slider value.
public struct BookScrubTarget: Sendable, Equatable, Hashable {
    public let chapterIndex: Int
    public let chapterProgress: Double

    public init(chapterIndex: Int, chapterProgress: Double) {
        self.chapterIndex = max(0, chapterIndex)
        self.chapterProgress = chapterProgress.isFinite
            ? min(max(chapterProgress, 0.0), 1.0)
            : 0.0
    }
}

/// Navigation action emitted by `BookScrubCoordinator`.
public enum BookScrubAction: Sendable, Equatable {
    case jumpInCurrentChapter(progress: Double, emitProgress: Bool)
    case loadChapter(index: Int, progress: Double, emitProgressOnReady: Bool)
    case deferUntilReady
    case throttleSameChapter(after: TimeInterval)
}

/// Pure-Swift live-scrubbing state machine for the EPUB reader.
///
/// Updates within the active chapter throttle rapid drags to avoid saturating `WKWebView`
/// on every slider frame (while flushing immediately on commit), and rapid cross-chapter
/// drags coalesce behind the active `WKWebView` load so intermediate chapters finish painting
/// instead of cancelling each other on every frame.
public struct BookScrubCoordinator: Sendable {
    public static let defaultSameChapterPreviewInterval: TimeInterval = 0.04

    private struct PendingRequest: Sendable, Equatable {
        let target: BookScrubTarget
        let shouldCommit: Bool
    }

    private let sameChapterPreviewInterval: TimeInterval
    private var pending: PendingRequest?
    private var throttledSameChapterPreview: BookScrubTarget?
    private var lastSameChapterPreviewTime: TimeInterval?

    public init(sameChapterPreviewInterval: TimeInterval = BookScrubCoordinator.defaultSameChapterPreviewInterval) {
        self.sameChapterPreviewInterval = max(0.0, sameChapterPreviewInterval)
    }

    public var hasPendingTarget: Bool {
        pending != nil || throttledSameChapterPreview != nil
    }

    /// Processes a live drag update while the user is still scrubbing the slider.
    public mutating func preview(
        target: BookScrubTarget,
        currentChapterIndex: Int,
        isChapterReady: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> BookScrubAction {
        guard isChapterReady else {
            throttledSameChapterPreview = nil
            lastSameChapterPreviewTime = nil
            pending = PendingRequest(target: target, shouldCommit: false)
            return .deferUntilReady
        }
        pending = nil
        if target.chapterIndex == currentChapterIndex {
            if sameChapterPreviewInterval > 0,
               let lastTime = lastSameChapterPreviewTime
            {
                let elapsed = now - lastTime
                if elapsed >= 0, elapsed < sameChapterPreviewInterval {
                    throttledSameChapterPreview = target
                    return .throttleSameChapter(after: max(0.0, sameChapterPreviewInterval - elapsed))
                }
            }
            throttledSameChapterPreview = nil
            lastSameChapterPreviewTime = now
            return .jumpInCurrentChapter(progress: target.chapterProgress, emitProgress: false)
        }
        throttledSameChapterPreview = nil
        lastSameChapterPreviewTime = nil
        return .loadChapter(
            index: target.chapterIndex,
            progress: target.chapterProgress,
            emitProgressOnReady: false
        )
    }

    /// Flushes a coalesced same-chapter preview once its throttle window elapses.
    public mutating func flushThrottledPreview(
        currentChapterIndex: Int,
        isChapterReady: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> BookScrubAction? {
        guard let target = throttledSameChapterPreview else { return nil }
        throttledSameChapterPreview = nil
        guard isChapterReady else {
            pending = PendingRequest(target: target, shouldCommit: false)
            return .deferUntilReady
        }
        if target.chapterIndex == currentChapterIndex {
            lastSameChapterPreviewTime = now
            return .jumpInCurrentChapter(progress: target.chapterProgress, emitProgress: false)
        }
        lastSameChapterPreviewTime = nil
        return .loadChapter(
            index: target.chapterIndex,
            progress: target.chapterProgress,
            emitProgressOnReady: false
        )
    }

    /// Processes slider release (or a discrete adjustment) and commits progress persistence.
    public mutating func commit(
        target: BookScrubTarget,
        currentChapterIndex: Int,
        isChapterReady: Bool
    ) -> BookScrubAction {
        throttledSameChapterPreview = nil
        lastSameChapterPreviewTime = nil
        if target.chapterIndex != currentChapterIndex {
            pending = nil
            return .loadChapter(
                index: target.chapterIndex,
                progress: target.chapterProgress,
                emitProgressOnReady: true
            )
        }
        guard isChapterReady else {
            pending = PendingRequest(target: target, shouldCommit: true)
            return .deferUntilReady
        }
        pending = nil
        return .jumpInCurrentChapter(progress: target.chapterProgress, emitProgress: true)
    }

    /// Consumes a newer queued target for the chapter that just posted `"ready"` so initial
    /// positioning lands on the newest progress in one round-trip.
    public mutating func consumePreReadySameChapterUpdate(
        forLoadedChapter chapterIndex: Int
    ) -> (progress: Double, shouldCommit: Bool)? {
        guard let queued = pending, queued.target.chapterIndex == chapterIndex else {
            return nil
        }
        pending = nil
        return (queued.target.chapterProgress, queued.shouldCommit)
    }

    /// Resolves any queued scrub destination once the active chapter finishes becoming ready.
    public mutating func chapterDidBecomeReady(loadedChapterIndex: Int) -> BookScrubAction? {
        guard let queued = pending else { return nil }
        pending = nil
        if queued.target.chapterIndex == loadedChapterIndex {
            return .jumpInCurrentChapter(
                progress: queued.target.chapterProgress,
                emitProgress: queued.shouldCommit
            )
        }
        return .loadChapter(
            index: queued.target.chapterIndex,
            progress: queued.target.chapterProgress,
            emitProgressOnReady: queued.shouldCommit
        )
    }

    /// Discards any queued scrub target (e.g., on non-scrub navigation or error recovery).
    public mutating func reset() {
        pending = nil
        throttledSameChapterPreview = nil
        lastSameChapterPreviewTime = nil
    }

    /// The page a paged chapter shows for a normalized chapter progress.
    public static func pageIndex(forProgress progress: Double, pagesInChapter: Int) -> Int {
        guard pagesInChapter > 1 else { return 0 }
        let clamped = progress.isFinite ? min(max(progress, 0.0), 1.0) : 0.0
        return Int((clamped * Double(pagesInChapter - 1)).rounded())
    }

    /// Whether a chapter position lies within the screen a scrolled chapter already shows.
    ///
    /// `scrollableLength` is how far the chapter scrolls from its first screen to its last.
    public static func isInView(
        progress: Double,
        currentProgress: Double,
        scrollableLength: Double,
        viewportLength: Double
    ) -> Bool {
        let distance = (progress - currentProgress) * max(0.0, scrollableLength)
        return distance > -1.0 && distance < viewportLength
    }

    /// Computes the scroll-mode `UIScrollView` content offset for a normalized chapter progress.
    public static func scrollOffset(
        forProgress progress: Double,
        viewportWidth: Double,
        viewportHeight: Double,
        contentWidth: Double,
        contentHeight: Double,
        isVertical: Bool
    ) -> (x: Double, y: Double) {
        let clamped = progress.isFinite ? min(max(progress, 0.0), 1.0) : 0.0
        if isVertical {
            let safeW = viewportWidth.isFinite ? max(1.0, viewportWidth) : 1.0
            let safeCW = contentWidth.isFinite ? max(safeW, contentWidth) : safeW
            let maxX = max(0.0, safeCW - safeW)
            let x = clamped <= 0.0001 ? maxX : max(0.0, min(maxX, maxX * (1.0 - clamped)))
            return (x: x, y: 0.0)
        }
        let safeH = viewportHeight.isFinite ? max(1.0, viewportHeight) : 1.0
        let safeCH = contentHeight.isFinite ? max(safeH, contentHeight) : safeH
        let maxY = max(0.0, safeCH - safeH)
        let y = max(0.0, min(maxY, maxY * clamped))
        return (x: 0.0, y: y)
    }
}

/// Pure-Swift formatter and state resolver for bottom reader progress indicators so scrubber
/// releases and cross-chapter loads never flash stale chapters or transient single-page counts.
public enum BookProgressDisplayResolver {
    private static func clampUnit(_ value: Double) -> Double {
        value.isFinite ? min(max(value, 0.0), 1.0) : 0.0
    }

    public static func displayedBookProgress(
        isScrubbing: Bool,
        liveScrubProgress: Double,
        pendingCommitProgress: Double?,
        snapshotBookProgress: Double
    ) -> Double {
        if isScrubbing {
            return clampUnit(liveScrubProgress)
        }
        if let pendingCommitProgress {
            return clampUnit(pendingCommitProgress)
        }
        return clampUnit(snapshotBookProgress)
    }

    public static func scrubPositionReadout(
        isPaged: Bool,
        isScrubbingOrPending: Bool,
        displayedBookProgress: Double,
        displayedChapterIndex: Int,
        snapshotChapterIndex: Int,
        pageInChapter: Int,
        pagesInChapter: Int
    ) -> String {
        let clamped = clampUnit(displayedBookProgress)
        let pct = Int((clamped * 100.0).rounded())
        if isPaged && pagesInChapter > 1 {
            let matchesDisplayedChapter = !isScrubbingOrPending
                || displayedChapterIndex == snapshotChapterIndex
            if matchesDisplayedChapter {
                return "Page \(pageInChapter + 1) of \(pagesInChapter) • \(pct)%"
            }
        }
        return "\(pct)%"
    }
}

/// Deduplicates book progress emissions without dropping single-page turns in long (>200-page)
/// paged chapters where the fractional chapter progress delta falls below `0.005`.
public struct BookProgressReportGate: Sendable, Equatable {
    public static let scrollProgressEpsilon: Double = 0.005

    private struct LastReport: Sendable, Equatable {
        let editionKey: String
        let chapterIndex: Int
        let chapterProgress: Double
        let isCompleted: Bool
        let pagedPageIndex: Int?
    }

    private var lastReport: LastReport?

    public init() {}

    /// Returns `true` and records the position when progress should be emitted.
    public mutating func shouldEmit(
        editionKey: String,
        chapterIndex: Int,
        chapterProgress: Double,
        isCompleted: Bool,
        layoutMode: BookLayoutMode,
        pageInChapter: Int
    ) -> Bool {
        let pagedIndex: Int? = layoutMode == .paged ? pageInChapter : nil
        if let last = lastReport,
           last.editionKey == editionKey,
           last.chapterIndex == chapterIndex,
           last.isCompleted == isCompleted
        {
            if let currentPaged = pagedIndex {
                if last.pagedPageIndex == currentPaged {
                    return false
                }
                if last.pagedPageIndex == nil,
                   abs(last.chapterProgress - chapterProgress) < 1e-9
                {
                    return false
                }
            } else if abs(last.chapterProgress - chapterProgress) < Self.scrollProgressEpsilon {
                return false
            }
        }
        lastReport = LastReport(
            editionKey: editionKey,
            chapterIndex: chapterIndex,
            chapterProgress: chapterProgress,
            isCompleted: isCompleted,
            pagedPageIndex: pagedIndex
        )
        return true
    }

    public mutating func reset() {
        lastReport = nil
    }
}

/// Coalesces rapid viewport metric changes during interactive resize/rotation animations while
/// ensuring the reading place is captured once on the first frame of the resize sequence.
public struct BookResizeDebounceState: Sendable, Equatable {
    public struct UpdateDecision: Sendable, Equatable {
        public let shouldCapturePlace: Bool
        public let shouldScheduleDebounce: Bool
    }

    public private(set) var lastAppliedMetrics: BookViewportMetrics?
    public private(set) var pendingMetrics: BookViewportMetrics?
    private var needsExactWidth = false

    public init() {}

    public mutating func recordApplied(_ metrics: BookViewportMetrics) {
        lastAppliedMetrics = metrics
        pendingMetrics = nil
    }

    /// Notes the size that the view has. A point is too little to start a resize, but one that is under way can
    /// end on so small a step, and the size to lay out for is the last one.
    ///
    /// - Parameter needsExactWidth: Whether the text is in pages as wide as the view. Page n of a book laid out
    ///   for a width that is a point off stands n points off its place, so a resize back to within a point of the
    ///   width laid out is flushed as well.
    public mutating func noteLayoutMetrics(
        _ metrics: BookViewportMetrics,
        needsExactWidth: Bool = false
    ) -> UpdateDecision {
        self.needsExactWidth = needsExactWidth
        guard let applied = lastAppliedMetrics else {
            lastAppliedMetrics = metrics
            pendingMetrics = nil
            return UpdateDecision(shouldCapturePlace: false, shouldScheduleDebounce: false)
        }
        let isFirstFrameOfSequence = pendingMetrics == nil
        guard isFirstFrameOfSequence ? Self.differsSignificantly(applied, metrics) : metrics != pendingMetrics else {
            return UpdateDecision(shouldCapturePlace: false, shouldScheduleDebounce: false)
        }
        pendingMetrics = metrics
        return UpdateDecision(shouldCapturePlace: isFirstFrameOfSequence, shouldScheduleDebounce: true)
    }

    public mutating func consumePendingFlush() -> BookViewportMetrics? {
        guard let pending = pendingMetrics else { return nil }
        pendingMetrics = nil
        if let applied = lastAppliedMetrics,
           !Self.differsSignificantly(applied, pending),
           !(needsExactWidth && applied.width != pending.width)
        {
            return nil
        }
        lastAppliedMetrics = pending
        return pending
    }

    public mutating func cancelPending() {
        pendingMetrics = nil
    }

    public static func differsSignificantly(
        _ lhs: BookViewportMetrics,
        _ rhs: BookViewportMetrics
    ) -> Bool {
        abs(lhs.width - rhs.width) > 1.0
            || abs(lhs.height - rhs.height) > 1.0
            || abs(lhs.topInset - rhs.topInset) > 1.0
            || abs(lhs.bottomInset - rhs.bottomInset) > 1.0
    }
}
