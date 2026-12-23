import ArchiveReader
import CoreModels
import Foundation
import Testing
@testable import ReaderEngine
#if canImport(UIKit)
import SwiftUI
import UIKit
import WebKit
#endif

struct EndOfVolumeTests {
    private let sampleHint = NextVolumeHint(
        volumeID: "vol-2",
        currentShortLabel: "Vol. 1",
        nextShortLabel: "Vol. 2",
        nextVolumeTitle: "Volume 2: The Journey"
    )

    @Test func stateMachineArmsOnFirstAdvanceAndConfirmsOnSecondAfterGuard() {
        var machine = EndOfVolumeStateMachine()
        let t0 = Date(timeIntervalSince1970: 1_000)

        let first = machine.handleAdvancePastEnd(
            nextVolume: sampleHint,
            currentShortLabel: "Vol. 1",
            now: t0
        )
        #expect(first == .armed(sampleHint))
        #expect(machine.bannerState == .armedNextVolume(sampleHint, interaction: .tap))

        let bounce = machine.handleAdvancePastEnd(
            nextVolume: sampleHint,
            currentShortLabel: "Vol. 1",
            now: t0.addingTimeInterval(0.10)
        )
        #expect(bounce == .ignored)
        #expect(machine.bannerState == .armedNextVolume(sampleHint, interaction: .tap))

        let confirmed = machine.handleAdvancePastEnd(
            nextVolume: sampleHint,
            currentShortLabel: "Vol. 1",
            now: t0.addingTimeInterval(0.30)
        )
        #expect(confirmed == .confirmed(sampleHint))
        #expect(machine.bannerState == .hidden)
    }

    @Test func stateMachineDirectPillConfirmBypassesBounceGuard() {
        var machine = EndOfVolumeStateMachine()
        let t0 = Date(timeIntervalSince1970: 2_000)

        let armed = machine.handleAdvancePastEnd(
            nextVolume: sampleHint,
            currentShortLabel: "Vol. 1",
            now: t0
        )
        #expect(armed == .armed(sampleHint))
        #expect(machine.bannerState == .armedNextVolume(sampleHint, interaction: .tap))

        let confirmedHint = machine.confirmArmedVolume()
        #expect(confirmedHint == sampleHint)
        #expect(machine.bannerState == .hidden)

        // Subsequent confirm when hidden returns nil.
        #expect(machine.confirmArmedVolume() == nil)
    }

    @Test func stateMachineShowsEndOfSeriesWhenNoNextVolume() {
        var machine = EndOfVolumeStateMachine()
        let t0 = Date(timeIntervalSince1970: 3_000)

        let first = machine.handleAdvancePastEnd(
            nextVolume: nil,
            currentShortLabel: "Vol. 5",
            now: t0
        )
        #expect(first == .showEndOfSeries)
        #expect(machine.bannerState == .endOfSeries(currentShortLabel: "Vol. 5"))

        let second = machine.handleAdvancePastEnd(
            nextVolume: nil,
            currentShortLabel: "Vol. 5",
            now: t0.addingTimeInterval(0.50)
        )
        #expect(second == .showEndOfSeries)
        #expect(machine.bannerState == .endOfSeries(currentShortLabel: "Vol. 5"))
    }

    @Test func stateMachineDisarmClearsState() {
        var machine = EndOfVolumeStateMachine()
        let t0 = Date(timeIntervalSince1970: 4_000)

        let armed = machine.handleAdvancePastEnd(
            nextVolume: sampleHint,
            currentShortLabel: "Vol. 1",
            now: t0
        )
        #expect(armed == .armed(sampleHint))

        machine.disarm()
        #expect(machine.bannerState == .hidden)

        let rearmed = machine.handleAdvancePastEnd(
            nextVolume: sampleHint,
            currentShortLabel: "Vol. 1",
            now: t0.addingTimeInterval(0.50)
        )
        #expect(rearmed == .armed(sampleHint))
        #expect(machine.bannerState == .armedNextVolume(sampleHint, interaction: .tap))
    }

    @Test @MainActor func coordinatorAutoDisarmsAfterTimeout() async {
        let coordinator = EndOfVolumeCoordinator(
            armDuration: 0.05,
            endOfSeriesDuration: 0.05,
            retriggerGuardInterval: 0.01
        )
        var confirmedCount = 0

        coordinator.handleAdvancePastEnd(
            nextVolume: sampleHint,
            currentShortLabel: "Vol. 1",
            onConfirm: { _ in confirmedCount += 1 }
        )
        #expect(coordinator.bannerState == .armedNextVolume(sampleHint, interaction: .tap))
        #expect(coordinator.isVisible == true)

        for _ in 0..<50 {
            if coordinator.bannerState == .hidden { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.bannerState == .hidden)
        #expect(coordinator.isVisible == false)
        #expect(confirmedCount == 0)

        // Also verify end-of-series auto-dismisses.
        coordinator.handleAdvancePastEnd(
            nextVolume: nil,
            currentShortLabel: "Vol. 5",
            onConfirm: { _ in confirmedCount += 1 }
        )
        #expect(coordinator.bannerState == .endOfSeries(currentShortLabel: "Vol. 5"))
        #expect(coordinator.isVisible == true)

        for _ in 0..<50 {
            if coordinator.bannerState == .hidden { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.bannerState == .hidden)
        #expect(coordinator.isVisible == false)
        #expect(confirmedCount == 0)
    }

    @Test func boundaryDetectorHorizontalLTRAndRTL() {
        let viewportWidth = 400.0
        let contentWidth = 1_200.0
        let maxOffsetX = contentWidth - viewportWidth // 800.0

        // LTR at end
        #expect(ReaderEndBoundaryDetector.isAtHorizontalEnd(slotIndex: 2, slotCount: 3) == true)
        #expect(ReaderEndBoundaryDetector.isAtHorizontalEnd(slotIndex: 1, slotCount: 3) == false)
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                dragStartWasAtEnd: true,
                direction: .ltr,
                contentOffsetX: maxOffsetX + 37.0,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: 0.0
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                dragStartWasAtEnd: true,
                direction: .ltr,
                contentOffsetX: maxOffsetX,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: 0.4
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                dragStartWasAtEnd: false,
                direction: .ltr,
                contentOffsetX: maxOffsetX + 37.0,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: 0.4
            ) == false
        )

        // RTL at end (displayIndex == 0, contentOffsetX near 0)
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                dragStartWasAtEnd: true,
                direction: .rtl,
                contentOffsetX: -37.0,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: 0.0
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                dragStartWasAtEnd: true,
                direction: .rtl,
                contentOffsetX: 0.0,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: -0.4
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                dragStartWasAtEnd: true,
                direction: .rtl,
                contentOffsetX: 0.0,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: 0.4
            ) == false
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                dragStartWasAtEnd: false,
                direction: .rtl,
                contentOffsetX: -37.0,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: -0.4
            ) == false
        )

        // Single-slot comic (slotCount == 1)
        #expect(ReaderEndBoundaryDetector.isAtHorizontalEnd(slotIndex: 0, slotCount: 1) == true)
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                dragStartWasAtEnd: true,
                direction: .ltr,
                contentOffsetX: 0.0,
                viewportWidth: viewportWidth,
                contentWidth: viewportWidth,
                velocityX: -0.5
            ) == false
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalEnd(
                dragStartWasAtEnd: true,
                direction: .rtl,
                contentOffsetX: 0.0,
                viewportWidth: viewportWidth,
                contentWidth: viewportWidth,
                velocityX: 0.5
            ) == false
        )
    }

    @Test func boundaryDetectorVerticalScroll() {
        let viewportHeight = 800.0
        let contentHeight = 2_400.0
        let maxOffsetY = contentHeight - viewportHeight // 1_600.0

        #expect(
            ReaderEndBoundaryDetector.isAtVerticalBottom(
                contentOffsetY: maxOffsetY - 24.0,
                viewportHeight: viewportHeight,
                contentHeight: contentHeight
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.isAtVerticalBottom(
                contentOffsetY: maxOffsetY - 25.0,
                viewportHeight: viewportHeight,
                contentHeight: contentHeight
            ) == false
        )

        #expect(
            ReaderEndBoundaryDetector.shouldTriggerVerticalEnd(
                dragStartWasAtBottom: true,
                contentOffsetY: maxOffsetY + 45.0,
                viewportHeight: viewportHeight,
                contentHeight: contentHeight
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerVerticalEnd(
                dragStartWasAtBottom: true,
                contentOffsetY: maxOffsetY + 44.0,
                viewportHeight: viewportHeight,
                contentHeight: contentHeight
            ) == false
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerVerticalEnd(
                dragStartWasAtBottom: false,
                contentOffsetY: maxOffsetY + 45.0,
                viewportHeight: viewportHeight,
                contentHeight: contentHeight
            ) == false
        )

        // Short content (contentHeight <= viewportHeight) -> maxOffsetY == 0
        #expect(
            ReaderEndBoundaryDetector.isAtVerticalBottom(
                contentOffsetY: 0.0,
                viewportHeight: viewportHeight,
                contentHeight: 500.0
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerVerticalEnd(
                dragStartWasAtBottom: true,
                contentOffsetY: 45.0,
                viewportHeight: viewportHeight,
                contentHeight: 500.0
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerVerticalEnd(
                dragStartWasAtBottom: true,
                contentOffsetY: 40.0,
                viewportHeight: viewportHeight,
                contentHeight: 500.0
            ) == false
        )
    }

    @Test func keyboardNavigationPolicyMatchesDirectionAndLayoutMode() {
        // RTL horizontal (.single and .doubleSpread): Left advances, Right retreats.
        for mode in [PageLayoutMode.single, PageLayoutMode.doubleSpread] {
            #expect(MangaKeyboardNavigationPolicy.step(for: .leftArrow, readingDirection: .rtl, layoutMode: mode) == .forward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .rightArrow, readingDirection: .rtl, layoutMode: mode) == .backward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .space, readingDirection: .rtl, layoutMode: mode) == .forward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .pageDown, readingDirection: .rtl, layoutMode: mode) == .forward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .pageUp, readingDirection: .rtl, layoutMode: mode) == .backward)
        }

        // LTR horizontal (.single and .doubleSpread): Right advances, Left retreats.
        for mode in [PageLayoutMode.single, PageLayoutMode.doubleSpread] {
            #expect(MangaKeyboardNavigationPolicy.step(for: .leftArrow, readingDirection: .ltr, layoutMode: mode) == .backward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .rightArrow, readingDirection: .ltr, layoutMode: mode) == .forward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .space, readingDirection: .ltr, layoutMode: mode) == .forward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .pageDown, readingDirection: .ltr, layoutMode: mode) == .forward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .pageUp, readingDirection: .ltr, layoutMode: mode) == .backward)
        }

        // Vertical scroll ignores readingDirection for arrows: Left retreats, Right advances.
        for direction in [ReadingDirection.rtl, ReadingDirection.ltr] {
            #expect(MangaKeyboardNavigationPolicy.step(for: .leftArrow, readingDirection: direction, layoutMode: .vertical) == .backward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .rightArrow, readingDirection: direction, layoutMode: .vertical) == .forward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .space, readingDirection: direction, layoutMode: .vertical) == .forward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .pageDown, readingDirection: direction, layoutMode: .vertical) == .forward)
            #expect(MangaKeyboardNavigationPolicy.step(for: .pageUp, readingDirection: direction, layoutMode: .vertical) == .backward)
        }
    }

    @Test func initialPageLoadFailureTrackerReportsOnceBeforeFirstRender() {
        var tracker = InitialPageLoadFailureTracker()

        // Failure on a non-current page does not fire or lock out the initial page.
        #expect(tracker.failureMessageIfInitialLoad(failedPage: 1, currentPageIndex: 0) == nil)
        #expect(tracker.didReportInitialLoadFailure == false)

        // First failure on the active initial page reports once.
        let message = tracker.failureMessageIfInitialLoad(failedPage: 0, currentPageIndex: 0)
        #expect(message == "Unable to load page 1. Check your connection or download this volume for offline reading.")
        #expect(tracker.didReportInitialLoadFailure == true)

        // Subsequent failures do not re-fire.
        #expect(tracker.failureMessageIfInitialLoad(failedPage: 0, currentPageIndex: 0) == nil)

        // Once any page has rendered, initial-load failure never reports again.
        var renderedTracker = InitialPageLoadFailureTracker()
        renderedTracker.markPageRendered()
        #expect(renderedTracker.hasRenderedAnyPage == true)
        #expect(renderedTracker.failureMessageIfInitialLoad(failedPage: 0, currentPageIndex: 0) == nil)
    }

    @Test func stateMachineSupportsBackwardBoundaryAndOppositeDirectionSwitching() {
        var machine = EndOfVolumeStateMachine()
        let t0 = Date(timeIntervalSince1970: 5_000)
        let prevHint = NextVolumeHint(
            volumeID: "vol-1",
            currentShortLabel: "Vol. 2",
            nextShortLabel: "Vol. 1",
            nextVolumeTitle: "Volume 1: Beginning"
        )

        // Arm previous volume on first backward attempt.
        let armedPrev = machine.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: prevHint,
            currentShortLabel: "Vol. 2",
            now: t0
        )
        #expect(armedPrev == .armed(prevHint))
        #expect(machine.bannerState == .armedPreviousVolume(prevHint, interaction: .tap))

        // Bounce guard ignores immediate repeat in same direction.
        let bounce = machine.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: prevHint,
            currentShortLabel: "Vol. 2",
            now: t0.addingTimeInterval(0.10)
        )
        #expect(bounce == .ignored)
        #expect(machine.bannerState == .armedPreviousVolume(prevHint, interaction: .tap))

        // Opposite direction switches arm to next volume instead of confirming previous.
        let switchedToNext = machine.handleBoundaryAttempt(
            direction: .next,
            targetVolume: sampleHint,
            currentShortLabel: "Vol. 2",
            now: t0.addingTimeInterval(0.12)
        )
        #expect(switchedToNext == .armed(sampleHint))
        #expect(machine.bannerState == .armedNextVolume(sampleHint, interaction: .tap))

        // Switching back to previous re-arms previous cleanly.
        let switchedBack = machine.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: prevHint,
            currentShortLabel: "Vol. 2",
            now: t0.addingTimeInterval(0.15)
        )
        #expect(switchedBack == .armed(prevHint))
        #expect(machine.bannerState == .armedPreviousVolume(prevHint, interaction: .tap))

        // Confirm after guard interval.
        let confirmedPrev = machine.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: prevHint,
            currentShortLabel: "Vol. 2",
            now: t0.addingTimeInterval(0.45)
        )
        #expect(confirmedPrev == .confirmed(prevHint))
        #expect(machine.bannerState == .hidden)

        // Direct pill tap confirms previous volume immediately, bypassing guard.
        _ = machine.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: prevHint,
            currentShortLabel: "Vol. 2",
            now: t0.addingTimeInterval(1.0)
        )
        let directConfirm = machine.confirmArmedTransition()
        #expect(directConfirm?.direction == .previous)
        #expect(directConfirm?.hint == prevHint)
        #expect(machine.bannerState == .hidden)

        // Nil target on previous shows startOfSeries.
        let atStart = machine.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: nil,
            currentShortLabel: "Vol. 1",
            now: t0.addingTimeInterval(2.0)
        )
        #expect(atStart == .showStartOfSeries)
        #expect(machine.bannerState == .startOfSeries(currentShortLabel: "Vol. 1"))
    }

    @Test @MainActor func coordinatorTracksAnchorAndAutoDisarmsBackwardStates() async {
        let coordinator = EndOfVolumeCoordinator(
            armDuration: 0.05,
            endOfSeriesDuration: 0.05,
            retriggerGuardInterval: 0.01
        )
        let prevHint = NextVolumeHint(
            volumeID: "vol-1",
            currentShortLabel: "Vol. 2",
            nextShortLabel: "Vol. 1",
            nextVolumeTitle: "Volume 1"
        )
        let tapAnchor = VolumeBoundaryAnchor(normalizedX: 0.12, normalizedY: 0.45)
        var confirmedDirections: [VolumeBoundaryDirection] = []

        coordinator.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: prevHint,
            currentShortLabel: "Vol. 2",
            anchor: tapAnchor
        ) { direction, _ in
            confirmedDirections.append(direction)
        }
        #expect(coordinator.bannerState == .armedPreviousVolume(prevHint, interaction: .tap))
        #expect(coordinator.displayAnchor == tapAnchor)

        // Direct pill confirm fires with .previous and preserves displayAnchor for exit fade.
        coordinator.confirmArmedTransition { direction, _ in
            confirmedDirections.append(direction)
        }
        #expect(confirmedDirections == [.previous])
        #expect(coordinator.bannerState == .hidden)
        #expect(coordinator.displayAnchor == tapAnchor)

        // Start of series auto-dismisses and stores nil anchor for keyboard.
        coordinator.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: nil,
            currentShortLabel: "Vol. 1",
            anchor: nil
        ) { direction, _ in
            confirmedDirections.append(direction)
        }
        #expect(coordinator.bannerState == .startOfSeries(currentShortLabel: "Vol. 1"))
        #expect(coordinator.displayAnchor == nil)

        for _ in 0..<50 {
            if coordinator.bannerState == .hidden { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.bannerState == .hidden)
        #expect(confirmedDirections == [.previous])
    }

    @Test func boundaryDetectorStartHorizontalAndVertical() {
        let viewportWidth = 400.0
        let contentWidth = 1_200.0
        let maxOffsetX = contentWidth - viewportWidth // 800.0

        #expect(ReaderEndBoundaryDetector.isAtHorizontalStart(slotIndex: 0, slotCount: 3) == true)
        #expect(ReaderEndBoundaryDetector.isAtHorizontalStart(slotIndex: 1, slotCount: 3) == false)
        #expect(ReaderEndBoundaryDetector.isAtHorizontalStart(slotIndex: 0, slotCount: 0) == false)

        // LTR start is at offset 0; pulling left (negative offset/velocity) triggers start.
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalStart(
                dragStartWasAtStart: true,
                direction: .ltr,
                contentOffsetX: -37.0,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: 0.0
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalStart(
                dragStartWasAtStart: true,
                direction: .ltr,
                contentOffsetX: 0.0,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: -0.4
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalStart(
                dragStartWasAtStart: false,
                direction: .ltr,
                contentOffsetX: -37.0,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: -0.4
            ) == false
        )

        // RTL start is at maxOffsetX; pulling right (offset > maxOffsetX or positive velocity) triggers start.
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalStart(
                dragStartWasAtStart: true,
                direction: .rtl,
                contentOffsetX: maxOffsetX + 37.0,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: 0.0
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalStart(
                dragStartWasAtStart: true,
                direction: .rtl,
                contentOffsetX: maxOffsetX,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: 0.4
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerHorizontalStart(
                dragStartWasAtStart: true,
                direction: .rtl,
                contentOffsetX: maxOffsetX,
                viewportWidth: viewportWidth,
                contentWidth: contentWidth,
                velocityX: -0.4
            ) == false
        )

        // Vertical top overscroll.
        #expect(
            ReaderEndBoundaryDetector.isAtVerticalTop(
                contentOffsetY: 24.0,
                viewportHeight: 800.0,
                contentHeight: 2_400.0
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.isAtVerticalTop(
                contentOffsetY: 25.0,
                viewportHeight: 800.0,
                contentHeight: 2_400.0
            ) == false
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerVerticalStart(
                dragStartWasAtTop: true,
                contentOffsetY: -45.0,
                viewportHeight: 800.0,
                contentHeight: 2_400.0
            ) == true
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerVerticalStart(
                dragStartWasAtTop: true,
                contentOffsetY: -44.0,
                viewportHeight: 800.0,
                contentHeight: 2_400.0
            ) == false
        )
        #expect(
            ReaderEndBoundaryDetector.shouldTriggerVerticalStart(
                dragStartWasAtTop: false,
                contentOffsetY: -50.0,
                viewportHeight: 800.0,
                contentHeight: 2_400.0
            ) == false
        )
    }

    @Test func bannerCopyMatchesInteractionGesture() {
        let prevHint = NextVolumeHint(
            volumeID: "vol-1",
            currentShortLabel: "Vol. 2",
            nextShortLabel: "Vol. 1",
            nextVolumeTitle: "Volume 1"
        )
        var machine = EndOfVolumeStateMachine()
        let t0 = Date(timeIntervalSince1970: 9_000)

        _ = machine.handleBoundaryAttempt(
            direction: .next,
            targetVolume: sampleHint,
            currentShortLabel: "Vol. 1",
            interaction: .tap,
            now: t0
        )
        #expect(machine.bannerState.bannerMessage == "End of Vol. 1 · Tap again for Vol. 2")

        machine.disarm()
        _ = machine.handleBoundaryAttempt(
            direction: .next,
            targetVolume: sampleHint,
            currentShortLabel: "Vol. 1",
            interaction: .swipe,
            now: t0.addingTimeInterval(1)
        )
        #expect(machine.bannerState == .armedNextVolume(sampleHint, interaction: .swipe))
        #expect(machine.bannerState.bannerMessage == "End of Vol. 1 · Swipe again for Vol. 2")

        machine.disarm()
        _ = machine.handleBoundaryAttempt(
            direction: .next,
            targetVolume: sampleHint,
            currentShortLabel: "Vol. 1",
            interaction: .keyboard,
            now: t0.addingTimeInterval(2)
        )
        #expect(machine.bannerState == .armedNextVolume(sampleHint, interaction: .keyboard))
        #expect(machine.bannerState.bannerMessage == "End of Vol. 1 · Press again for Vol. 2")

        machine.disarm()
        _ = machine.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: prevHint,
            currentShortLabel: "Vol. 2",
            interaction: .tap,
            now: t0.addingTimeInterval(3)
        )
        #expect(machine.bannerState.bannerMessage == "Start of Vol. 2 · Tap again for Vol. 1")

        machine.disarm()
        _ = machine.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: prevHint,
            currentShortLabel: "Vol. 2",
            interaction: .swipe,
            now: t0.addingTimeInterval(4)
        )
        #expect(machine.bannerState.bannerMessage == "Start of Vol. 2 · Swipe again for Vol. 1")

        machine.disarm()
        _ = machine.handleBoundaryAttempt(
            direction: .previous,
            targetVolume: prevHint,
            currentShortLabel: "Vol. 2",
            interaction: .keyboard,
            now: t0.addingTimeInterval(5)
        )
        #expect(machine.bannerState.bannerMessage == "Start of Vol. 2 · Press again for Vol. 1")
    }

    @Test func bannerLayoutPositionsNearTapAndClampsClearOfEdgesAndHUD() {
        let width = 1024.0
        let height = 1366.0
        let pillWidth = 280.0
        let pillHeight = 40.0
        let margin = 14.0
        let expectedVerticalDistance = (pillHeight / 2.0) + VolumeBoundaryBannerLayout.defaultFingerClearance
        #expect(VolumeBoundaryBannerLayout.defaultFingerClearance >= 72.0)

        // 1. Tap near the far left edge clamps inside the left margin; inner-left tap centers directly over the finger.
        let leftOuterCenter = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: width,
            containerHeight: height,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.05, normalizedY: 0.50),
            horizontalMargin: margin,
            topSafeClearance: 24.0,
            bottomSafeClearance: 20.0
        )
        #expect(leftOuterCenter.x == margin + pillWidth / 2.0) // 154.0
        #expect(leftOuterCenter.y == (height * 0.50) - expectedVerticalDistance)
        #expect((height * 0.50) - (leftOuterCenter.y + pillHeight / 2.0) >= VolumeBoundaryBannerLayout.defaultFingerClearance)

        let leftInnerCenter = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: 1376.0,
            containerHeight: 1032.0,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.25, normalizedY: 0.50),
            horizontalMargin: margin,
            topSafeClearance: 24.0,
            bottomSafeClearance: 20.0
        )
        #expect(leftInnerCenter.x == 1376.0 * 0.25)
        #expect((1032.0 * 0.50) - (leftInnerCenter.y + pillHeight / 2.0) >= VolumeBoundaryBannerLayout.defaultFingerClearance)

        // 2. Tap near the right side centers directly over the finger, clamping inside the right margin near the edge.
        let rightCenter = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: width,
            containerHeight: height,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.75, normalizedY: 0.60),
            horizontalMargin: margin,
            topSafeClearance: 24.0,
            bottomSafeClearance: 20.0
        )
        #expect(rightCenter.x == width * 0.75) // 768.0
        #expect(rightCenter.y == (height * 0.60) - expectedVerticalDistance)
        #expect((height * 0.60) - (rightCenter.y + pillHeight / 2.0) >= VolumeBoundaryBannerLayout.defaultFingerClearance)

        let rightOuterCenter = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: width,
            containerHeight: height,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.95, normalizedY: 0.60),
            horizontalMargin: margin,
            topSafeClearance: 24.0,
            bottomSafeClearance: 20.0
        )
        #expect(rightOuterCenter.x == width - margin - pillWidth / 2.0) // 870.0

        // 2b. Centered drag/swipe stays centered horizontally while clearing the touch point vertically.
        let centerSwipe = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: width,
            containerHeight: height,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.50, normalizedY: 0.55),
            horizontalMargin: margin,
            topSafeClearance: 24.0,
            bottomSafeClearance: 20.0
        )
        #expect(centerSwipe.x == width / 2.0)
        #expect((height * 0.55) - (centerSwipe.y + pillHeight / 2.0) >= VolumeBoundaryBannerLayout.defaultFingerClearance)

        // 3. Tap near top (just below open top HUD) flips below tap with full finger clearance.
        let topClearance = 88.0
        let tapTopY = height * 0.08 // 109.28
        let nearTop = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: width,
            containerHeight: height,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.15, normalizedY: 0.08),
            horizontalMargin: margin,
            topSafeClearance: topClearance,
            bottomSafeClearance: 220.0
        )
        #expect(nearTop.y >= topClearance + pillHeight / 2.0)
        #expect((nearTop.y - pillHeight / 2.0) - tapTopY >= VolumeBoundaryBannerLayout.defaultFingerClearance - 0.001)

        // 4. Tap near bottom HUD clamps strictly above bottom HUD and stays clear of the tap point.
        let bottomClearance = 220.0
        let tapBottomY = height * 0.92 // 1256.72 (above-tap 1164.72 exceeds maxCenterY 1126.0)
        let nearBottomHUD = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: width,
            containerHeight: height,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.85, normalizedY: 0.92),
            horizontalMargin: margin,
            topSafeClearance: 88.0,
            bottomSafeClearance: bottomClearance
        )
        #expect(nearBottomHUD.y == height - bottomClearance - pillHeight / 2.0)
        #expect(tapBottomY - (nearBottomHUD.y + pillHeight / 2.0) >= VolumeBoundaryBannerLayout.defaultFingerClearance)

        // 4a. Tap at the very top edge (HUD closed) flips below the tap with full finger clearance.
        let veryTopTapY = height * 0.03
        let veryTop = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: width,
            containerHeight: height,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.12, normalizedY: 0.03),
            horizontalMargin: margin,
            topSafeClearance: 20.0,
            bottomSafeClearance: 20.0
        )
        #expect(veryTop.y - pillHeight / 2.0 >= veryTopTapY + VolumeBoundaryBannerLayout.defaultFingerClearance - 0.001)

        // 4a2. Tap at the very bottom edge (HUD closed) stays above the tap and clear of bottom safe margin.
        let veryBottomTapY = height * 0.98
        let veryBottom = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: width,
            containerHeight: height,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.88, normalizedY: 0.98),
            horizontalMargin: margin,
            topSafeClearance: 20.0,
            bottomSafeClearance: 32.0
        )
        #expect(veryBottom.y + pillHeight / 2.0 <= height - 32.0 + 0.001)
        #expect(veryBottomTapY - (veryBottom.y + pillHeight / 2.0) >= VolumeBoundaryBannerLayout.defaultFingerClearance - 0.001)

        // 4b. Tight vertical viewport picks the side farthest from the tap instead of clamping onto the finger.
        let tightViewport = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: 852.0,
            containerHeight: 393.0,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.10, normalizedY: 0.30), // y = 117.9
            horizontalMargin: margin,
            topSafeClearance: 88.0, // minCenterY = 108
            bottomSafeClearance: 205.0 // maxCenterY = 168 (< 117.9 + 64)
        )
        #expect(tightViewport.y == 168.0)
        #expect((tightViewport.y - pillHeight / 2.0) > 117.9)

        // 5. Unanchored (keyboard) centers horizontally above bottom clearance (HUD open or closed).
        let unanchored = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: width,
            containerHeight: height,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: nil,
            horizontalMargin: margin,
            topSafeClearance: 88.0,
            bottomSafeClearance: bottomClearance
        )
        #expect(unanchored.x == width / 2.0)
        #expect(unanchored.y == height - bottomClearance - pillHeight / 2.0)

        // 6. Narrow screen centers horizontally if pill fills width.
        let narrow = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: 300.0,
            containerHeight: 700.0,
            pillWidth: 280.0,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.05, normalizedY: 0.5),
            horizontalMargin: margin,
            topSafeClearance: 24.0,
            bottomSafeClearance: 20.0
        )
        #expect(narrow.x == 150.0)

        // 7. Landscape horizontal safe-area insets (Dynamic Island / notch) keep pill inside safe bounds.
        let landscapeLeading = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: 852.0,
            containerHeight: 393.0,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.02, normalizedY: 0.5),
            horizontalMargin: margin,
            leadingInset: 59.0,
            trailingInset: 59.0,
            topSafeClearance: 12.0,
            bottomSafeClearance: 29.0
        )
        #expect(landscapeLeading.x == 59.0 + margin + pillWidth / 2.0)

        let landscapeTrailing = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: 852.0,
            containerHeight: 393.0,
            pillWidth: pillWidth,
            pillHeight: pillHeight,
            anchor: VolumeBoundaryAnchor(normalizedX: 0.98, normalizedY: 0.5),
            horizontalMargin: margin,
            leadingInset: 59.0,
            trailingInset: 59.0,
            topSafeClearance: 12.0,
            bottomSafeClearance: 29.0
        )
        #expect(landscapeTrailing.x == 852.0 - 59.0 - margin - pillWidth / 2.0)
    }

    #if canImport(UIKit)
    @Test @MainActor func mangaControllerTriggersEndOfVolumeOnSingleAndFinalSlotsAndKeyCommands() throws {
        struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (20, 30) }
        }

        let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        }.pngData()!

        let edition = Edition(id: "v1:raw", key: "raw", label: "Raw", pageCount: 1, isDefault: true, volumeID: "v1")
        let singlePageVolume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Vol 1", editions: [edition])

        let singleController = MangaReaderViewController(
            volume: singlePageVolume,
            editions: [edition],
            initialEditionKey: "raw",
            initialPage: 0,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .single),
            providerFactory: { _ in StubProvider(pageCount: 1, data: png) }
        )
        singleController.loadViewIfNeeded()
        singleController.view.frame = CGRect(x: 0, y: 0, width: 400, height: 600)
        singleController.view.layoutIfNeeded()

        var reachedEndCount = 0
        singleController.onReachEndOfVolume = {
            reachedEndCount += 1
        }

        #expect(singleController.canBecomeFirstResponder == true)
        let commands = try #require(singleController.keyCommands)
        let leftCommand = try #require(commands.first { $0.input == UIKeyCommand.inputLeftArrow })
        let rightCommand = try #require(commands.first { $0.input == UIKeyCommand.inputRightArrow })
        let spaceCommand = try #require(commands.first { $0.input == " " })
        let pageDownCommand = try #require(commands.first { $0.input == UIKeyCommand.inputPageDown })
        let pageUpCommand = try #require(commands.first { $0.input == UIKeyCommand.inputPageUp })

        // Backward commands on single-slot volume must NOT trigger end-of-volume.
        singleController.stepBackward(animated: false)
        _ = singleController.perform(rightCommand.action, with: rightCommand)
        _ = singleController.perform(pageUpCommand.action, with: pageUpCommand)
        #expect(reachedEndCount == 0)

        // Forward commands on single-slot volume DO trigger end-of-volume.
        singleController.stepForward(animated: false)
        _ = singleController.perform(leftCommand.action, with: leftCommand)
        _ = singleController.perform(spaceCommand.action, with: spaceCommand)
        _ = singleController.perform(pageDownCommand.action, with: pageDownCommand)
        #expect(reachedEndCount == 4)

        // LTR flips left/right arrows.
        singleController.setReadingDirection(.ltr)
        _ = singleController.perform(leftCommand.action, with: leftCommand)
        #expect(reachedEndCount == 4)
        _ = singleController.perform(rightCommand.action, with: rightCommand)
        #expect(reachedEndCount == 5)

        // Multi-page double-spread: advances to final spread before triggering end-of-volume.
        let multiEdition = Edition(id: "v2:raw", key: "raw", label: "Raw", pageCount: 3, isDefault: true, volumeID: "v2")
        let multiVolume = Volume(id: "v2", sourceID: "s1", seriesID: "ser1", title: "Vol 2", editions: [multiEdition])
        let multiController = MangaReaderViewController(
            volume: multiVolume,
            editions: [multiEdition],
            initialEditionKey: "raw",
            initialPage: 0,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .doubleSpread),
            providerFactory: { _ in StubProvider(pageCount: 3, data: png) }
        )
        multiController.loadViewIfNeeded()
        multiController.view.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        multiController.view.layoutIfNeeded()

        var multiEndCount = 0
        multiController.onReachEndOfVolume = {
            multiEndCount += 1
        }
        multiController.stepForward(animated: false)
        #expect(multiEndCount == 0)
        #expect(multiController.currentSnapshot.currentPageIndex == 1)
        multiController.stepForward(animated: false)
        #expect(multiEndCount == 1)
    }

    @Test @MainActor func mangaControllerReportsInitialPageLoadFailureOnce() async throws {
        struct FailingProvider: PageProvider, Sendable {
            let pageCount: Int
            func pageData(at index: Int) async throws -> Data {
                throw URLError(.notConnectedToInternet)
            }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
        }

        let edition = Edition(id: "v1:raw", key: "raw", label: "Raw", pageCount: 4, isDefault: true, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Vol 1", editions: [edition])

        let controller = MangaReaderViewController(
            volume: volume,
            editions: [edition],
            initialEditionKey: "raw",
            initialPage: 0,
            providerFactory: { _ in FailingProvider(pageCount: 4) }
        )

        var failures: [String] = []
        controller.onInitialPageLoadFailure = { message in
            failures.append(message)
        }

        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 400, height: 600)
        controller.view.layoutIfNeeded()

        for _ in 0..<50 {
            if !failures.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(failures == [
            "Unable to load page 1. Check your connection or download this volume for offline reading."
        ])

        // Also verify MangaReaderView compiles with both legacy and Task 3 parameters.
        _ = MangaReaderView(
            volume: volume,
            editions: [edition],
            currentVolumeShortLabel: "Vol. 1",
            nextVolumeHint: sampleHint,
            providerFactory: { _ in FailingProvider(pageCount: 4) },
            onAdvanceToNextVolume: {},
            onInitialPageLoadFailure: { _ in },
            pageMeasurer: nil
        )
    }

    @Test @MainActor func mangaControllerDoesNotReportInitialFailureAfterPageRenderedOrEditionSwap() async throws {
        actor AttemptRecorder {
            private var attempts: [(edition: String, page: Int)] = []

            func record(edition: String, page: Int) {
                attempts.append((edition, page))
            }

            func contains(edition: String, page: Int) -> Bool {
                attempts.contains { $0.edition == edition && $0.page == page }
            }
        }

        struct SelectiveProvider: PageProvider, Sendable {
            let editionKey: String
            let pageCount: Int
            let failingPages: Set<Int>
            let data: Data
            let recorder: AttemptRecorder

            func pageData(at index: Int) async throws -> Data {
                await recorder.record(edition: editionKey, page: index)
                if failingPages.contains(index) {
                    throw URLError(.notConnectedToInternet)
                }
                return data
            }

            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (20, 30) }
        }

        func cellHasRenderedImage(_ cell: UICollectionViewCell) -> Bool {
            func walk(_ view: UIView) -> Bool {
                if view is UIActivityIndicatorView {
                    return false
                }
                if let imageView = view as? UIImageView, imageView.image != nil {
                    return true
                }
                return view.subviews.contains(where: walk)
            }
            return walk(cell.contentView)
        }

        func cellVisibleErrorText(_ cell: UICollectionViewCell) -> String? {
            func walk(_ view: UIView) -> String? {
                if let label = view as? UILabel, !label.isHidden, let text = label.text, !text.isEmpty {
                    return text
                }
                for subview in view.subviews {
                    if let found = walk(subview) {
                        return found
                    }
                }
                return nil
            }
            return walk(cell.contentView)
        }

        let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        }.pngData()!

        let raw = Edition(id: "v1:raw", key: "raw", label: "Raw", pageCount: 3, isDefault: true, volumeID: "v1")
        let en = Edition(id: "v1:en", key: "en", label: "English", pageCount: 3, isDefault: false, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Vol 1", editions: [raw, en])
        let recorder = AttemptRecorder()

        let controller = MangaReaderViewController(
            volume: volume,
            editions: [raw, en],
            initialEditionKey: "raw",
            initialPage: 0,
            providerFactory: { ed in
                if ed.key == "raw" {
                    return SelectiveProvider(
                        editionKey: "raw",
                        pageCount: 3,
                        failingPages: [1],
                        data: png,
                        recorder: recorder
                    )
                }
                return SelectiveProvider(
                    editionKey: "en",
                    pageCount: 3,
                    failingPages: [2],
                    data: png,
                    recorder: recorder
                )
            }
        )

        var failures: [String] = []
        controller.onInitialPageLoadFailure = { message in
            failures.append(message)
        }

        var window: UIWindow? = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window?.rootViewController = controller
        window?.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer { window = nil }

        let collectionView = try #require(controller.view.subviews.first { $0 is UICollectionView } as? UICollectionView)
        collectionView.layoutIfNeeded()

        // 1. Wait until initial page 0 has actually been requested and rendered in its cell.
        var renderedInitialPage = false
        for _ in 0..<50 {
            let attempted = await recorder.contains(edition: "raw", page: 0)
            let display0 = SpreadLayoutCalculator.displayIndex(
                forSlot: 0,
                slotCount: 3,
                direction: controller.currentSnapshot.readingDirection,
                mode: controller.currentSnapshot.layoutMode
            )
            if attempted,
               let cell = collectionView.cellForItem(at: IndexPath(item: display0, section: 0)),
               cellHasRenderedImage(cell)
            {
                renderedInitialPage = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(renderedInitialPage == true)
        #expect(failures.isEmpty)

        // 2. Step to failing page 1 in "raw" and confirm cellForItemAt handled the failure inline without reporting initial-load failure.
        controller.stepForward(animated: false)
        collectionView.layoutIfNeeded()

        var showedRawPage2Error = false
        for _ in 0..<50 {
            let attempted = await recorder.contains(edition: "raw", page: 1)
            let display1 = SpreadLayoutCalculator.displayIndex(
                forSlot: 1,
                slotCount: 3,
                direction: controller.currentSnapshot.readingDirection,
                mode: controller.currentSnapshot.layoutMode
            )
            if attempted,
               let cell = collectionView.cellForItem(at: IndexPath(item: display1, section: 0)),
               cellVisibleErrorText(cell) == "Unable to load page 2."
            {
                showedRawPage2Error = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(showedRawPage2Error == true)
        #expect(failures.isEmpty)

        // 3. Switch to "en" (preserving hasRenderedAnyPage) and jump to failing page 2; verify inline error without initial-load promotion.
        controller.switchEdition(to: "en")
        for _ in 0..<50 {
            if controller.currentSnapshot.editionKey == "en" && !controller.currentSnapshot.isSwappingEdition {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.currentSnapshot.editionKey == "en")
        collectionView.layoutIfNeeded()

        controller.jumpToPage(2, animated: false)
        collectionView.layoutIfNeeded()

        var showedEnPage3Error = false
        for _ in 0..<50 {
            let attempted = await recorder.contains(edition: "en", page: 2)
            let display2 = SpreadLayoutCalculator.displayIndex(
                forSlot: 2,
                slotCount: 3,
                direction: controller.currentSnapshot.readingDirection,
                mode: controller.currentSnapshot.layoutMode
            )
            if attempted,
               let cell = collectionView.cellForItem(at: IndexPath(item: display2, section: 0)),
               cellVisibleErrorText(cell) == "Unable to load page 3."
            {
                showedEnPage3Error = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(showedEnPage3Error == true)
        #expect(failures.isEmpty)
    }

    @Test @MainActor func mangaControllerScrollOverscrollTriggersEndOfVolumeOnlyWhenStartedAtEnd() async throws {
        struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (20, 30) }
        }

        let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        }.pngData()!

        let edition = Edition(id: "v1:raw", key: "raw", label: "Raw", pageCount: 3, isDefault: true, volumeID: "v1")
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Vol 1", editions: [edition])

        let controller = MangaReaderViewController(
            volume: volume,
            editions: [edition],
            initialEditionKey: "raw",
            initialPage: 1,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .single),
            providerFactory: { _ in StubProvider(pageCount: 3, data: png) }
        )

        var window: UIWindow? = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window?.rootViewController = controller
        window?.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer { window = nil }

        let collectionView = try #require(controller.view.subviews.first { $0 is UICollectionView } as? UICollectionView)
        var reachedEndCount = 0
        controller.onReachEndOfVolume = {
            reachedEndCount += 1
        }

        // Starting drag NOT at end must never trigger even with overscroll past RTL edge.
        controller.scrollViewWillBeginDragging(collectionView)
        collectionView.contentOffset = CGPoint(x: -50, y: 0)
        var target = CGPoint.zero
        controller.scrollViewWillEndDragging(collectionView, withVelocity: CGPoint(x: -0.5, y: 0), targetContentOffset: &target)
        try await Task.sleep(for: .milliseconds(50))
        #expect(reachedEndCount == 0)

        // Move to final slot and pull past RTL edge -> triggers.
        controller.jumpToPage(2, animated: false)
        collectionView.layoutIfNeeded()
        controller.scrollViewWillBeginDragging(collectionView)
        collectionView.contentOffset = CGPoint(x: -40, y: 0)
        controller.scrollViewWillEndDragging(collectionView, withVelocity: .zero, targetContentOffset: &target)
        for _ in 0..<25 {
            if reachedEndCount > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reachedEndCount == 1)

        // Vertical scroll: only triggers past bottom when drag began near bottom.
        controller.setLayoutMode(.vertical)
        controller.jumpToPage(0, animated: false)
        collectionView.layoutIfNeeded()
        controller.scrollViewWillBeginDragging(collectionView)
        let maxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        collectionView.contentOffset = CGPoint(x: 0, y: maxY + 60)
        controller.scrollViewWillEndDragging(collectionView, withVelocity: .zero, targetContentOffset: &target)
        try await Task.sleep(for: .milliseconds(50))
        #expect(reachedEndCount == 1)

        collectionView.layoutIfNeeded()
        let settledMaxY = max(0, collectionView.contentSize.height - collectionView.bounds.height)
        collectionView.contentOffset = CGPoint(x: 0, y: settledMaxY)
        controller.scrollViewWillBeginDragging(collectionView)
        collectionView.contentOffset = CGPoint(x: 0, y: settledMaxY + 50)
        controller.scrollViewWillEndDragging(collectionView, withVelocity: .zero, targetContentOffset: &target)
        for _ in 0..<25 {
            if reachedEndCount > 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reachedEndCount == 2)

        // LTR multi-page overscroll only triggers past maxOffsetX.
        controller.setLayoutMode(.single)
        controller.setReadingDirection(.ltr)
        controller.jumpToPage(2, animated: false)
        collectionView.layoutIfNeeded()
        let maxX = max(0, collectionView.contentSize.width - collectionView.bounds.width)
        controller.scrollViewWillBeginDragging(collectionView)
        collectionView.contentOffset = CGPoint(x: maxX - 50, y: 0)
        controller.scrollViewWillEndDragging(collectionView, withVelocity: CGPoint(x: -0.5, y: 0), targetContentOffset: &target)
        try await Task.sleep(for: .milliseconds(50))
        #expect(reachedEndCount == 2)

        controller.scrollViewWillBeginDragging(collectionView)
        collectionView.contentOffset = CGPoint(x: maxX + 40, y: 0)
        controller.scrollViewWillEndDragging(collectionView, withVelocity: .zero, targetContentOffset: &target)
        for _ in 0..<25 {
            if reachedEndCount > 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reachedEndCount == 3)

        // Single-slot comic: backward swipe does NOT trigger, forward swipe DOES trigger.
        let singleEdition = Edition(id: "v1:single", key: "single", label: "Single", pageCount: 1, isDefault: true, volumeID: "v1-single")
        let singleVolume = Volume(id: "v1-single", sourceID: "s1", seriesID: "ser1", title: "One-Shot", editions: [singleEdition])
        let singleController = MangaReaderViewController(
            volume: singleVolume,
            editions: [singleEdition],
            initialEditionKey: "single",
            initialPage: 0,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .single),
            providerFactory: { _ in StubProvider(pageCount: 1, data: png) }
        )
        window?.rootViewController = singleController
        singleController.view.layoutIfNeeded()
        let singleCollectionView = try #require(singleController.view.subviews.first { $0 is UICollectionView } as? UICollectionView)
        var singleEndCount = 0
        singleController.onReachEndOfVolume = {
            singleEndCount += 1
        }

        // RTL backward swipe (positive velocity/offset) must not trigger.
        singleController.scrollViewWillBeginDragging(singleCollectionView)
        singleCollectionView.contentOffset = CGPoint(x: 40, y: 0)
        singleController.scrollViewWillEndDragging(singleCollectionView, withVelocity: CGPoint(x: 0.5, y: 0), targetContentOffset: &target)
        try await Task.sleep(for: .milliseconds(50))
        #expect(singleEndCount == 0)

        // RTL forward flick (negative velocity at edge) triggers.
        singleController.scrollViewWillBeginDragging(singleCollectionView)
        singleCollectionView.contentOffset = .zero
        singleController.scrollViewWillEndDragging(singleCollectionView, withVelocity: CGPoint(x: -0.5, y: 0), targetContentOffset: &target)
        for _ in 0..<25 {
            if singleEndCount > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(singleEndCount == 1)
    }

    /// How often to look, every 20 ms, for the first chapter. WebKit is slow to start on a simulator that is
    /// itself still starting for the first time.
    private static let looksForFirstChapter = 3000

    @Test @MainActor func bookControllerTriggersEndOfBookOnFinalChapterAndScrollOverscroll() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-eov-epub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("test.epub")
        let tallParagraphs = (1...60).map { "<p>Line \($0): Testing EPUB end of volume scroll boundary detection.</p>" }.joined()
        try Self.writeStoredZIP(
            to: epubURL,
            entries: [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8)),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Test EPUB</dc:title>
                    <dc:identifier id="uid">urn:uuid:eov-test-1</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                    <itemref idref="ch2"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/ch1.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <body><h1>Chapter 1</h1>\(tallParagraphs)</body>
                </html>
                """.utf8)),
                ("OEBPS/ch2.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <body><h1>Chapter 2</h1>\(tallParagraphs)</body>
                </html>
                """.utf8)),
            ]
        )

        let archive = try EPUBArchive(fileURL: epubURL)
        let edition = Edition(
            id: "book-1:epub",
            key: "epub",
            label: "EPUB",
            pageCount: 2,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "book-1"
        )
        let volume = Volume(
            id: "book-1",
            sourceID: "s1",
            seriesID: "ser1",
            title: "Book 1",
            volumeNumber: 1,
            mediaKind: .epub,
            editions: [edition]
        )

        let controller = BookReaderViewController(
            volume: volume,
            archive: archive,
            editions: [edition],
            activeEditionKey: "epub",
            initialLocator: nil,
            preferences: BookReaderPreferences(layoutMode: .paged)
        )

        var notices: [String] = []
        var chapterReadyEmissions: [Int: Int] = [:]
        controller.onNotice = { message in
            notices.append(message)
        }
        controller.onStateChange = { snapshot in
            chapterReadyEmissions[snapshot.chapterIndex, default: 0] += 1
        }

        var firstContentReadyCount = 0
        controller.onFirstContentReady = {
            firstContentReadyCount += 1
        }
        var window: UIWindow? = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window?.rootViewController = controller
        window?.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer {
            controller.cleanup()
            window = nil
        }

        // Wait for initial chapter 0 to finish loading (viewDidLoad + handleChapterReady >= 2).
        for _ in 0..<Self.looksForFirstChapter {
            if chapterReadyEmissions[0, default: 0] >= 2 && firstContentReadyCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(chapterReadyEmissions[0, default: 0] >= 2)
        #expect(firstContentReadyCount == 1)

        var reachedEndCount = 0
        controller.onReachEndOfBook = nil

        // Advancing from chapter 0 moves to chapter 1 without triggering end-of-book.
        controller.turnToNextChapter()
        for _ in 0..<150 {
            if controller.currentSnapshot.chapterIndex == 1 && chapterReadyEmissions[1, default: 0] >= 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.currentSnapshot.chapterIndex == 1)
        #expect(notices.isEmpty)

        // With onReachEndOfBook == nil on the final chapter, fallback emits "End of book" notice.
        controller.turnToNextChapter()
        #expect(notices == ["End of book"])

        // With onReachEndOfBook set, turnToNextChapter() calls it instead of "End of book" notice.
        controller.onReachEndOfBook = {
            reachedEndCount += 1
        }
        controller.turnToNextChapter()
        #expect(reachedEndCount == 1)
        #expect(notices == ["End of book"])

        // Advancing through non-final pages in paged mode must NOT trigger onReachEndOfBook.
        #expect(controller.currentSnapshot.pagesInChapter > 1)
        let lastPage = controller.currentSnapshot.pagesInChapter - 1
        for _ in 0..<lastPage {
            controller.turnToNextPage()
        }
        #expect(controller.currentSnapshot.pageInChapter == lastPage)
        #expect(reachedEndCount == 1)

        // Keyboard forward commands (Space / Page Down / Right Arrow) on final page trigger onReachEndOfBook,
        // while backward commands (Left Arrow / Page Up) must NOT.
        let commands = try #require(controller.keyCommands)
        let spaceCommand = try #require(commands.first { $0.input == " " })
        let rightArrowCommand = try #require(commands.first { $0.input == UIKeyCommand.inputRightArrow })
        let pageDownCommand = try #require(commands.first { $0.input == UIKeyCommand.inputPageDown })
        let leftArrowCommand = try #require(commands.first { $0.input == UIKeyCommand.inputLeftArrow })
        let pageUpCommand = try #require(commands.first { $0.input == UIKeyCommand.inputPageUp })

        _ = controller.perform(leftArrowCommand.action, with: leftArrowCommand)
        #expect(controller.currentSnapshot.pageInChapter == lastPage - 1)
        #expect(reachedEndCount == 1)
        _ = controller.perform(rightArrowCommand.action, with: rightArrowCommand)
        #expect(controller.currentSnapshot.pageInChapter == lastPage)
        #expect(reachedEndCount == 1)

        _ = controller.perform(spaceCommand.action, with: spaceCommand)
        _ = controller.perform(rightArrowCommand.action, with: rightArrowCommand)
        _ = controller.perform(pageDownCommand.action, with: pageDownCommand)
        #expect(reachedEndCount == 4)

        _ = controller.perform(pageUpCommand.action, with: pageUpCommand)
        #expect(reachedEndCount == 4)
        controller.turnToNextPage()
        #expect(controller.currentSnapshot.pageInChapter == lastPage)

        // Scroll mode: chapter 0 bottom overscroll must NOT trigger end-of-book.
        chapterReadyEmissions.removeAll()
        controller.turnToPreviousChapter(landAtEnd: false)
        for _ in 0..<150 {
            if controller.currentSnapshot.chapterIndex == 0 && chapterReadyEmissions[0, default: 0] >= 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.currentSnapshot.chapterIndex == 0)

        chapterReadyEmissions.removeAll()
        controller.applyPreferences(BookReaderPreferences(layoutMode: .scroll))
        let webView = try #require(
            controller.view.subviews.last { ($0 as? WKWebView)?.isUserInteractionEnabled == true } as? WKWebView
        )
        let scrollView = webView.scrollView
        for _ in 0..<150 {
            if chapterReadyEmissions[0, default: 0] >= 1 && scrollView.contentSize.height > webView.bounds.height {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(scrollView.contentSize.height > webView.bounds.height)

        var target = CGPoint.zero
        let ch0MaxY = max(0, scrollView.contentSize.height - webView.bounds.height)
        scrollView.contentOffset = CGPoint(x: 0, y: ch0MaxY)
        controller.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset = CGPoint(x: 0, y: ch0MaxY + 60)
        controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &target)
        try await Task.sleep(for: .milliseconds(50))
        #expect(controller.currentSnapshot.chapterIndex == 0)
        #expect(reachedEndCount == 4)

        // Advance to final chapter in scroll mode and wait for ready layout.
        chapterReadyEmissions.removeAll()
        controller.turnToNextChapter()
        for _ in 0..<150 {
            if controller.currentSnapshot.chapterIndex == 1 && chapterReadyEmissions[1, default: 0] >= 1 {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.currentSnapshot.chapterIndex == 1)

        // Scroll mode on final chapter: dragging from top past bottom must NOT trigger.
        for _ in 0..<100 {
            if scrollView.contentSize.height > webView.bounds.height { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let ch1MaxY = max(0, scrollView.contentSize.height - webView.bounds.height)
        #expect(ch1MaxY > 0)

        scrollView.contentOffset = .zero
        controller.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset = CGPoint(x: 0, y: ch1MaxY + 60)
        controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &target)
        try await Task.sleep(for: .milliseconds(50))
        #expect(reachedEndCount == 4)

        // Dragging from bottom at exact threshold (+44pt) must NOT trigger.
        scrollView.contentOffset = CGPoint(x: 0, y: ch1MaxY)
        controller.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset = CGPoint(x: 0, y: ch1MaxY + 44)
        controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &target)
        try await Task.sleep(for: .milliseconds(50))
        #expect(reachedEndCount == 4)

        // Dragging from bottom past threshold (+50pt) DOES trigger onReachEndOfBook.
        scrollView.contentOffset = CGPoint(x: 0, y: ch1MaxY)
        controller.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset = CGPoint(x: 0, y: ch1MaxY + 50)
        controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &target)
        for _ in 0..<25 {
            if reachedEndCount == 5 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(reachedEndCount == 5)

        // Verify BookReaderView compiles with both legacy and bidirectional boundary parameters.
        _ = BookReaderView(
            volume: volume,
            archive: archive,
            editions: [edition],
            activeEditionKey: "epub",
            currentVolumeShortLabel: "Vol. 1",
            nextVolumeHint: sampleHint,
            previousVolumeHint: sampleHint,
            onAdvanceToNextVolume: {},
            onRetreatToPreviousVolume: {}
        )
        _ = BookReaderView(
            volume: volume,
            archive: archive,
            editions: [edition],
            activeEditionKey: "epub"
        )
    }

    @Test @MainActor func mangaControllerTriggersStartBoundaryAndLandAtEnd() async throws {
        struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (20, 30) }
        }

        let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        }.pngData()!

        let edition = Edition(id: "v2:raw", key: "raw", label: "Raw", pageCount: 3, isDefault: true, volumeID: "v2")
        let volume = Volume(id: "v2", sourceID: "s1", seriesID: "ser1", title: "Vol 2", editions: [edition])

        // landAtEnd initializes on final page.
        let landEndController = MangaReaderViewController(
            volume: volume,
            editions: [edition],
            initialEditionKey: "raw",
            initialPage: 0,
            landAtEnd: true,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .single),
            providerFactory: { _ in StubProvider(pageCount: 3, data: png) }
        )
        #expect(landEndController.currentSnapshot.currentPageIndex == 2)

        // Deferred provider with larger page count still snaps to provider's final page when landAtEnd == true.
        let deferredController = MangaReaderViewController(
            volume: volume,
            editions: [edition],
            initialEditionKey: "raw",
            initialPage: 0,
            landAtEnd: true,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .single),
            providerFactory: { _ in nil }
        )
        deferredController.updateConfiguration(
            editions: [edition],
            workDetail: nil,
            providerFactory: { _ in StubProvider(pageCount: 5, data: png) },
            editionMapper: nil,
            onProgressChange: nil
        )
        #expect(deferredController.currentSnapshot.currentPageIndex == 4)

        // applyReconciledPosition(..., landAtEnd: true) lands on the reconciled edition's final page.
        let altEdition = Edition(id: "v2:en", key: "en", label: "EN", pageCount: 6, isDefault: false, volumeID: "v2")
        deferredController.updateConfiguration(
            editions: [edition, altEdition],
            workDetail: nil,
            providerFactory: { ed in StubProvider(pageCount: ed.key == "en" ? 6 : 5, data: png) },
            editionMapper: nil,
            onProgressChange: nil
        )
        deferredController.applyReconciledPosition(editionKey: "en", pageIndex: 1, landAtEnd: true)
        #expect(deferredController.currentSnapshot.editionKey == "en")
        #expect(deferredController.currentSnapshot.currentPageIndex == 5)

        // Start boundary triggers on stepBackward and start overscroll when at slot 0.
        let controller = MangaReaderViewController(
            volume: volume,
            editions: [edition],
            initialEditionKey: "raw",
            initialPage: 0,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .single),
            providerFactory: { _ in StubProvider(pageCount: 3, data: png) }
        )
        var window: UIWindow? = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window?.rootViewController = controller
        window?.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer { window = nil }

        let collectionView = try #require(controller.view.subviews.first { $0 is UICollectionView } as? UICollectionView)
        var boundaryEvents: [(VolumeBoundaryDirection, VolumeBoundaryAnchor?, VolumeBoundaryInteraction)] = []
        controller.onReachVolumeBoundary = { direction, anchor, interaction in
            boundaryEvents.append((direction, anchor, interaction))
        }

        let tapAnchor = VolumeBoundaryAnchor(normalizedX: 0.9, normalizedY: 0.4)
        controller.stepBackward(animated: false, anchor: tapAnchor, interaction: .tap)
        #expect(boundaryEvents.count == 1)
        #expect(boundaryEvents[0].0 == .previous)
        #expect(boundaryEvents[0].1 == tapAnchor)
        #expect(boundaryEvents[0].2 == .tap)

        // Hardware keyboard step reports .keyboard with nil anchor.
        controller.stepBackward()
        #expect(boundaryEvents.count == 2)
        #expect(boundaryEvents[1].0 == .previous)
        #expect(boundaryEvents[1].1 == nil)
        #expect(boundaryEvents[1].2 == .keyboard)

        // RTL start is at maxOffsetX; pulling past maxOffsetX triggers .previous with .swipe.
        let maxX = max(0, collectionView.contentSize.width - collectionView.bounds.width)
        collectionView.contentOffset = CGPoint(x: maxX, y: 0)
        controller.scrollViewWillBeginDragging(collectionView)
        collectionView.contentOffset = CGPoint(x: maxX + 45, y: 0)
        var target = CGPoint.zero
        controller.scrollViewWillEndDragging(collectionView, withVelocity: .zero, targetContentOffset: &target)
        for _ in 0..<25 {
            if boundaryEvents.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(boundaryEvents.count == 3)
        #expect(boundaryEvents[2].0 == .previous)
        #expect(boundaryEvents[2].2 == .swipe)

        // Stepping forward to slot 1 and stepping backward returns to slot 0 without triggering .previous.
        controller.stepForward(animated: false)
        #expect(controller.currentSnapshot.currentPageIndex == 1)
        controller.stepBackward(animated: false)
        #expect(controller.currentSnapshot.currentPageIndex == 0)
        #expect(boundaryEvents.count == 3)

        // Vertical top overscroll triggers .previous with .swipe.
        controller.setLayoutMode(.vertical)
        controller.jumpToPage(0, animated: false)
        collectionView.layoutIfNeeded()
        collectionView.contentOffset = .zero
        controller.scrollViewWillBeginDragging(collectionView)
        collectionView.contentOffset = CGPoint(x: 0, y: -50)
        controller.scrollViewWillEndDragging(collectionView, withVelocity: .zero, targetContentOffset: &target)
        for _ in 0..<25 {
            if boundaryEvents.count >= 4 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(boundaryEvents.count == 4)
        #expect(boundaryEvents[3].0 == .previous)
        #expect(boundaryEvents[3].2 == .swipe)
    }

    @Test @MainActor func mangaControllerFiresFirstContentReadyAfterInitialSpreadDecodes() async throws {
        final class RecordingProvider: PageProvider, @unchecked Sendable {
            let pageCount: Int
            let data: Data
            private let lock = NSLock()
            private var _requestedPages: [Int] = []

            init(pageCount: Int, data: Data) {
                self.pageCount = pageCount
                self.data = data
            }

            var requestedPages: [Int] {
                lock.withLock { _requestedPages }
            }

            func pageData(at index: Int) async throws -> Data {
                lock.withLock { _requestedPages.append(index) }
                try await Task.sleep(for: .milliseconds(index == 1 ? 40 : 10))
                return data
            }

            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? {
                (20, 30)
            }
        }

        let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        }.pngData()!

        let provider = RecordingProvider(pageCount: 6, data: png)
        let edition = Edition(id: "v2:raw", key: "raw", label: "Raw", pageCount: 6, isDefault: true, volumeID: "v2")
        let volume = Volume(id: "v2", sourceID: "s1", seriesID: "ser1", title: "Vol 2", editions: [edition])

        let controller = MangaReaderViewController(
            volume: volume,
            editions: [edition],
            initialEditionKey: "raw",
            initialPage: 0,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .doubleSpread, regroupPagesDefault: false),
            providerFactory: { _ in provider }
        )

        var readyCount = 0
        controller.onFirstContentReady = {
            readyCount += 1
        }

        var window: UIWindow? = UIWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        window?.rootViewController = controller
        window?.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer { window = nil }

        // Must not fire synchronously before the initial spread's pages finish decoding.
        #expect(readyCount == 0)

        for _ in 0..<60 {
            if readyCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(readyCount == 1)
        // Page 1 is in the next spread, which the first does not wait for.
        for _ in 0..<60 where !provider.requestedPages.contains(1) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let requested = Set(provider.requestedPages)
        #expect(requested.contains(0))
        #expect(requested.contains(1))
        // RTL initial layout should NOT decode the final page (index 5) before scrolling to page 0.
        #expect(!requested.contains(5))
    }

    @Test @MainActor func mangaControllerHandlesFailedUnhookedInitialPageInactiveKeyboardAndVerticalSuppressedCells() async throws {
        struct FailingProvider: PageProvider, Sendable {
            let pageCount: Int
            func pageData(at index: Int) async throws -> Data {
                throw URLError(.notConnectedToInternet)
            }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { nil }
        }
        struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (400, 150) }
        }

        let edition = Edition(id: "v-fail:raw", key: "raw", label: "Raw", pageCount: 2, isDefault: true, volumeID: "v-fail")
        let volume = Volume(id: "v-fail", sourceID: "s1", seriesID: "ser1", title: "Fail Vol", editions: [edition])

        // 1. Unhooked initial-page failure (onInitialPageLoadFailure == nil) must still fire onFirstContentReady.
        let failingController = MangaReaderViewController(
            volume: volume,
            editions: [edition],
            initialEditionKey: "raw",
            initialPage: 0,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .single),
            providerFactory: { _ in FailingProvider(pageCount: 2) }
        )
        failingController.isActiveSession = false
        #expect(failingController.canBecomeFirstResponder == false)
        #expect(failingController.keyCommands == nil)

        var readyCount = 0
        failingController.onFirstContentReady = {
            readyCount += 1
        }

        var window: UIWindow? = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window?.rootViewController = failingController
        window?.makeKeyAndVisible()
        failingController.view.layoutIfNeeded()
        defer { window = nil }

        for _ in 0..<50 {
            if readyCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(readyCount == 1)

        // Activating restores keyboard responder capability.
        failingController.isActiveSession = true
        #expect(failingController.canBecomeFirstResponder == true)
        #expect(failingController.keyCommands != nil)

        // 2. Vertical mode with landAtEnd on a short 2-page volume reloads item 0 so it remains tappable.
        let png = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 150)).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 150))
        }.pngData()!
        let shortController = MangaReaderViewController(
            volume: volume,
            editions: [edition],
            initialEditionKey: "raw",
            initialPage: 0,
            landAtEnd: true,
            preferences: ReaderPreferences(readingDirection: .ltr, layoutMode: .vertical),
            providerFactory: { _ in StubProvider(pageCount: 2, data: png) }
        )
        window?.rootViewController = shortController
        shortController.view.layoutIfNeeded()
        let collectionView = try #require(shortController.view.subviews.first { $0 is UICollectionView } as? UICollectionView)
        collectionView.layoutIfNeeded()
        let firstCell = try #require(collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? MangaPageCell)
        #expect(firstCell.onSingleTapPoint != nil)
    }

    @Test @MainActor func bookControllerTriggersStartBoundaryOnChapterZeroAndTopOverscroll() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-sov-epub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epubURL = tempDir.appendingPathComponent("test.epub")
        let tallParagraphs = (1...40).map { "<p>Line \($0): Testing EPUB start boundary detection.</p>" }.joined()
        try Self.writeStoredZIP(
            to: epubURL,
            entries: [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles>
                    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
                  </rootfiles>
                </container>
                """.utf8)),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Test EPUB</dc:title>
                    <dc:identifier id="uid">urn:uuid:sov-test-1</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine>
                    <itemref idref="ch1"/>
                  </spine>
                </package>
                """.utf8)),
                ("OEBPS/ch1.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml">
                  <body><h1>Chapter 1</h1>\(tallParagraphs)</body>
                </html>
                """.utf8)),
            ]
        )

        let archive = try EPUBArchive(fileURL: epubURL)
        let edition = Edition(id: "book-2:epub", key: "epub", label: "EPUB", pageCount: 1, isDefault: true, mediaKind: .epub, volumeID: "book-2")
        let volume = Volume(id: "book-2", sourceID: "s1", seriesID: "ser1", title: "Book 2", volumeNumber: 2, mediaKind: .epub, editions: [edition])

        let controller = BookReaderViewController(
            volume: volume,
            archive: archive,
            editions: [edition],
            activeEditionKey: "epub",
            initialLocator: nil,
            preferences: BookReaderPreferences(layoutMode: .scroll)
        )

        var notices: [String] = []
        var emissions = 0
        var firstContentReadyCount = 0
        controller.onNotice = { notices.append($0) }
        controller.onStateChange = { _ in emissions += 1 }
        controller.onFirstContentReady = { firstContentReadyCount += 1 }

        var window: UIWindow? = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window?.rootViewController = controller
        window?.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer {
            controller.cleanup()
            window = nil
        }

        for _ in 0..<Self.looksForFirstChapter {
            if emissions >= 2 && firstContentReadyCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(emissions >= 2)
        #expect(firstContentReadyCount == 1)

        // Fallback notice when onReachVolumeBoundary == nil.
        controller.turnToPreviousChapter(landAtEnd: true)
        #expect(notices == ["Start of book"])

        // Callback captures direction, anchor, and interaction when set.
        var events: [(VolumeBoundaryDirection, VolumeBoundaryAnchor?, VolumeBoundaryInteraction)] = []
        controller.onReachVolumeBoundary = { direction, anchor, interaction in
            events.append((direction, anchor, interaction))
        }
        let anchor = VolumeBoundaryAnchor(normalizedX: 0.1, normalizedY: 0.55)
        controller.turnToPreviousPage(anchor: anchor, interaction: .tap)
        try #require(events.count == 1)
        #expect(events[0].0 == .previous)
        #expect(events[0].1 == anchor)
        #expect(events[0].2 == .tap)

        // Keyboard navigation reports .keyboard with nil anchor.
        let pageUp = try #require(controller.keyCommands?.first { $0.input == UIKeyCommand.inputPageUp })
        _ = controller.perform(pageUp.action, with: pageUp)
        try #require(events.count == 2)
        #expect(events[1].0 == .previous)
        #expect(events[1].1 == nil)
        #expect(events[1].2 == .keyboard)

        // Scroll-mode top overscroll triggers .previous with .swipe.
        let webView = try #require(
            controller.view.subviews.last { ($0 as? WKWebView)?.isUserInteractionEnabled == true } as? WKWebView
        )
        let scrollView = webView.scrollView
        scrollView.contentOffset = .zero
        controller.scrollViewWillBeginDragging(scrollView)
        scrollView.contentOffset = CGPoint(x: 0, y: -50)
        var target = CGPoint.zero
        controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &target)
        for _ in 0..<25 {
            if events.count >= 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(events.count == 3)
        #expect(events[2].0 == .previous)
        #expect(events[2].2 == .swipe)
    }

    @Test @MainActor func bannerOverlayPlacesPillNearTapAndSwipeAnchorsInHostingView() async throws {
        func findPillFrame(in hostingView: UIView) -> CGRect? {
            let rootBounds = hostingView.bounds
            var candidates: [CGRect] = []
            func walkLayer(_ layer: CALayer) {
                let frameInRoot = layer.convert(layer.bounds, to: hostingView.layer)
                if frameInRoot.width > 40,
                   frameInRoot.height > 20,
                   frameInRoot.height < 120,
                   frameInRoot.width < rootBounds.width - 1 {
                    candidates.append(frameInRoot)
                }
                for sublayer in layer.sublayers ?? [] {
                    walkLayer(sublayer)
                }
            }
            walkLayer(hostingView.layer)
            // Pick the widest pill-height layer (the rendered glass capsule / button container).
            return candidates.max(by: { $0.width < $1.width })
        }

        @MainActor
        func measurePillFrame(
            state: EndOfVolumeBannerState? = nil,
            anchor: VolumeBoundaryAnchor,
            viewport: CGSize
        ) async throws -> CGRect {
            let window = UIWindow(frame: CGRect(origin: .zero, size: viewport))
            let overlay = VolumeBoundaryBannerOverlay(
                state: state ?? .armedNextVolume(sampleHint, interaction: .tap),
                anchor: anchor,
                showHUD: false,
                topHUDHeight: 0,
                bottomHUDHeight: 0,
                bottomFloatMargin: 16,
                onConfirmTransition: {}
            )
            let hosting = UIHostingController(rootView: overlay)
            hosting.view.frame = window.bounds
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            defer { window.isHidden = true }

            let renderer = UIGraphicsImageRenderer(size: viewport)
            for _ in 0..<5 {
                hosting.view.setNeedsLayout()
                hosting.view.layoutIfNeeded()
                _ = renderer.image { _ in
                    hosting.view.drawHierarchy(in: hosting.view.bounds, afterScreenUpdates: true)
                }
                if let frame = findPillFrame(in: hosting.view) {
                    return frame
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("Could not find rendered EndOfVolumeBannerView layer frame in hosting view")
            return .zero
        }

        let iPadLandscape = CGSize(width: 1376, height: 1032)

        // Left-side tap near x=12% (165pt), y=65% (671pt): pill must stay compact and near the left side, not centered.
        let leftFrame = try await measurePillFrame(
            anchor: VolumeBoundaryAnchor(normalizedX: 0.12, normalizedY: 0.65),
            viewport: iPadLandscape
        )
        #expect(leftFrame.width < 500)
        #expect(leftFrame.midX < 350)
        #expect(leftFrame.maxY <= (iPadLandscape.height * 0.65) - VolumeBoundaryBannerLayout.defaultFingerClearance + 2)

        // Inner-left tap/swipe at x=28% (385pt), y=65%: pill centers right over the finger (~385pt).
        let innerLeftFrame = try await measurePillFrame(
            anchor: VolumeBoundaryAnchor(normalizedX: 0.28, normalizedY: 0.65),
            viewport: iPadLandscape
        )
        #expect(abs(innerLeftFrame.midX - (iPadLandscape.width * 0.28)) < 25)

        // Right-side tap near x=88% (1211pt), y=65%: pill must sit near the right edge, not centered.
        let rightFrame = try await measurePillFrame(
            anchor: VolumeBoundaryAnchor(normalizedX: 0.88, normalizedY: 0.65),
            viewport: iPadLandscape
        )
        #expect(rightFrame.width < 500)
        #expect(rightFrame.midX > iPadLandscape.width - 350)

        // Top-edge tap near y=6% (62pt): pill flips below the finger with generous clearance and stays inside top margin.
        let topEdgeFrame = try await measurePillFrame(
            anchor: VolumeBoundaryAnchor(normalizedX: 0.12, normalizedY: 0.06),
            viewport: iPadLandscape
        )
        #expect(topEdgeFrame.minY >= (iPadLandscape.height * 0.06) + 70)
        #expect(topEdgeFrame.midX < 350)

        // Bottom-edge tap near y=96% (991pt): pill sits above the finger with generous clearance and stays above bottom margin.
        let bottomEdgeFrame = try await measurePillFrame(
            anchor: VolumeBoundaryAnchor(normalizedX: 0.88, normalizedY: 0.96),
            viewport: iPadLandscape
        )
        #expect(bottomEdgeFrame.maxY <= (iPadLandscape.height * 0.96) - 70)
        #expect(bottomEdgeFrame.maxY <= iPadLandscape.height - 16)
        #expect(bottomEdgeFrame.midX > iPadLandscape.width - 350)

        // Narrow phone viewport still caps pill width cleanly inside horizontal margins,
        // even with a long unnumbered volume title.
        let narrowPhone = CGSize(width: 320, height: 640)
        let longTitleHint = NextVolumeHint(
            volumeID: "vol-2",
            currentShortLabel: "A Very Long Unnumbered Light Novel Volume Title Subtitle",
            nextShortLabel: "Vol. 2",
            nextVolumeTitle: "Volume 2"
        )
        let narrowFrame = try await measurePillFrame(
            state: .armedNextVolume(longTitleHint, interaction: .tap),
            anchor: VolumeBoundaryAnchor(normalizedX: 0.12, normalizedY: 0.65),
            viewport: narrowPhone
        )
        #expect(narrowFrame.minX >= 10)
        #expect(narrowFrame.maxX <= narrowPhone.width - 10)
    }

    @Test @MainActor func bookControllerPreservesTrackedSwipeAnchorWhenTouchesEndBeforeWillEndDragging() async throws {
        final class SimulatedPanGestureRecognizer: UIPanGestureRecognizer {
            var simulatedTouchCount = 0
            var simulatedLocationInWindow = CGPoint.zero

            override var numberOfTouches: Int { simulatedTouchCount }

            override func location(in view: UIView?) -> CGPoint {
                simulatedLocationInWindow
            }
        }

        final class SimulatedScrollView: UIScrollView {
            let simulatedPan = SimulatedPanGestureRecognizer()
            override var panGestureRecognizer: UIPanGestureRecognizer { simulatedPan }
        }

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "taiyaku-eov-swipe-anchor-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let epubURL = tmpDir.appendingPathComponent("book.epub")
        let containerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        let opfXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Swipe Anchor Book</dc:title>
          </metadata>
          <manifest>
            <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="c1"/>
          </spine>
        </package>
        """
        let ch1 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Ch 1</title></head><body><p>Hello world.</p></body></html>
        """
        try Self.writeStoredZIP(to: epubURL, entries: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data(containerXML.utf8)),
            ("OEBPS/content.opf", Data(opfXML.utf8)),
            ("OEBPS/ch1.xhtml", Data(ch1.utf8)),
        ])

        let archive = try EPUBArchive(fileURL: epubURL)
        let edition = Edition(id: "b1:epub", key: "epub", label: "EPUB", pageCount: 1, isDefault: true, mediaKind: .epub, volumeID: "b1")
        let volume = Volume(id: "b1", sourceID: "s1", seriesID: "ser1", title: "Book 1", volumeNumber: 1, mediaKind: .epub, editions: [edition])

        let controller = BookReaderViewController(
            volume: volume,
            archive: archive,
            editions: [edition],
            activeEditionKey: "epub",
            initialLocator: nil,
            preferences: BookReaderPreferences(layoutMode: .scroll)
        )

        var firstContentReadyCount = 0
        controller.onFirstContentReady = { firstContentReadyCount += 1 }

        var window: UIWindow? = UIWindow(frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
        window?.rootViewController = controller
        window?.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer {
            controller.cleanup()
            window = nil
        }

        for _ in 0..<Self.looksForFirstChapter {
            if firstContentReadyCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(firstContentReadyCount >= 1)

        var events: [(VolumeBoundaryDirection, VolumeBoundaryAnchor?, VolumeBoundaryInteraction)] = []
        controller.onReachVolumeBoundary = { direction, anchor, interaction in
            events.append((direction, anchor, interaction))
        }

        let scrollView = SimulatedScrollView(frame: controller.view.bounds)
        scrollView.contentSize = CGSize(width: 1000, height: 1600)
        scrollView.contentOffset = .zero
        scrollView.simulatedPan.simulatedTouchCount = 1
        scrollView.simulatedPan.simulatedLocationInWindow = CGPoint(x: 820, y: 560)
        controller.scrollViewWillBeginDragging(scrollView)

        // Finger lifts right before scrollViewWillEndDragging: numberOfTouches drops to 0 and pan location resets to .zero.
        scrollView.simulatedPan.simulatedTouchCount = 0
        scrollView.simulatedPan.simulatedLocationInWindow = .zero
        scrollView.contentOffset = CGPoint(x: 0, y: -50)
        var target = CGPoint.zero
        controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &target)

        for _ in 0..<25 {
            if !events.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(events.count == 1)
        #expect(events[0].0 == .previous)
        #expect(events[0].2 == .swipe)
        let anchor = try #require(events[0].1)
        #expect(abs(anchor.normalizedX - 0.82) < 0.01)
        #expect(abs(anchor.normalizedY - 0.70) < 0.01)
    }
    #endif

    static func writeStoredZIP(to url: URL, entries: [(String, Data)]) throws {
        var archiveData = Data()
        var centralDirectory = Data()

        func appendLE16(_ value: UInt16, to data: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        func appendLE32(_ value: UInt32, to data: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        for (name, payload) in entries {
            let nameData = Data(name.utf8)
            let crc = ieeeCRC32(payload)
            let size = UInt32(payload.count)
            let nameLen = UInt16(nameData.count)
            let localOffset = UInt32(archiveData.count)

            appendLE32(0x04034b50, to: &archiveData)
            appendLE16(20, to: &archiveData)
            appendLE16(0, to: &archiveData)
            appendLE16(0, to: &archiveData)
            appendLE16(0, to: &archiveData)
            appendLE16(0, to: &archiveData)
            appendLE32(crc, to: &archiveData)
            appendLE32(size, to: &archiveData)
            appendLE32(size, to: &archiveData)
            appendLE16(nameLen, to: &archiveData)
            appendLE16(0, to: &archiveData)
            archiveData.append(nameData)
            archiveData.append(payload)

            appendLE32(0x02014b50, to: &centralDirectory)
            appendLE16(20, to: &centralDirectory)
            appendLE16(20, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE32(crc, to: &centralDirectory)
            appendLE32(size, to: &centralDirectory)
            appendLE32(size, to: &centralDirectory)
            appendLE16(nameLen, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE16(0, to: &centralDirectory)
            appendLE32(0, to: &centralDirectory)
            appendLE32(localOffset, to: &centralDirectory)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archiveData.count)
        let cdSize = UInt32(centralDirectory.count)
        let entryCount = UInt16(entries.count)
        archiveData.append(centralDirectory)

        appendLE32(0x06054b50, to: &archiveData)
        appendLE16(0, to: &archiveData)
        appendLE16(0, to: &archiveData)
        appendLE16(entryCount, to: &archiveData)
        appendLE16(entryCount, to: &archiveData)
        appendLE32(cdSize, to: &archiveData)
        appendLE32(cdOffset, to: &archiveData)
        appendLE16(0, to: &archiveData)

        try archiveData.write(to: url)
    }

    private static func ieeeCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -Int32(crc & 1))
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask)
            }
        }
        return ~crc
    }
}
