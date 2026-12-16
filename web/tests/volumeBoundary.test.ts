import { describe, expect, it } from 'vitest'
import type { AdjacentVolumeHint } from '../src/nextVolume'
import {
  attemptBoundary,
  bannerCenterPoint,
  bannerMessage,
  clampAnchor,
  confirmArmedBoundary,
  createScrollBoundaryTracker,
  disarmBoundary,
  initialBoundaryMachine,
  RETRIGGER_GUARD_MS,
  repeatActionLabel,
  type VolumeBoundaryDirection,
  type VolumeBoundaryMachine,
  VERTICAL_OVERSCROLL_PX,
  WHEEL_GESTURE_IDLE_MS,
  WHEEL_OVERSCROLL_PX,
} from '../src/volumeBoundary'

const nextHint: AdjacentVolumeHint = {
  slug: 'series-v03',
  currentShortLabel: 'Vol. 2',
  targetShortLabel: 'Vol. 3',
  targetTitle: 'Series Vol. 3',
}

const previousHint: AdjacentVolumeHint = {
  slug: 'series-v01',
  currentShortLabel: 'Vol. 2',
  targetShortLabel: 'Vol. 1',
  targetTitle: 'Series Vol. 1',
}

const attempt = (
  machine: VolumeBoundaryMachine,
  direction: VolumeBoundaryDirection,
  now: number,
  target: AdjacentVolumeHint | 'none' = direction === 'next'
    ? nextHint
    : previousHint,
) =>
  attemptBoundary(machine, {
    direction,
    target: target === 'none' ? undefined : target,
    currentShortLabel: 'Vol. 2',
    inSeries: true,
    interaction: 'tap',
    now,
  })

describe('repeatActionLabel', () => {
  it('names the repeat gesture for every interaction', () => {
    expect(repeatActionLabel('tap')).toBe('Tap again')
    expect(repeatActionLabel('click')).toBe('Click again')
    expect(repeatActionLabel('swipe')).toBe('Swipe again')
    expect(repeatActionLabel('scroll')).toBe('Scroll again')
    expect(repeatActionLabel('keyboard')).toBe('Press again')
  })
})

describe('bannerMessage', () => {
  it('returns nothing while hidden', () => {
    expect(bannerMessage({ kind: 'hidden' })).toBeUndefined()
  })

  it('words an armed next volume with the repeat gesture', () => {
    expect(
      bannerMessage({
        kind: 'armed-next',
        hint: nextHint,
        interaction: 'swipe',
      }),
    ).toBe('End of Vol. 2 · Swipe again for Vol. 3')
  })

  it('words an armed previous volume with the repeat gesture', () => {
    expect(
      bannerMessage({
        kind: 'armed-previous',
        hint: previousHint,
        interaction: 'keyboard',
      }),
    ).toBe('Start of Vol. 2 · Press again for Vol. 1')
  })

  it('words the end of a series and of a standalone work', () => {
    expect(
      bannerMessage({
        kind: 'end-of-series',
        currentShortLabel: 'Vol. 9',
        inSeries: true,
      }),
    ).toBe('End of Vol. 9 · End of series')
    expect(
      bannerMessage({
        kind: 'end-of-series',
        currentShortLabel: '  ',
        inSeries: true,
      }),
    ).toBe('End of series')
    expect(
      bannerMessage({
        kind: 'end-of-series',
        currentShortLabel: 'Oneshot',
        inSeries: false,
      }),
    ).toBe('End of Oneshot')
    expect(
      bannerMessage({
        kind: 'end-of-series',
        currentShortLabel: '',
        inSeries: false,
      }),
    ).toBe('End of volume')
  })

  it('words the start of a series and of a standalone work', () => {
    expect(
      bannerMessage({
        kind: 'start-of-series',
        currentShortLabel: 'Vol. 1',
        inSeries: true,
      }),
    ).toBe('Start of Vol. 1 · Start of series')
    expect(
      bannerMessage({
        kind: 'start-of-series',
        currentShortLabel: '',
        inSeries: true,
      }),
    ).toBe('Start of series')
    expect(
      bannerMessage({
        kind: 'start-of-series',
        currentShortLabel: 'Oneshot',
        inSeries: false,
      }),
    ).toBe('Start of Oneshot')
    expect(
      bannerMessage({
        kind: 'start-of-series',
        currentShortLabel: ' ',
        inSeries: false,
      }),
    ).toBe('Start of volume')
  })
})

describe('attemptBoundary', () => {
  it('arms, ignores a bounce inside the guard, then confirms', () => {
    const armed = attempt(initialBoundaryMachine(), 'next', 1000)
    expect(armed.action).toEqual({
      kind: 'armed',
      direction: 'next',
      hint: nextHint,
    })
    expect(armed.machine.state).toEqual({
      kind: 'armed-next',
      hint: nextHint,
      interaction: 'tap',
    })
    expect(armed.machine.armedAt).toBe(1000)

    const bounced = attempt(
      armed.machine,
      'next',
      1000 + RETRIGGER_GUARD_MS - 1,
    )
    expect(bounced.action).toEqual({ kind: 'ignored' })
    expect(bounced.machine).toEqual(armed.machine)

    const confirmed = attempt(armed.machine, 'next', 1000 + RETRIGGER_GUARD_MS)
    expect(confirmed.action).toEqual({
      kind: 'confirmed',
      direction: 'next',
      hint: nextHint,
    })
    expect(confirmed.machine.state).toEqual({ kind: 'hidden' })
    expect(confirmed.machine.armedAt).toBeUndefined()
  })

  it('arms and confirms the previous volume', () => {
    const armed = attempt(initialBoundaryMachine(), 'previous', 0)
    expect(armed.machine.state).toEqual({
      kind: 'armed-previous',
      hint: previousHint,
      interaction: 'tap',
    })
    const confirmed = attempt(armed.machine, 'previous', 400)
    expect(confirmed.action).toEqual({
      kind: 'confirmed',
      direction: 'previous',
      hint: previousHint,
    })
    expect(confirmed.machine.state).toEqual({ kind: 'hidden' })
  })

  it('re-arms in the opposite direction with a fresh arming time', () => {
    const armed = attempt(initialBoundaryMachine(), 'next', 0)
    const flipped = attempt(armed.machine, 'previous', 100)
    expect(flipped.action).toEqual({
      kind: 'armed',
      direction: 'previous',
      hint: previousHint,
    })
    expect(flipped.machine.state.kind).toBe('armed-previous')
    expect(flipped.machine.armedAt).toBe(100)
  })

  it('honours a custom guard', () => {
    const armed = attempt(initialBoundaryMachine(), 'next', 0)
    const input = {
      direction: 'next' as const,
      target: nextHint,
      currentShortLabel: 'Vol. 2',
      inSeries: true,
      interaction: 'tap' as const,
      now: 100,
    }
    expect(attemptBoundary(armed.machine, input, 50).action.kind).toBe(
      'confirmed',
    )
    expect(attemptBoundary(armed.machine, input, 500).action.kind).toBe(
      'ignored',
    )
  })

  it('shows the series edge when there is no target', () => {
    const armed = attempt(initialBoundaryMachine(), 'next', 0)
    const end = attempt(armed.machine, 'next', 1000, 'none')
    expect(end.action).toEqual({ kind: 'show-series-edge', direction: 'next' })
    expect(end.machine.state).toEqual({
      kind: 'end-of-series',
      currentShortLabel: 'Vol. 2',
      inSeries: true,
    })
    expect(end.machine.armedAt).toBeUndefined()

    const start = attempt(initialBoundaryMachine(), 'previous', 0, 'none')
    expect(start.action).toEqual({
      kind: 'show-series-edge',
      direction: 'previous',
    })
    expect(start.machine.state).toEqual({
      kind: 'start-of-series',
      currentShortLabel: 'Vol. 2',
      inSeries: true,
    })
  })

  it('arms from a series edge state', () => {
    const edge = attempt(initialBoundaryMachine(), 'next', 0, 'none')
    const armed = attempt(edge.machine, 'previous', 10)
    expect(armed.action.kind).toBe('armed')
  })
})

describe('confirmArmedBoundary', () => {
  it('confirms immediately, bypassing the bounce guard', () => {
    const armed = attempt(initialBoundaryMachine(), 'previous', 0)
    const result = confirmArmedBoundary(armed.machine)
    expect(result.confirmed).toEqual({
      direction: 'previous',
      hint: previousHint,
      interaction: 'tap',
    })
    expect(result.machine.state).toEqual({ kind: 'hidden' })
    expect(result.machine.armedAt).toBeUndefined()
  })

  it('confirms nothing when not armed', () => {
    const edge = attempt(initialBoundaryMachine(), 'next', 0, 'none')
    expect(confirmArmedBoundary(edge.machine).confirmed).toBeUndefined()
    expect(
      confirmArmedBoundary(initialBoundaryMachine()).confirmed,
    ).toBeUndefined()
  })
})

describe('disarmBoundary', () => {
  it('returns a hidden machine', () => {
    expect(disarmBoundary()).toEqual({ state: { kind: 'hidden' } })
  })
})

describe('clampAnchor', () => {
  it('clamps to the unit square and defaults non-finite axes', () => {
    expect(clampAnchor(-1, 2)).toEqual({ normalizedX: 0, normalizedY: 1 })
    expect(clampAnchor(Number.NaN, Number.POSITIVE_INFINITY)).toEqual({
      normalizedX: 0.5,
      normalizedY: 0.85,
    })
  })
})

describe('bannerCenterPoint', () => {
  const base = {
    containerWidth: 400,
    containerHeight: 800,
    pillWidth: 200,
    pillHeight: 40,
    topSafeClearance: 20,
    bottomSafeClearance: 30,
  }

  it('centres at the bottom without an anchor', () => {
    expect(bannerCenterPoint(base)).toEqual({ x: 200, y: 800 - 30 - 20 })
  })

  it('sits finger clearance above the tap when there is room', () => {
    const point = bannerCenterPoint({
      ...base,
      anchor: { normalizedX: 0.5, normalizedY: 0.5 },
    })
    expect(point).toEqual({ x: 200, y: 400 - (72 + 20) })
  })

  it('flips below the tap near the top clearance', () => {
    const point = bannerCenterPoint({
      ...base,
      anchor: { normalizedX: 0.5, normalizedY: 0.05 },
    })
    expect(point).toEqual({ x: 200, y: 40 + 72 + 20 })
  })

  it('picks the side with the larger gap when squeezed', () => {
    // Tap at 100 of 200: above clamps to 40 (gap 60), below clamps to 150 (gap 50).
    const point = bannerCenterPoint({
      ...base,
      containerHeight: 200,
      anchor: { normalizedX: 0.5, normalizedY: 0.5 },
    })
    expect(point.y).toBe(40)
    // Tap at 80: above clamps to 40 (gap 40), below clamps to 150 (gap 70).
    const lower = bannerCenterPoint({
      ...base,
      containerHeight: 200,
      anchor: { normalizedX: 0.5, normalizedY: 0.4 },
    })
    expect(lower.y).toBe(150)
  })

  it('clamps horizontally inside the margins', () => {
    const left = bannerCenterPoint({
      ...base,
      anchor: { normalizedX: 0, normalizedY: 0.5 },
    })
    expect(left.x).toBe(16 + 100)
    const right = bannerCenterPoint({
      ...base,
      anchor: { normalizedX: 1, normalizedY: 0.5 },
    })
    expect(right.x).toBe(400 - 16 - 100)
    const custom = bannerCenterPoint({
      ...base,
      horizontalMargin: 4,
      anchor: { normalizedX: 0, normalizedY: 0.5 },
    })
    expect(custom.x).toBe(104)
  })

  it('centres when the pill is wider than the margins allow', () => {
    const point = bannerCenterPoint({
      ...base,
      pillWidth: 390,
      anchor: { normalizedX: 0.1, normalizedY: 0.5 },
    })
    expect(point.x).toBe(200)
  })

  it('stays finite on non-finite input', () => {
    const point = bannerCenterPoint({
      containerWidth: Number.NaN,
      containerHeight: Number.POSITIVE_INFINITY,
      pillWidth: Number.NaN,
      pillHeight: Number.NEGATIVE_INFINITY,
      topSafeClearance: Number.NaN,
      bottomSafeClearance: Number.NaN,
      fingerClearance: Number.NaN,
      anchor: { normalizedX: Number.NaN, normalizedY: Number.NaN },
    })
    expect(Number.isFinite(point.x)).toBe(true)
    expect(Number.isFinite(point.y)).toBe(true)
  })
})

describe('createScrollBoundaryTracker drag pull', () => {
  const atEnd = { atStart: false, atEnd: true }
  const atStart = { atStart: true, atEnd: false }
  const middle = { atStart: false, atEnd: false }

  it('never fires when the drag began away from the end', () => {
    const tracker = createScrollBoundaryTracker()
    tracker.onDragStart(middle, 500)
    expect(tracker.onDragEnd(atEnd, 300)).toBeUndefined()
  })

  it('needs a full pull past the end', () => {
    const tracker = createScrollBoundaryTracker()
    tracker.onDragStart(atEnd, 500)
    expect(
      tracker.onDragEnd(atEnd, 500 - (VERTICAL_OVERSCROLL_PX - 1)),
    ).toBeUndefined()
    tracker.onDragStart(atEnd, 500)
    expect(tracker.onDragEnd(atEnd, 500 - VERTICAL_OVERSCROLL_PX)).toBe('next')
  })

  it('does not fire when the drag scrolled away from the end', () => {
    const tracker = createScrollBoundaryTracker()
    tracker.onDragStart(atEnd, 500)
    expect(tracker.onDragEnd(middle, 400)).toBeUndefined()
  })

  it('mirrors the pull at the start', () => {
    const tracker = createScrollBoundaryTracker()
    tracker.onDragStart(middle, 100)
    expect(tracker.onDragEnd(atStart, 300)).toBeUndefined()
    tracker.onDragStart(atStart, 100)
    expect(tracker.onDragEnd(atStart, 143)).toBeUndefined()
    tracker.onDragStart(atStart, 100)
    expect(tracker.onDragEnd(atStart, 144)).toBe('previous')
  })

  it('reads a reversed axis when given a negative sign', () => {
    const tracker = createScrollBoundaryTracker()
    tracker.onDragStart(atEnd, 100)
    expect(tracker.onDragEnd(atEnd, 144, -1)).toBe('next')
    tracker.onDragStart(atStart, 300)
    expect(tracker.onDragEnd(atStart, 256, -1)).toBe('previous')
  })

  it('forgets the drag after it ends or is cancelled', () => {
    const tracker = createScrollBoundaryTracker()
    tracker.onDragStart(atEnd, 500)
    tracker.onDragCancel()
    expect(tracker.onDragEnd(atEnd, 300)).toBeUndefined()
    tracker.onDragStart(atEnd, 500)
    expect(tracker.onDragEnd(atEnd, 300)).toBe('next')
    expect(tracker.onDragEnd(atEnd, 100)).toBeUndefined()
  })
})

describe('createScrollBoundaryTracker wheel overscroll', () => {
  const atEnd = { atStart: false, atEnd: true }
  const atStart = { atStart: true, atEnd: false }
  const middle = { atStart: false, atEnd: false }

  it.each([
    ['end', atEnd, 60],
    ['start', atStart, -60],
  ] as const)(
    'never fires when a fling arrives at the %s',
    (_, edge, delta) => {
      const tracker = createScrollBoundaryTracker()
      expect(tracker.onWheel(middle, delta, 0)).toBeUndefined()
      for (let t = 16; t < 400; t += 16) {
        expect(tracker.onWheel(edge, delta, t)).toBeUndefined()
      }
    },
  )

  it('fires once per gesture that began at the end', () => {
    const tracker = createScrollBoundaryTracker()
    expect(tracker.onWheel(atEnd, 40, 1000)).toBeUndefined()
    expect(tracker.onWheel(atEnd, WHEEL_OVERSCROLL_PX - 40, 1016)).toBe('next')
    let last = 1016
    for (let t = 1032; t < 1500; t += 16) {
      expect(tracker.onWheel(atEnd, 100, t)).toBeUndefined()
      last = t
    }
    expect(
      tracker.onWheel(atEnd, 100, last + WHEEL_GESTURE_IDLE_MS - 1),
    ).toBeUndefined()
  })

  it('fires again after an idle gap', () => {
    const tracker = createScrollBoundaryTracker()
    expect(tracker.onWheel(atEnd, 100, 0)).toBe('next')
    expect(tracker.onWheel(atEnd, 100, 100)).toBeUndefined()
    expect(tracker.onWheel(atEnd, 100, 100 + WHEEL_GESTURE_IDLE_MS)).toBe(
      'next',
    )
  })

  it('uses zero projected delta for idle timing without adding overscroll', () => {
    const tracker = createScrollBoundaryTracker()
    expect(tracker.onWheel(atEnd, 79, 0)).toBeUndefined()
    expect(tracker.onWheel(atEnd, 0, 240)).toBeUndefined()
    expect(tracker.onWheel(atEnd, 1, 250)).toBe('next')
    expect(tracker.onWheel(atEnd, 0, 490)).toBeUndefined()
    expect(tracker.onWheel(atEnd, 80, 500)).toBeUndefined()
    expect(tracker.onWheel(atEnd, 80, 750)).toBe('next')
  })

  it('ignores an invalid wheel timestamp without consuming the valid gesture', () => {
    const tracker = createScrollBoundaryTracker()
    expect(tracker.onWheel(atEnd, 79, 0)).toBeUndefined()
    expect(tracker.onWheel(atEnd, 1, Number.NaN)).toBeUndefined()
    expect(tracker.onWheel(atEnd, 1, 16)).toBe('next')
  })

  it.each([
    ['next', atEnd, -40, 130, 1],
    ['previous', atStart, 40, -130, -1],
  ] as const)(
    'does not fire %s on an off-axis tick back at the edge',
    (direction, edge, inward, outward, step) => {
      const tracker = createScrollBoundaryTracker()
      expect(tracker.onWheel(edge, inward, 0)).toBeUndefined()
      expect(tracker.onWheel(middle, outward, 10)).toBeUndefined()
      expect(tracker.onWheel(edge, 0, 20)).toBeUndefined()
      expect(tracker.onWheel(edge, step, 30)).toBe(direction)
    },
  )

  it('waits for idle after a gesture starts while boundary input is blocked', () => {
    const tracker = createScrollBoundaryTracker()
    expect(tracker.onWheel(atEnd, 40, 0, false)).toBeUndefined()
    expect(tracker.onWheel(atEnd, 80, 200)).toBeUndefined()
    expect(tracker.onWheel(atEnd, 80, 450)).toBe('next')
  })

  it('mirrors at the start with negative delta', () => {
    const tracker = createScrollBoundaryTracker()
    expect(tracker.onWheel(atStart, -50, 0)).toBeUndefined()
    expect(tracker.onWheel(atStart, -30, 10)).toBe('previous')
    expect(tracker.onWheel(atStart, -100, 20)).toBeUndefined()
  })

  it('does not fire when the gesture left the edge', () => {
    const tracker = createScrollBoundaryTracker()
    expect(tracker.onWheel(atEnd, -100, 0)).toBeUndefined()
    expect(tracker.onWheel(middle, 200, 10)).toBeUndefined()
  })

  it('starts a fresh gesture after reset', () => {
    const tracker = createScrollBoundaryTracker()
    expect(tracker.onWheel(atEnd, 100, 0)).toBe('next')
    tracker.reset()
    expect(tracker.onWheel(atEnd, 100, 10)).toBe('next')
  })
})
