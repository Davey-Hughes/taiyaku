import { type RefObject, useEffectEvent, useLayoutEffect } from 'react'
import { isInteractivePress } from './keys'
import {
  clampAnchor,
  createScrollBoundaryTracker,
  type ScrollEdgeState,
  VERTICAL_EDGE_TOLERANCE_PX,
  type VolumeBoundaryDirection,
  type VolumeBoundaryInteraction,
  type VolumeBoundaryAnchor,
  type VolumeBoundaryBannerState,
} from './volumeBoundary'
import { wheelNotches } from './viewport'

export interface BoundaryTrigger {
  interaction: VolumeBoundaryInteraction
  anchor?: VolumeBoundaryAnchor
}

export function pointerAnchor(area: Element, x: number, y: number) {
  const box = area.getBoundingClientRect()
  return clampAnchor((x - box.left) / box.width, (y - box.top) / box.height)
}

type ReadingAxis = 'down' | 'left' | 'right'

function scrollRange(area: HTMLElement, axis: ReadingAxis) {
  return axis === 'down'
    ? area.scrollHeight - area.clientHeight
    : area.scrollWidth - area.clientWidth
}

export function scrollEdges(
  area: HTMLElement,
  tolerance = 2,
  axis: ReadingAxis = 'down',
  start?: { scrollTop: number },
): ScrollEdgeState {
  const offset =
    axis === 'down'
      ? (start?.scrollTop ?? area.scrollTop)
      : axis === 'left'
        ? -area.scrollLeft
        : area.scrollLeft
  return {
    atStart: offset <= tolerance,
    atEnd: offset >= scrollRange(area, axis) - tolerance,
  }
}

export function leftBoundary(
  { kind }: VolumeBoundaryBannerState,
  { atStart, atEnd }: ScrollEdgeState,
): boolean {
  return (
    (!atEnd && (kind === 'armed-next' || kind === 'end-of-series')) ||
    (!atStart && (kind === 'armed-previous' || kind === 'start-of-series'))
  )
}

/**
 * Whether an armed offer may still be confirmed. A pull arms within
 * `VERTICAL_EDGE_TOLERANCE_PX` of the edge, so confirming it allows the same
 * distance; every other gesture arms within 2 px. A reflow that moves the
 * edge farther than that still refuses the confirmation.
 */
export function atScrollBoundary(
  area: HTMLElement,
  direction: VolumeBoundaryDirection,
  axis: ReadingAxis = 'down',
  armedBy?: VolumeBoundaryInteraction,
) {
  const tolerance = armedBy === 'swipe' ? VERTICAL_EDGE_TOLERANCE_PX : 2
  const { atStart, atEnd } = scrollEdges(area, tolerance, axis)
  return direction === 'next' ? atEnd : atStart
}

export function isSidewaysWheel(event: WheelEvent): boolean {
  return Math.abs(event.deltaX) > Math.abs(event.deltaY)
}

function wheelAlong(axis: ReadingAxis, event: WheelEvent): number {
  if (axis === 'down') return event.deltaY
  if (axis === 'right') return isSidewaysWheel(event) ? event.deltaX : 0
  // Vertical EPUBs also route a conventional wheel downward to reading left.
  return Math.abs(event.deltaX) >= Math.abs(event.deltaY)
    ? -event.deltaX
    : event.deltaY
}

function dragAlong(axis: ReadingAxis, x: number, y: number): number {
  return axis === 'down' ? y : axis === 'left' ? -x : x
}

function bannerTolerance(state: VolumeBoundaryBannerState): number {
  return (state.kind === 'armed-next' || state.kind === 'armed-previous') &&
    state.interaction === 'swipe'
    ? VERTICAL_EDGE_TOLERANCE_PX
    : 2
}

export function useScrollBoundary(
  host: RefObject<HTMLElement | null>,
  edition: string | undefined,
  disabled: boolean,
  attempt: (
    direction: VolumeBoundaryDirection,
    trigger: BoundaryTrigger,
  ) => void,
  edgeChanged: (edge: ScrollEdgeState) => void,
  axis: ReadingAxis = 'down',
  bannerState: VolumeBoundaryBannerState = { kind: 'hidden' },
  wheelStart?: (event: WheelEvent) => { scrollTop: number } | undefined,
) {
  const watchingLayout = bannerState.kind !== 'hidden'
  const onAttempt = useEffectEvent(attempt)
  const onEdgeChange = useEffectEvent(edgeChanged)
  const isDisabled = useEffectEvent(() => disabled)
  const leaveTolerance = useEffectEvent(() => bannerTolerance(bannerState))
  useLayoutEffect(() => {
    const area = host.current
    if (!edition || !area || disabled || !watchingLayout) return
    let range = scrollRange(area, axis)
    const recheck = () => {
      const next = scrollRange(area, axis)
      if (next === range) return
      range = next
      onEdgeChange(scrollEdges(area, leaveTolerance(), axis))
    }
    // A layout change can move the edge without emitting a scroll event.
    const size =
      typeof ResizeObserver === 'undefined'
        ? undefined
        : new ResizeObserver(recheck)
    size?.observe(area)
    for (const child of area.children) size?.observe(child)
    area.addEventListener('load', recheck, true)
    area.addEventListener('error', recheck, true)
    document.fonts?.addEventListener('loadingdone', recheck)
    return () => {
      size?.disconnect()
      area.removeEventListener('load', recheck, true)
      area.removeEventListener('error', recheck, true)
      document.fonts?.removeEventListener('loadingdone', recheck)
    }
  }, [host, edition, disabled, axis, watchingLayout])

  useLayoutEffect(() => {
    const area = host.current
    if (!edition || !area) return
    const tracker = createScrollBoundaryTracker()
    function trackWheel(event: WheelEvent, enabled: boolean) {
      if (!area || event.ctrlKey || (!event.deltaY && !event.deltaX)) return
      // An off-axis tick keeps the gesture alive without adding overscroll.
      const amount = wheelAlong(axis, event)
      const delta =
        event.deltaMode === 0
          ? amount
          : Math.sign(amount) *
            wheelNotches({
              deltaY: amount,
              deltaMode: event.deltaMode,
              ctrlKey: false,
            }) *
            100
      const direction = tracker.onWheel(
        scrollEdges(area, 2, axis, wheelStart?.(event)),
        delta,
        Date.now(),
        enabled,
      )
      if (direction) onAttempt(direction, { interaction: 'scroll' })
    }
    function onWheel(event: WheelEvent) {
      if (!isDisabled()) trackWheel(event, true)
    }
    function onCoveredWheel(event: WheelEvent) {
      if (isDisabled()) trackWheel(event, false)
    }
    // A comic strip corrects its opening position in capture, and supplies
    // the offset the wheel started from. Other readers need the offset before
    // their own wheel listeners can move them.
    const capture = !wheelStart
    area.addEventListener('wheel', onWheel, { capture, passive: true })
    // A modal or an inert reader can put momentum ticks outside the page area.
    window.addEventListener('wheel', onCoveredWheel, {
      capture: true,
      passive: true,
    })
    return () => {
      area.removeEventListener('wheel', onWheel, capture)
      window.removeEventListener('wheel', onCoveredWheel, true)
    }
  }, [host, edition, axis, wheelStart])

  useLayoutEffect(() => {
    const area = host.current
    if (!edition || !area || disabled) return
    const tracker = createScrollBoundaryTracker()
    let drag: { source: 'pointer' | 'touch'; id: number } | undefined
    let dragEdges: ScrollEdgeState | undefined
    function onScroll() {
      if (!area) return
      onEdgeChange(scrollEdges(area, leaveTolerance(), axis))
      if (dragEdges) {
        const current = scrollEdges(area, VERTICAL_EDGE_TOLERANCE_PX, axis)
        dragEdges = {
          atStart: dragEdges.atStart && current.atStart,
          atEnd: dragEdges.atEnd && current.atEnd,
        }
      }
    }
    function begin(
      source: 'pointer' | 'touch',
      id: number,
      x: number,
      y: number,
    ) {
      if (!area) return
      drag = { source, id }
      dragEdges = scrollEdges(area, VERTICAL_EDGE_TOLERANCE_PX, axis)
      tracker.onDragStart(dragEdges, dragAlong(axis, x, y))
    }
    function cancel() {
      drag = undefined
      dragEdges = undefined
      tracker.onDragCancel()
    }
    function end(x: number, y: number) {
      if (!area || !dragEdges) return
      const current = scrollEdges(area, VERTICAL_EDGE_TOLERANCE_PX, axis)
      const direction = tracker.onDragEnd(
        {
          atStart: current.atStart && dragEdges.atStart,
          atEnd: current.atEnd && dragEdges.atEnd,
        },
        dragAlong(axis, x, y),
      )
      cancel()
      if (direction) {
        onAttempt(direction, {
          interaction: 'swipe',
          anchor: pointerAnchor(area, x, y),
        })
      }
    }
    function onPointerDown(event: PointerEvent) {
      if (event.pointerType !== 'touch' && event.pointerType !== 'pen') return
      if (drag?.source === 'touch') return
      if (!isInteractivePress(event.target))
        begin('pointer', event.pointerId, event.clientX, event.clientY)
    }
    function onPointerEnd(event: PointerEvent) {
      if (drag?.source !== 'pointer' || drag.id !== event.pointerId) return
      if (event.type === 'pointercancel') cancel()
      else end(event.clientX, event.clientY)
    }
    // Native panning can cancel the pointer stream; the touch sequence still
    // reports the lift. Give it ownership when the browser supplies both.
    function onTouchStart(event: TouchEvent) {
      if (event.touches.length !== 1 || isInteractivePress(event.target)) {
        cancel()
        return
      }
      const touch = event.touches[0]
      begin('touch', touch.identifier, touch.clientX, touch.clientY)
    }
    function onTouchEnd(event: TouchEvent) {
      if (drag?.source !== 'touch') return
      const touch = Array.from(event.changedTouches).find(
        (touch) => touch.identifier === drag?.id,
      )
      if (!touch) return
      if (event.type === 'touchcancel') cancel()
      else end(touch.clientX, touch.clientY)
    }
    area.addEventListener('scroll', onScroll, { passive: true })
    area.addEventListener('pointerdown', onPointerDown)
    window.addEventListener('pointerup', onPointerEnd)
    window.addEventListener('pointercancel', onPointerEnd)
    area.addEventListener('touchstart', onTouchStart, { passive: true })
    area.addEventListener('touchend', onTouchEnd)
    area.addEventListener('touchcancel', onTouchEnd)
    window.addEventListener('blur', cancel)
    return () => {
      area.removeEventListener('scroll', onScroll)
      area.removeEventListener('pointerdown', onPointerDown)
      window.removeEventListener('pointerup', onPointerEnd)
      window.removeEventListener('pointercancel', onPointerEnd)
      area.removeEventListener('touchstart', onTouchStart)
      area.removeEventListener('touchend', onTouchEnd)
      area.removeEventListener('touchcancel', onTouchEnd)
      window.removeEventListener('blur', cancel)
    }
  }, [host, edition, disabled, axis])
}
