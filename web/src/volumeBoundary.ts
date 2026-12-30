import type { AdjacentVolumeHint } from './nextVolume'

export const ARM_DURATION_MS = 5000
export const SERIES_EDGE_DURATION_MS = 2500
/** A second attempt this soon after arming is a bounce, not a confirmation. */
export const RETRIGGER_GUARD_MS = 250
export const LOADING_PILL_DELAY_MS = 350
/** Open air kept between the pointer and the nearest pill edge. */
export const FINGER_CLEARANCE_PX = 72
export const HORIZONTAL_MARGIN_PX = 16
export const VERTICAL_OVERSCROLL_PX = 44
export const VERTICAL_EDGE_TOLERANCE_PX = 24
/** A wheel pause this long ends one gesture, so the next event starts another. */
export const WHEEL_GESTURE_IDLE_MS = 250
export const WHEEL_OVERSCROLL_PX = 80

export type VolumeBoundaryDirection = 'previous' | 'next'
export type VolumeBoundaryInteraction =
  | 'tap'
  | 'click'
  | 'swipe'
  | 'scroll'
  | 'keyboard'

/** Where the attempt happened, as a fraction of the reader's box on each axis. */
export interface VolumeBoundaryAnchor {
  readonly normalizedX: number
  readonly normalizedY: number
}

export type VolumeBoundaryBannerState =
  | { readonly kind: 'hidden' }
  | {
      readonly kind: 'armed-next'
      readonly hint: AdjacentVolumeHint
      readonly interaction: VolumeBoundaryInteraction
    }
  | {
      readonly kind: 'armed-previous'
      readonly hint: AdjacentVolumeHint
      readonly interaction: VolumeBoundaryInteraction
    }
  | {
      readonly kind: 'end-of-series'
      readonly currentShortLabel: string
      /** Whether this is the series' own edge, and not only the work's. */
      readonly inSeries: boolean
    }
  | {
      readonly kind: 'start-of-series'
      readonly currentShortLabel: string
      readonly inSeries: boolean
    }

export type VolumeBoundaryAction =
  | {
      readonly kind: 'armed'
      readonly direction: VolumeBoundaryDirection
      readonly hint: AdjacentVolumeHint
    }
  | {
      readonly kind: 'confirmed'
      readonly direction: VolumeBoundaryDirection
      readonly hint: AdjacentVolumeHint
    }
  | {
      readonly kind: 'show-series-edge'
      readonly direction: VolumeBoundaryDirection
    }
  | { readonly kind: 'ignored' }

/** `armedAt` is set exactly while the state is armed. */
export interface VolumeBoundaryMachine {
  readonly state: VolumeBoundaryBannerState
  readonly armedAt?: number
}

export function initialBoundaryMachine(): VolumeBoundaryMachine {
  return { state: { kind: 'hidden' } }
}

export function disarmBoundary(): VolumeBoundaryMachine {
  return initialBoundaryMachine()
}

/** Non-finite axes fall back to the centre bottom, where an unanchored pill sits. */
export function clampAnchor(
  normalizedX: number,
  normalizedY: number,
): VolumeBoundaryAnchor {
  return {
    normalizedX: Number.isFinite(normalizedX)
      ? Math.min(Math.max(normalizedX, 0), 1)
      : 0.5,
    normalizedY: Number.isFinite(normalizedY)
      ? Math.min(Math.max(normalizedY, 0), 1)
      : 0.85,
  }
}

export function repeatActionLabel(
  interaction: VolumeBoundaryInteraction,
): string {
  switch (interaction) {
    case 'tap':
      return 'Tap again'
    case 'click':
      return 'Click again'
    case 'swipe':
      return 'Swipe again'
    case 'scroll':
      return 'Scroll again'
    case 'keyboard':
      return 'Press again'
  }
}

/** The pill's text; the chevrons are the banner component's to draw. */
export function bannerMessage(
  state: VolumeBoundaryBannerState,
): string | undefined {
  switch (state.kind) {
    case 'hidden':
      return undefined
    case 'armed-next':
      return `End of ${state.hint.currentShortLabel} · ${repeatActionLabel(state.interaction)} for ${state.hint.targetShortLabel}`
    case 'armed-previous':
      return `Start of ${state.hint.currentShortLabel} · ${repeatActionLabel(state.interaction)} for ${state.hint.targetShortLabel}`
    case 'end-of-series':
      return edgeMessage('End', state.currentShortLabel, state.inSeries)
    case 'start-of-series':
      return edgeMessage('Start', state.currentShortLabel, state.inSeries)
  }
}

function edgeMessage(
  word: 'End' | 'Start',
  currentShortLabel: string,
  inSeries: boolean,
): string {
  const label = currentShortLabel.trim()
  // A work outside any series has no series to reach the edge of, and one at
  // the edge of its run can have the rest of the series beyond it.
  if (!inSeries) return label ? `${word} of ${label}` : `${word} of volume`
  return label ? `${word} of ${label} · ${word} of series` : `${word} of series`
}

function armedDirection(
  state: VolumeBoundaryBannerState,
): VolumeBoundaryDirection | undefined {
  if (state.kind === 'armed-next') return 'next'
  if (state.kind === 'armed-previous') return 'previous'
  return undefined
}

/**
 * One boundary attempt: the first arms, a repeat in the same direction after
 * the guard confirms, and an attempt with no target shows the series edge.
 */
export function attemptBoundary(
  machine: VolumeBoundaryMachine,
  input: {
    direction: VolumeBoundaryDirection
    target?: AdjacentVolumeHint
    currentShortLabel: string
    inSeries: boolean
    interaction: VolumeBoundaryInteraction
    now: number
  },
  guardMs: number = RETRIGGER_GUARD_MS,
): { machine: VolumeBoundaryMachine; action: VolumeBoundaryAction } {
  const { direction, target, currentShortLabel, inSeries, interaction, now } =
    input
  if (target === undefined) {
    return {
      machine: {
        state: {
          kind: direction === 'next' ? 'end-of-series' : 'start-of-series',
          currentShortLabel,
          inSeries,
        },
      },
      action: { kind: 'show-series-edge', direction },
    }
  }

  const state = machine.state
  if (
    (state.kind === 'armed-next' || state.kind === 'armed-previous') &&
    armedDirection(state) === direction
  ) {
    const guard = Number.isFinite(guardMs)
      ? Math.max(0, guardMs)
      : RETRIGGER_GUARD_MS
    if (machine.armedAt !== undefined && now - machine.armedAt < guard) {
      return { machine, action: { kind: 'ignored' } }
    }
    return {
      machine: initialBoundaryMachine(),
      action: { kind: 'confirmed', direction, hint: state.hint },
    }
  }

  return {
    machine: {
      state: {
        kind: direction === 'next' ? 'armed-next' : 'armed-previous',
        hint: target,
        interaction,
      },
      armedAt: now,
    },
    action: { kind: 'armed', direction, hint: target },
  }
}

/** Activating the pill itself is deliberate, so it skips the bounce guard. */
export function confirmArmedBoundary(machine: VolumeBoundaryMachine): {
  machine: VolumeBoundaryMachine
  confirmed?: {
    direction: VolumeBoundaryDirection
    hint: AdjacentVolumeHint
    interaction: VolumeBoundaryInteraction
  }
} {
  const state = machine.state
  if (state.kind !== 'armed-next' && state.kind !== 'armed-previous') {
    return { machine }
  }
  return {
    machine: initialBoundaryMachine(),
    confirmed: {
      direction: state.kind === 'armed-next' ? 'next' : 'previous',
      hint: state.hint,
      interaction: state.interaction,
    },
  }
}

export interface BannerLayoutInput {
  containerWidth: number
  containerHeight: number
  pillWidth: number
  pillHeight: number
  anchor?: VolumeBoundaryAnchor
  horizontalMargin?: number
  topSafeClearance: number
  bottomSafeClearance: number
  fingerClearance?: number
}

function nonNegative(value: number, fallback: number): number {
  return Number.isFinite(value) ? Math.max(0, value) : fallback
}

/**
 * The pill's centre: above the pointer by the finger clearance when that
 * fits, below it when that fits instead, otherwise on whichever clamped side
 * stays further from the pointer. Matches the iOS reader's layout.
 */
export function bannerCenterPoint(input: BannerLayoutInput): {
  x: number
  y: number
} {
  const width = Number.isFinite(input.containerWidth)
    ? Math.max(1, input.containerWidth)
    : 1
  const height = Number.isFinite(input.containerHeight)
    ? Math.max(1, input.containerHeight)
    : 1
  const pillWidth = nonNegative(input.pillWidth, 0)
  const pillHeight = nonNegative(input.pillHeight, 0)
  const margin = nonNegative(input.horizontalMargin ?? HORIZONTAL_MARGIN_PX, 0)
  const top = nonNegative(input.topSafeClearance, 0)
  const bottom = nonNegative(input.bottomSafeClearance, 0)
  const clearance = nonNegative(
    input.fingerClearance ?? FINGER_CLEARANCE_PX,
    FINGER_CLEARANCE_PX,
  )

  const centerX = width / 2
  const minCenterY = top + pillHeight / 2
  const maxCenterY = Math.max(minCenterY, height - bottom - pillHeight / 2)

  if (input.anchor === undefined) return { x: centerX, y: maxCenterY }

  const anchor = clampAnchor(input.anchor.normalizedX, input.anchor.normalizedY)
  const tapX = anchor.normalizedX * width
  const tapY = anchor.normalizedY * height

  const minCenterX = margin + pillWidth / 2
  const maxCenterX = width - margin - pillWidth / 2
  const x =
    minCenterX >= maxCenterX
      ? centerX
      : Math.min(Math.max(tapX, minCenterX), maxCenterX)

  const distance = pillHeight / 2 + clearance
  const clampY = (y: number) => Math.min(Math.max(y, minCenterY), maxCenterY)
  const aboveY = clampY(tapY - distance)
  const belowY = clampY(tapY + distance)
  // Half a pixel of slack keeps rounding from flipping a pill that fits.
  let y: number
  if (tapY - aboveY >= distance - 0.5) y = aboveY
  else if (belowY - tapY >= distance - 0.5) y = belowY
  else y = Math.abs(aboveY - tapY) >= Math.abs(belowY - tapY) ? aboveY : belowY
  return { x, y }
}

export interface ScrollEdgeState {
  readonly atStart: boolean
  readonly atEnd: boolean
}

export interface ScrollBoundaryTracker {
  onDragStart(edge: ScrollEdgeState, coord: number): void
  onDragEnd(
    edge: ScrollEdgeState,
    coord: number,
    sign?: 1 | -1,
  ): VolumeBoundaryDirection | undefined
  onDragCancel(): void
  onWheel(
    edge: ScrollEdgeState,
    signedDelta: number,
    now: number,
    enabled?: boolean,
  ): VolumeBoundaryDirection | undefined
  reset(): void
}

interface DragSession {
  readonly edge: ScrollEdgeState
  readonly coord: number
}

interface WheelSession {
  readonly edge: ScrollEdgeState
  lastAt: number
  total: number
  consumed: boolean
}

/**
 * Turns pulls and wheel overscroll at a scroll container's edges into
 * boundary attempts. Both require the gesture to have begun at the edge it
 * pulls past, so scrolling into an edge never counts as pulling past it.
 */
export function createScrollBoundaryTracker(): ScrollBoundaryTracker {
  let drag: DragSession | undefined
  let wheel: WheelSession | undefined

  return {
    onDragStart(edge, coord) {
      drag = Number.isFinite(coord) ? { edge, coord } : undefined
    },

    onDragEnd(edge, coord, sign = 1) {
      const started = drag
      drag = undefined
      if (started === undefined || !Number.isFinite(coord)) return undefined
      // Positive pull moves the finger toward the start of the axis, which
      // drags content past its end; `sign` flips it for reversed axes.
      const pull = (started.coord - coord) * sign
      if (started.edge.atEnd && edge.atEnd && pull >= VERTICAL_OVERSCROLL_PX) {
        return 'next'
      }
      if (
        started.edge.atStart &&
        edge.atStart &&
        -pull >= VERTICAL_OVERSCROLL_PX
      ) {
        return 'previous'
      }
      return undefined
    },

    onDragCancel() {
      drag = undefined
    },

    onWheel(edge, signedDelta, now, enabled = true) {
      if (!Number.isFinite(signedDelta) || !Number.isFinite(now)) {
        return undefined
      }
      // The edge is read from the gesture's first event only: a fling that
      // arrives at the end mid-gesture must not arm on arrival.
      if (wheel === undefined || now - wheel.lastAt >= WHEEL_GESTURE_IDLE_MS) {
        wheel = { edge, lastAt: now, total: 0, consumed: false }
      }
      wheel.lastAt = now
      // A covered gesture still owns its momentum until the next idle gap.
      if (!enabled) wheel.consumed = true
      // One gesture fires at most once, so a single fling cannot arm and confirm.
      // Off-axis ticks only maintain timing, even after returning to the edge.
      if (wheel.consumed || signedDelta === 0) return undefined
      wheel.total += signedDelta
      if (
        wheel.edge.atEnd &&
        edge.atEnd &&
        wheel.total >= WHEEL_OVERSCROLL_PX
      ) {
        wheel.consumed = true
        return 'next'
      }
      if (
        wheel.edge.atStart &&
        edge.atStart &&
        wheel.total <= -WHEEL_OVERSCROLL_PX
      ) {
        wheel.consumed = true
        return 'previous'
      }
      return undefined
    },

    reset() {
      drag = undefined
      wheel = undefined
    },
  }
}
