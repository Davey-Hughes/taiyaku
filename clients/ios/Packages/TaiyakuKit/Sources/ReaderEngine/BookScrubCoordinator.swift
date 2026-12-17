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
}

/// Pure-Swift live-scrubbing state machine for the EPUB reader.
///
/// Updates within the active chapter happen immediately without saving progress until release,
/// while rapid cross-chapter drags coalesce behind the active `WKWebView` load so intermediate
/// chapters finish painting instead of cancelling each other on every frame.
public struct BookScrubCoordinator: Sendable {
    private struct PendingRequest: Sendable, Equatable {
        let target: BookScrubTarget
        let shouldCommit: Bool
    }

    private var pending: PendingRequest?

    public init() {}

    public var hasPendingTarget: Bool {
        pending != nil
    }

    /// Processes a live drag update while the user is still scrubbing the slider.
    public mutating func preview(
        target: BookScrubTarget,
        currentChapterIndex: Int,
        isChapterReady: Bool
    ) -> BookScrubAction {
        guard isChapterReady else {
            pending = PendingRequest(target: target, shouldCommit: false)
            return .deferUntilReady
        }
        pending = nil
        if target.chapterIndex == currentChapterIndex {
            return .jumpInCurrentChapter(progress: target.chapterProgress, emitProgress: false)
        }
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
