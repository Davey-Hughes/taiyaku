import CoreModels
import Foundation

/// Decision produced when a user ends a horizontal page drag inside a paged EPUB chapter.
public enum BookChapterBoundaryAction: Sendable, Equatable {
    case nextChapter
    case previousChapter
    case stayInChapter(targetPage: Int)
}

/// Pure-Swift horizontal page-index and chapter-boundary calculator for paged EPUB chapters.
///
/// Accounts for rapid consecutive swipes (where UIKit has not yet finished decelerating from the
/// previous swipe), partial-width final spreads (such as an odd column count in 2-column mode),
/// and right-to-left vertical paged coordinates (where page 0 rests at `maxOffsetX` and swiping
/// forward decreases `contentOffset.x`).
public enum BookChapterBoundaryDetector {
    private struct NormalizedMetrics {
        let pageCount: Int
        let lastPage: Int
        let width: Double
        let contentWidth: Double
        let maxOffsetX: Double

        init(viewportWidth: Double, contentWidth: Double, pageCount: Int) {
            self.pageCount = max(1, pageCount)
            self.lastPage = self.pageCount - 1
            self.width = viewportWidth.isFinite ? max(1.0, viewportWidth) : 1.0
            self.contentWidth = contentWidth.isFinite ? max(self.width, contentWidth) : self.width
            self.maxOffsetX = max(0.0, self.contentWidth - self.width)
        }
    }

    /// Maximum scroll range (in CSS px / points) treated as fitting within one screen in Scroll
    /// layout, matching the 8 pt step margin in `stepScrollOffset`.
    public static let unscrollableScrollTolerance: Double = 8.0

    /// Returns whether the current reading position has reached the end of the book.
    ///
    /// In Scroll layout a last section that fits the viewport has nothing to scroll, so reaching it
    /// finishes the book even though its scroll progress is 0.
    public static func isAtBookEnd(
        chapterIndex: Int,
        chapterCount: Int,
        layoutMode: BookLayoutMode,
        pageInChapter: Int,
        pagesInChapter: Int,
        chapterProgress: Double,
        scrollMaxOffset: Double? = nil
    ) -> Bool {
        guard chapterCount > 0, chapterIndex >= chapterCount - 1 else {
            return false
        }
        switch layoutMode {
        case .paged:
            return pagesInChapter <= 1 || pageInChapter >= pagesInChapter - 1
        case .scroll:
            if chapterProgress.isFinite && chapterProgress >= 0.96 {
                return true
            }
            if let maxOffset = scrollMaxOffset,
               maxOffset.isFinite,
               maxOffset <= unscrollableScrollTolerance
            {
                return true
            }
            return false
        }
    }

    /// Resolves the 0-based page index for a scroll offset, ensuring resting at the end of a
    /// partial-width chapter still maps cleanly to the final page.
    public static func pageIndex(
        forOffsetX offsetX: Double,
        viewportWidth: Double,
        contentWidth: Double,
        pageCount: Int,
        isRTL: Bool = false
    ) -> Int {
        let metrics = NormalizedMetrics(
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            pageCount: pageCount
        )
        guard metrics.lastPage > 0 else { return 0 }

        let defaultOffset = isRTL ? metrics.maxOffsetX : 0.0
        let safeOffset = offsetX.isFinite ? offsetX : defaultOffset
        let effectiveOffset = isRTL ? (metrics.maxOffsetX - safeOffset) : safeOffset

        if metrics.maxOffsetX > 0 && effectiveOffset >= metrics.maxOffsetX - 2.0 {
            return metrics.lastPage
        }
        let rawPage = Int((effectiveOffset / metrics.width).rounded())
        return min(max(0, rawPage), metrics.lastPage)
    }

    /// Computes the horizontal scroll offset (`contentOffset.x`) for a 0-based page index.
    public static func contentOffsetX(
        forPage page: Int,
        viewportWidth: Double,
        contentWidth: Double,
        pageCount: Int,
        isRTL: Bool = false
    ) -> Double {
        let metrics = NormalizedMetrics(
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            pageCount: pageCount
        )
        guard metrics.lastPage > 0 else { return 0.0 }

        let clampedPage = min(max(0, page), metrics.lastPage)
        let ltrOffsetX = min(Double(clampedPage) * metrics.width, metrics.maxOffsetX)
        return isRTL ? max(0.0, metrics.maxOffsetX - ltrOffsetX) : ltrOffsetX
    }

    /// Resolves whether ending a drag advances/retreats chapters or settles on a page in the chapter.
    public static func resolveEndDragging(
        dragStartPage: Int,
        pageCount: Int,
        viewportWidth: Double,
        contentWidth: Double,
        contentOffsetX: Double,
        targetOffsetX: Double,
        velocityX: Double,
        isRTL: Bool = false
    ) -> BookChapterBoundaryAction {
        let metrics = NormalizedMetrics(
            viewportWidth: viewportWidth,
            contentWidth: contentWidth,
            pageCount: pageCount
        )
        let defaultOffset = isRTL ? metrics.maxOffsetX : 0.0
        let safeOffsetX = contentOffsetX.isFinite ? contentOffsetX : defaultOffset
        let safeTargetX = targetOffsetX.isFinite ? targetOffsetX : safeOffsetX
        let safeVelocityX = velocityX.isFinite ? velocityX : 0.0

        let effectiveOffset = isRTL ? (metrics.maxOffsetX - safeOffsetX) : safeOffsetX
        let effectiveVelocity = isRTL ? -safeVelocityX : safeVelocityX

        let pullThreshold = 26.0

        let overPulledRight = effectiveOffset > metrics.maxOffsetX + pullThreshold && effectiveVelocity >= -0.15
        let flickedPastEnd = dragStartPage >= metrics.lastPage
            && (effectiveVelocity > 0.30 || (effectiveOffset > metrics.maxOffsetX + 12.0 && effectiveVelocity >= -0.15))
        let singlePageForward = metrics.lastPage == 0
            && (effectiveVelocity > 0.25 || (effectiveOffset > 18.0 && effectiveVelocity >= -0.15))

        if overPulledRight || flickedPastEnd || singlePageForward {
            return .nextChapter
        }

        let overPulledLeft = effectiveOffset < -pullThreshold && effectiveVelocity <= 0.15
        let flickedPastStart = dragStartPage <= 0
            && (effectiveVelocity < -0.30 || (effectiveOffset < -12.0 && effectiveVelocity <= 0.15))
        let singlePageBackward = metrics.lastPage == 0
            && (effectiveVelocity < -0.25 || (effectiveOffset < -18.0 && effectiveVelocity <= 0.15))

        if overPulledLeft || flickedPastStart || singlePageBackward {
            return .previousChapter
        }

        let targetPage = pageIndex(
            forOffsetX: safeTargetX,
            viewportWidth: metrics.width,
            contentWidth: metrics.contentWidth,
            pageCount: metrics.pageCount,
            isRTL: isRTL
        )
        return .stayInChapter(targetPage: targetPage)
    }
}

/// Direction of an interactive swipe crossing a chapter boundary.
public enum BookBoundarySwipeDirection: Sendable, Equatable {
    case next
    case previous
}

/// Visual transforms for a 1:1 interactive chapter-boundary drag across LTR and RTL layouts.
public struct BookBoundarySwipeTransform: Sendable, Equatable {
    public let direction: BookBoundarySwipeDirection
    public let currentExtraShiftX: Double
    public let neighborOffsetX: Double
    public let progress: Double
    public let commitCurrentExtraShiftX: Double
    public let cancelNeighborOffsetX: Double

    public init(
        direction: BookBoundarySwipeDirection,
        currentExtraShiftX: Double,
        neighborOffsetX: Double,
        progress: Double,
        commitCurrentExtraShiftX: Double,
        cancelNeighborOffsetX: Double
    ) {
        self.direction = direction
        self.currentExtraShiftX = currentExtraShiftX
        self.neighborOffsetX = neighborOffsetX
        self.progress = progress
        self.commitCurrentExtraShiftX = commitCurrentExtraShiftX
        self.cancelNeighborOffsetX = cancelNeighborOffsetX
    }
}

/// Closed-form critically damped spring evaluator shared by both intra-chapter and
/// chapter-boundary page swipes so momentum, deceleration, and settle feel are 100% identical.
public struct BookSwipeSpringState: Sendable, Equatable {
    public let startValue: Double
    public let targetValue: Double
    public let initialVelocity: Double
    public let omega: Double

    public init(
        startValue: Double,
        targetValue: Double,
        initialVelocity: Double,
        stiffness: Double = BookBoundarySwipeMath.springStiffness
    ) {
        let safeStart = startValue.isFinite ? startValue : 0.0
        let safeTarget = targetValue.isFinite ? targetValue : safeStart
        let safeOmega = (stiffness.isFinite && stiffness > 1.0) ? sqrt(stiffness) : sqrt(BookBoundarySwipeMath.springStiffness)
        let d0 = safeStart - safeTarget
        let rawVelocity = initialVelocity.isFinite ? initialVelocity : 0.0

        // Clamp approach speed below the critical frequency so the spring matches finger velocity
        // across normal and fast swipes while mathematically guaranteeing zero overshoot.
        let clampedVelocity: Double
        if abs(d0) < 0.001 {
            clampedVelocity = 0.0
        } else {
            let maxApproach = abs(d0) * safeOmega * 0.95
            let maxRetreat = abs(d0) * 4.0
            if d0 > 0 {
                // Target is below start: moving toward target is negative velocity.
                clampedVelocity = min(max(rawVelocity, -maxApproach), maxRetreat)
            } else {
                // Target is above start: moving toward target is positive velocity.
                clampedVelocity = min(max(rawVelocity, -maxRetreat), maxApproach)
            }
        }

        self.startValue = safeStart
        self.targetValue = safeTarget
        self.initialVelocity = clampedVelocity
        self.omega = safeOmega
    }

    /// Evaluates the critically damped spring position and velocity at elapsed time `t >= 0` seconds.
    public func evaluate(at elapsedSeconds: Double) -> (value: Double, velocity: Double, isSettled: Bool) {
        let t = (elapsedSeconds.isFinite && elapsedSeconds > 0) ? elapsedSeconds : 0.0
        let d0 = startValue - targetValue
        if abs(d0) < 0.001 {
            return (targetValue, 0.0, true)
        }
        let decay = exp(-omega * t)
        let b = initialVelocity + omega * d0
        let displacement = (d0 + b * t) * decay
        let velocity = (initialVelocity - omega * b * t) * decay
        let settled = t >= 1.5 || (abs(displacement) < 0.35 && abs(velocity) < 5.0)
        if settled {
            return (targetValue, 0.0, true)
        }
        return (targetValue + displacement, velocity, false)
    }
}

/// Critically damped spring parameters for velocity-matched chapter-boundary swipe finishes.
public struct BookBoundarySwipeSpring: Sendable, Equatable {
    public let mass: Double
    public let stiffness: Double
    public let damping: Double
    public let initialVelocityDX: Double

    public init(
        mass: Double,
        stiffness: Double,
        damping: Double,
        initialVelocityDX: Double
    ) {
        self.mass = mass
        self.stiffness = stiffness
        self.damping = damping
        self.initialVelocityDX = initialVelocityDX
    }
}

/// Pure-Swift coordinate, commit-decision, rubber-band, and spring-momentum math shared across
/// all paged swipes (both intra-chapter page turns and chapter-boundary crossings).
public enum BookBoundarySwipeMath {
    /// Critically damped paging spring (`ω = 13.0 rad/s`, `stiffness = 169`, `damping = 26`):
    /// crisp, responsive 120Hz settle (~0.35s visually) with zero overshoot.
    public static let springMass: Double = 1.0
    public static let springStiffness: Double = 169.0
    public static let springDamping: Double = 2.0 * sqrt(springStiffness)
    private static let springOmega: Double = sqrt(springStiffness)

    /// Gentle iOS-style rubber-band damping for start/end-of-book edges where no adjacent page exists.
    public static func rubberBand(_ signedDistance: Double, dimension: Double) -> Double {
        guard signedDistance.isFinite, dimension.isFinite, dimension > 1.0 else { return 0.0 }
        let absD = abs(signedDistance)
        let damped = (0.55 * absD * dimension) / (dimension + 0.55 * absD)
        return signedDistance >= 0 ? damped : -damped
    }

    public static func screenMotionSign(
        direction: BookBoundarySwipeDirection,
        isRTL: Bool
    ) -> Double {
        let movesRightOnScreen = (direction == .previous) != isRTL
        return movesRightOnScreen ? 1.0 : -1.0
    }

    public static func computeInteractiveTransform(
        direction: BookBoundarySwipeDirection,
        viewportWidth: Double,
        overscrollMagnitude: Double = 0.0,
        fingerTranslationX: Double,
        isRTL: Bool
    ) -> BookBoundarySwipeTransform {
        let width = viewportWidth.isFinite ? max(1.0, viewportWidth) : 1.0
        let safeOverscroll = overscrollMagnitude.isFinite ? min(max(0.0, overscrollMagnitude), width) : 0.0
        let safeTranslation = fingerTranslationX.isFinite ? fingerTranslationX : 0.0

        // Screen motion sign: +1 moves pages rightward on screen, -1 moves pages leftward.
        let sign = screenMotionSign(direction: direction, isRTL: isRTL)

        let fingerDrag = sign * safeTranslation
        let effectiveDrag = min(width, max(0.0, max(safeOverscroll, fingerDrag)))
        let currentExtraShiftX = sign * max(0.0, effectiveDrag - safeOverscroll)
        let neighborOffsetX = -sign * (width - effectiveDrag)
        let commitCurrentExtraShiftX = sign * max(0.0, width - safeOverscroll)
        let cancelNeighborOffsetX = -sign * width

        return BookBoundarySwipeTransform(
            direction: direction,
            currentExtraShiftX: currentExtraShiftX,
            neighborOffsetX: neighborOffsetX,
            progress: effectiveDrag / width,
            commitCurrentExtraShiftX: commitCurrentExtraShiftX,
            cancelNeighborOffsetX: cancelNeighborOffsetX
        )
    }

    /// Decides whether releasing an interactive chapter-boundary drag commits or cancels,
    /// using the un-rubber-banded pan gesture velocity in points/second (`panGestureRecognizer.velocity(in:)`).
    public static func shouldCommit(
        progress: Double,
        fingerVelocityX: Double,
        viewportWidth: Double,
        direction: BookBoundarySwipeDirection,
        isRTL: Bool
    ) -> Bool {
        let safeProgress = progress.isFinite ? min(max(progress, 0.0), 1.0) : 0.0
        let width = viewportWidth.isFinite ? max(1.0, viewportWidth) : 1.0
        let safeVelocity = fingerVelocityX.isFinite ? fingerVelocityX : 0.0

        let sign = screenMotionSign(direction: direction, isRTL: isRTL)
        let signedVelocity = sign * safeVelocity

        if signedVelocity < -250.0 {
            return false
        }
        if signedVelocity > 250.0 {
            return true
        }
        let projectedOffset = (safeProgress * width) + (signedVelocity * 0.15)
        return projectedOffset >= (width * 0.5)
    }

    /// Decides whether releasing an edge-bounce pull past the start or end of a volume should
    /// trigger a volume-boundary attempt. Rejects explicit backward cancel flicks even when
    /// `rawPull` exceeded `overscrollThreshold`.
    public static func shouldTriggerVolumeBoundary(
        rawPull: Double,
        fingerVelocityX: Double,
        viewportWidth: Double,
        direction: BookBoundarySwipeDirection,
        isRTL: Bool,
        overscrollThreshold: Double = ReaderEndBoundaryDetector.horizontalOverscrollThreshold
    ) -> Bool {
        let safePull = rawPull.isFinite ? max(0.0, rawPull) : 0.0
        let width = viewportWidth.isFinite ? max(1.0, viewportWidth) : 1.0
        let safeVelocity = fingerVelocityX.isFinite ? fingerVelocityX : 0.0
        let sign = screenMotionSign(direction: direction, isRTL: isRTL)
        let signedVelocity = sign * safeVelocity
        if signedVelocity < -250.0 {
            return false
        }
        if shouldCommit(
            progress: min(safePull / width, 1.0),
            fingerVelocityX: safeVelocity,
            viewportWidth: width,
            direction: direction,
            isRTL: isRTL
        ) {
            return true
        }
        let safeThreshold = overscrollThreshold.isFinite ? max(0.0, overscrollThreshold) : 36.0
        return safePull >= safeThreshold
    }

    /// Computes critically damped spring timing parameters whose initial velocity matches the
    /// user's exact finger release velocity (`pts/s`) over the signed remaining displacement (`pts`).
    ///
    /// Clamping `initialVelocityDX <= 0.95 * sqrt(stiffness)` mathematically guarantees zero overshoot
    /// past the page boundary while preserving 1:1 velocity continuity across normal and fast swipes.
    public static func springParameters(
        remainingDistanceX: Double,
        fingerVelocityX: Double
    ) -> BookBoundarySwipeSpring {
        guard remainingDistanceX.isFinite, abs(remainingDistanceX) >= 1.0 else {
            return BookBoundarySwipeSpring(
                mass: springMass,
                stiffness: springStiffness,
                damping: springDamping,
                initialVelocityDX: 0.0
            )
        }
        let safeVelocity = fingerVelocityX.isFinite ? fingerVelocityX : 0.0
        let rawNormalized = safeVelocity / remainingDistanceX
        let maxNonOvershootingVelocity = springOmega * 0.95
        let clamped = min(max(rawNormalized, -4.0), maxNonOvershootingVelocity)
        return BookBoundarySwipeSpring(
            mass: springMass,
            stiffness: springStiffness,
            damping: springDamping,
            initialVelocityDX: clamped
        )
    }
}
