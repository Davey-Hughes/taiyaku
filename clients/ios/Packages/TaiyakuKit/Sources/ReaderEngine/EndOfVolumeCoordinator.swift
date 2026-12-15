import CoreModels
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// Direction of a volume-boundary transition attempt.
public enum VolumeBoundaryDirection: Sendable, Equatable {
    case previous
    case next
}

/// Input gesture that triggered a volume-boundary attempt.
public enum VolumeBoundaryInteraction: Sendable, Equatable {
    case tap
    case swipe
    case keyboard

    public var repeatActionLabel: String {
        switch self {
        case .tap:
            return "Tap again"
        case .swipe:
            return "Swipe again"
        case .keyboard:
            return "Press again"
        }
    }
}

/// Normalized viewport point (`0...1` along each axis) where a boundary tap or drag occurred.
public struct VolumeBoundaryAnchor: Sendable, Equatable {
    public let normalizedX: Double
    public let normalizedY: Double

    public init(normalizedX: Double, normalizedY: Double) {
        self.normalizedX = normalizedX.isFinite ? min(max(normalizedX, 0.0), 1.0) : 0.5
        self.normalizedY = normalizedY.isFinite ? min(max(normalizedY, 0.0), 1.0) : 0.85
    }
}

/// Pure-Swift center-point calculator positioning the boundary notification pill directly over
/// (or below, near the top edge) where the tap or drag occurred while clamping clear of screen
/// edges and open HUD bars.
public enum VolumeBoundaryBannerLayout: Sendable {
    /// Minimum open-air vertical clearance between the tap/drag point and the nearest pill edge.
    public static let defaultFingerClearance: Double = 72.0

    public static func centerPoint(
        containerWidth: Double,
        containerHeight: Double,
        pillWidth: Double,
        pillHeight: Double,
        anchor: VolumeBoundaryAnchor?,
        horizontalMargin: Double,
        leadingInset: Double = 0.0,
        trailingInset: Double = 0.0,
        topSafeClearance: Double,
        bottomSafeClearance: Double,
        fingerClearance: Double = defaultFingerClearance
    ) -> (x: Double, y: Double) {
        let safeW = containerWidth.isFinite ? max(1.0, containerWidth) : 1.0
        let safeH = containerHeight.isFinite ? max(1.0, containerHeight) : 1.0
        let safePillW = pillWidth.isFinite ? max(0.0, pillWidth) : 0.0
        let safePillH = pillHeight.isFinite ? max(0.0, pillHeight) : 0.0
        let safeMargin = horizontalMargin.isFinite ? max(0.0, horizontalMargin) : 0.0
        let safeLeading = leadingInset.isFinite ? max(0.0, leadingInset) : 0.0
        let safeTrailing = trailingInset.isFinite ? max(0.0, trailingInset) : 0.0
        let safeTop = topSafeClearance.isFinite ? max(0.0, topSafeClearance) : 0.0
        let safeBottom = bottomSafeClearance.isFinite ? max(0.0, bottomSafeClearance) : 0.0
        let safeClearance = fingerClearance.isFinite ? max(0.0, fingerClearance) : defaultFingerClearance

        let usableCenterX = safeLeading + max(0.0, safeW - safeLeading - safeTrailing) / 2.0
        let minCenterY = safeTop + safePillH / 2.0
        let maxCenterY = max(minCenterY, safeH - safeBottom - safePillH / 2.0)

        guard let anchor else {
            return (x: usableCenterX, y: maxCenterY)
        }

        let tapX = anchor.normalizedX * safeW
        let tapY = anchor.normalizedY * safeH

        let minCenterX = safeLeading + safeMargin + safePillW / 2.0
        let maxCenterX = safeW - safeTrailing - safeMargin - safePillW / 2.0
        let resolvedX: Double
        if minCenterX >= maxCenterX {
            resolvedX = usableCenterX
        } else {
            resolvedX = min(max(tapX, minCenterX), maxCenterX)
        }

        let verticalDistance = (safePillH / 2.0) + safeClearance
        let clampedAboveY = min(max(tapY - verticalDistance, minCenterY), maxCenterY)
        let clampedBelowY = min(max(tapY + verticalDistance, minCenterY), maxCenterY)
        let aboveGap = tapY - clampedAboveY
        let belowGap = clampedBelowY - tapY

        let resolvedY: Double
        if aboveGap >= verticalDistance - 0.5 {
            resolvedY = clampedAboveY
        } else if belowGap >= verticalDistance - 0.5 {
            resolvedY = clampedBelowY
        } else {
            resolvedY = abs(clampedAboveY - tapY) >= abs(clampedBelowY - tapY)
                ? clampedAboveY
                : clampedBelowY
        }
        return (x: resolvedX, y: resolvedY)
    }
}

/// Visual state for the floating volume-boundary notification pill.
public enum EndOfVolumeBannerState: Sendable, Equatable {
    case hidden
    case armedNextVolume(NextVolumeHint, interaction: VolumeBoundaryInteraction)
    case armedPreviousVolume(NextVolumeHint, interaction: VolumeBoundaryInteraction)
    case endOfSeries(currentShortLabel: String)
    case startOfSeries(currentShortLabel: String)

    public var isInteractive: Bool {
        switch self {
        case .armedNextVolume, .armedPreviousVolume:
            return true
        case .hidden, .endOfSeries, .startOfSeries:
            return false
        }
    }

    public var boundaryDirection: VolumeBoundaryDirection? {
        switch self {
        case .armedNextVolume, .endOfSeries:
            return .next
        case .armedPreviousVolume, .startOfSeries:
            return .previous
        case .hidden:
            return nil
        }
    }

    public var bannerMessage: String? {
        switch self {
        case .hidden:
            return nil
        case let .armedNextVolume(hint, interaction):
            return "End of \(hint.currentShortLabel) · \(interaction.repeatActionLabel) for \(hint.nextShortLabel)"
        case let .armedPreviousVolume(hint, interaction):
            return "Start of \(hint.currentShortLabel) · \(interaction.repeatActionLabel) for \(hint.nextShortLabel)"
        case let .endOfSeries(currentShortLabel):
            let trimmed = currentShortLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "End of series" : "End of \(trimmed) · End of series"
        case let .startOfSeries(currentShortLabel):
            let trimmed = currentShortLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Start of series" : "Start of \(trimmed) · Start of series"
        }
    }
}

/// Transition outcome produced by `EndOfVolumeStateMachine`.
public enum EndOfVolumeAction: Sendable, Equatable {
    case armed(NextVolumeHint)
    case confirmed(NextVolumeHint)
    case showEndOfSeries
    case showStartOfSeries
    case ignored
}

/// Pure-Swift two-step volume-boundary state machine with re-trigger bounce protection.
public struct EndOfVolumeStateMachine: Sendable, Equatable {
    public static let defaultArmDuration: TimeInterval = 5.0
    public static let defaultEndOfSeriesDuration: TimeInterval = 2.5
    public static let defaultRetriggerGuardInterval: TimeInterval = 0.25

    public private(set) var bannerState: EndOfVolumeBannerState = .hidden
    public let retriggerGuardInterval: TimeInterval

    private var armedAt: Date?

    public init(retriggerGuardInterval: TimeInterval = EndOfVolumeStateMachine.defaultRetriggerGuardInterval) {
        self.retriggerGuardInterval = retriggerGuardInterval.isFinite
            ? max(0.0, retriggerGuardInterval)
            : EndOfVolumeStateMachine.defaultRetriggerGuardInterval
    }

    /// Processes a forward navigation attempt past the end of the current volume.
    public mutating func handleAdvancePastEnd(
        nextVolume: NextVolumeHint?,
        currentShortLabel: String,
        interaction: VolumeBoundaryInteraction = .tap,
        now: Date = Date()
    ) -> EndOfVolumeAction {
        handleBoundaryAttempt(
            direction: .next,
            targetVolume: nextVolume,
            currentShortLabel: currentShortLabel,
            interaction: interaction,
            now: now
        )
    }

    /// Processes a forward or backward navigation attempt past a volume boundary.
    public mutating func handleBoundaryAttempt(
        direction: VolumeBoundaryDirection,
        targetVolume: NextVolumeHint?,
        currentShortLabel: String,
        interaction: VolumeBoundaryInteraction = .tap,
        now: Date = Date()
    ) -> EndOfVolumeAction {
        guard let targetVolume else {
            armedAt = nil
            switch direction {
            case .next:
                bannerState = .endOfSeries(currentShortLabel: currentShortLabel)
                return .showEndOfSeries
            case .previous:
                bannerState = .startOfSeries(currentShortLabel: currentShortLabel)
                return .showStartOfSeries
            }
        }

        switch (direction, bannerState) {
        case (.next, .armedNextVolume(let armed, _)),
             (.previous, .armedPreviousVolume(let armed, _)):
            if let armedAt, now.timeIntervalSince(armedAt) < retriggerGuardInterval {
                return .ignored
            }
            bannerState = .hidden
            self.armedAt = nil
            return .confirmed(armed)

        case (.next, _):
            bannerState = .armedNextVolume(targetVolume, interaction: interaction)
            armedAt = now
            return .armed(targetVolume)

        case (.previous, _):
            bannerState = .armedPreviousVolume(targetVolume, interaction: interaction)
            armedAt = now
            return .armed(targetVolume)
        }
    }

    /// Confirms an already-armed volume transition directly, bypassing the bounce guard.
    public mutating func confirmArmedTransition() -> (direction: VolumeBoundaryDirection, hint: NextVolumeHint)? {
        let result: (VolumeBoundaryDirection, NextVolumeHint)
        switch bannerState {
        case let .armedNextVolume(armed, _):
            result = (.next, armed)
        case let .armedPreviousVolume(armed, _):
            result = (.previous, armed)
        case .hidden, .endOfSeries, .startOfSeries:
            return nil
        }
        bannerState = .hidden
        armedAt = nil
        return result
    }

    /// Confirms an already-armed next-volume transition directly, bypassing the bounce guard.
    public mutating func confirmArmedVolume() -> NextVolumeHint? {
        confirmArmedTransition()?.hint
    }

    /// Clears any armed or series-boundary banner state.
    public mutating func disarm() {
        bannerState = .hidden
        armedAt = nil
    }
}

/// Main-actor observable coordinator managing volume-boundary arming, anchor placement, auto-disarm timers, and haptics.
@MainActor
@Observable
public final class EndOfVolumeCoordinator: Sendable {
    public private(set) var bannerState: EndOfVolumeBannerState = .hidden
    public private(set) var displayAnchor: VolumeBoundaryAnchor?

    public var isVisible: Bool {
        bannerState != .hidden
    }

    private var stateMachine: EndOfVolumeStateMachine
    private let armDuration: TimeInterval
    private let endOfSeriesDuration: TimeInterval
    private var dismissTask: Task<Void, Never>?
    private var timerGeneration: UInt64 = 0

    public init(
        armDuration: TimeInterval = EndOfVolumeStateMachine.defaultArmDuration,
        endOfSeriesDuration: TimeInterval = EndOfVolumeStateMachine.defaultEndOfSeriesDuration,
        retriggerGuardInterval: TimeInterval = EndOfVolumeStateMachine.defaultRetriggerGuardInterval
    ) {
        self.armDuration = armDuration.isFinite
            ? max(0.0, armDuration)
            : EndOfVolumeStateMachine.defaultArmDuration
        self.endOfSeriesDuration = endOfSeriesDuration.isFinite
            ? max(0.0, endOfSeriesDuration)
            : EndOfVolumeStateMachine.defaultEndOfSeriesDuration
        self.stateMachine = EndOfVolumeStateMachine(retriggerGuardInterval: retriggerGuardInterval)
    }

    /// Advances the two-step state machine at the end of a volume and invokes `onConfirm` on confirmation.
    public func handleAdvancePastEnd(
        nextVolume: NextVolumeHint?,
        currentShortLabel: String,
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap,
        onConfirm: @MainActor (NextVolumeHint) -> Void
    ) {
        handleBoundaryAttempt(
            direction: .next,
            targetVolume: nextVolume,
            currentShortLabel: currentShortLabel,
            anchor: anchor,
            interaction: interaction
        ) { _, hint in
            onConfirm(hint)
        }
    }

    /// Advances the bidirectional two-step state machine and invokes `onConfirm` on confirmation.
    public func handleBoundaryAttempt(
        direction: VolumeBoundaryDirection,
        targetVolume: NextVolumeHint?,
        currentShortLabel: String,
        anchor: VolumeBoundaryAnchor? = nil,
        interaction: VolumeBoundaryInteraction = .tap,
        onConfirm: @MainActor (VolumeBoundaryDirection, NextVolumeHint) -> Void
    ) {
        let action = stateMachine.handleBoundaryAttempt(
            direction: direction,
            targetVolume: targetVolume,
            currentShortLabel: currentShortLabel,
            interaction: interaction,
            now: Date()
        )
        bannerState = stateMachine.bannerState

        switch action {
        case .armed:
            displayAnchor = anchor
            scheduleAutoDisarm(after: armDuration)
            fireImpactHaptic(light: true)

        case let .confirmed(hint):
            cancelTimer()
            fireImpactHaptic(light: false)
            onConfirm(direction, hint)

        case .showEndOfSeries, .showStartOfSeries:
            displayAnchor = anchor
            scheduleAutoDisarm(after: endOfSeriesDuration)

        case .ignored:
            break
        }
    }

    /// Immediately confirms an armed banner tap and invokes `onConfirm` with its direction and hint.
    public func confirmArmedTransition(
        onConfirm: @MainActor (VolumeBoundaryDirection, NextVolumeHint) -> Void
    ) {
        guard let confirmed = stateMachine.confirmArmedTransition() else {
            return
        }
        bannerState = stateMachine.bannerState
        cancelTimer()
        fireImpactHaptic(light: false)
        onConfirm(confirmed.direction, confirmed.hint)
    }

    /// Immediately confirms an armed next-volume banner tap and invokes `onConfirm`.
    public func confirmArmedPill(onConfirm: @MainActor (NextVolumeHint) -> Void) {
        confirmArmedTransition { _, hint in
            onConfirm(hint)
        }
    }

    /// Disarms any active banner and cancels pending auto-dismiss timers.
    public func disarm() {
        cancelTimer()
        stateMachine.disarm()
        bannerState = stateMachine.bannerState
    }

    private func cancelTimer() {
        dismissTask?.cancel()
        dismissTask = nil
        timerGeneration &+= 1
    }

    private func scheduleAutoDisarm(after duration: TimeInterval) {
        cancelTimer()
        let expectedGeneration = timerGeneration
        let nanoseconds = UInt64(max(0.0, duration) * 1_000_000_000)

        dismissTask = Task { @MainActor [weak self] in
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard let self,
                  !Task.isCancelled,
                  self.timerGeneration == expectedGeneration
            else {
                return
            }
            self.disarm()
        }
    }

    private func fireImpactHaptic(light: Bool) {
        #if canImport(UIKit)
        let generator = UIImpactFeedbackGenerator(style: light ? .light : .medium)
        generator.impactOccurred()
        #endif
    }
}
