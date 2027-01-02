import { type RefObject, useEffect } from 'react'
import { anchorsScroll } from './bookImageLoading'
import { correctedWheelStart, SCROLL_KEYS } from './hooks'
import { controlKind } from './keys'
import {
  below,
  INPUT_COUNTS_MS,
  markStrip,
  pageOnItsWay,
  readerMoved,
  STOPPED,
  STRIP_PAGES,
  type StripMark,
} from './stripMotion'

/** Which way a key scrolls the strip: 1 on, -1 back, 0 not at all. */
function keyScrolls(event: KeyboardEvent): -1 | 0 | 1 {
  if (!SCROLL_KEYS.has(event.key) || controlKind(event.target) !== 'none')
    return 0
  if (event.key === ' ') return event.shiftKey ? -1 : 1
  return ['ArrowDown', 'PageDown', 'End'].includes(event.key) ? 1 : -1
}

/** Whether `event` is the press of a mouse or a pen on the scrollbar of `area`. */
export function pressesScrollbar(
  area: HTMLElement,
  event: PointerEvent,
): boolean {
  if (
    !event.isTrusted ||
    event.button !== 0 ||
    event.pointerType === 'touch' ||
    event.target !== area ||
    area.offsetWidth === area.clientWidth
  )
    return false
  const left = area.getBoundingClientRect().left + area.clientLeft
  return event.clientX < left || event.clientX >= left + area.clientWidth
}

/**
 * Hears whether the reader has hold of the strip, with a finger on it or by its
 * scrollbar: a scroll held still is not over.
 */
export function watchHold(area: HTMLElement, onRelease: () => void) {
  let on: EventTarget | null = null
  let byFinger = false
  const release = () => {
    if (!on) return
    on = null
    onRelease()
  }
  const onDown = (event: TouchEvent | PointerEvent) => {
    const finger = 'touches' in event
    if (!finger && !pressesScrollbar(area, event)) return
    on = event.target
    byFinger = finger
  }
  // A move with no button down tells of a release that was not heard. Pointers
  // say nothing of a finger: its own is cancelled as its scroll begins, and a
  // mouse at rest is said to move as the strip scrolls under it.
  const onUp = (event: TouchEvent | PointerEvent) => {
    const finger = 'touches' in event
    const still = finger
      ? [...event.touches].some(({ target }) => area.contains(target as Node))
      : event.buttons
    if (finger === byFinger && !still) release()
  }
  const heard = new AbortController()
  // Not captured: the blur of any element would end the hold.
  const options = { passive: true, signal: heard.signal }
  for (const type of ['touchstart', 'pointerdown'] as const)
    area.addEventListener(type, onDown, options)
  for (const type of ['touchend', 'touchcancel'] as const)
    window.addEventListener(type, onUp, options)
  for (const type of ['pointerup', 'pointercancel', 'pointermove'] as const)
    window.addEventListener(type, onUp, options)
  window.addEventListener('blur', release, options)
  document.addEventListener('visibilitychange', release, options)
  return {
    // A finger on a page that has gone is not heard of again.
    held: () => on instanceof Node && on.isConnected,
    stop: () => heard.abort(),
  }
}

/**
 * Lets a scroll of the reader's get where it goes while the strip's pages
 * come (O136): WebKit gives up the rest of it as a page above changes size.
 * So such a page changes none till the scroll has ended, on the way back only
 * where it is far enough off, and End and Home are taken the rest of the way.
 * The page on screen is kept there where WebKit would leave it.
 */
export function useStripScroll(
  area: RefObject<HTMLElement | null>,
  strip: boolean,
  /** The reader's place: at another one the strip is put there instead. */
  place: string,
  /** Holds End or Home till the strip is there, for what asks whose a scroll is. */
  goal: RefObject<KeyboardEvent | undefined>,
): void {
  // biome-ignore lint/correctness/useExhaustiveDependencies: `place` is a trigger, not a closure read
  useEffect(() => {
    const host = area.current
    if (!strip || !host) return
    /** The way of the scroll under way: 1 on, -1 back, 0 for none. */
    let way: -1 | 0 | 1 = 0
    /** Until when a scroll that has not begun may yet. */
    let until = 0
    let mark = markStrip(host)
    let still = 0
    let frame = 0
    const kept = new Set<HTMLElement>()

    /** The strip as it waited at the goal for a page there. */
    let waited: StripMark | undefined
    /** The strip as it last stood. */
    let stood = markStrip(host)
    // Where pages above get shorter and so the strip ends before where it
    // stood, WebKit moves it to its new end and leaves it there, with other
    // pages on screen than the reader's.
    const keepPage = () => {
      const end = host.scrollHeight - host.clientHeight
      const { page, scrollTop, room } = stood
      if (
        page?.isConnected &&
        host.scrollHeight < room &&
        scrollTop > end &&
        host.scrollTop >= end - 1 &&
        // At its end it stays there.
        scrollTop < room - host.clientHeight - 1 &&
        // Else `useScrollToCurrent` has the strip.
        host.style.overflowAnchor !== 'none'
      )
        host.scrollTop += below(host, page) - stood.below
      stood = markStrip(host)
    }
    const letGo = () => {
      for (const { style } of kept) {
        style.height = ''
        style.overflow = ''
      }
      kept.clear()
    }
    // Nobody sees the room kept, and the browser makes up for all at once
    // after. On the way back only of pages a view off and more: a nearer one
    // can come into view, where its own height has to show.
    const keepAbove = () => {
      const box = host.getBoundingClientRect()
      const top = way < 0 ? box.top - box.height : box.top
      for (const page of kept)
        if (page.getBoundingClientRect().bottom > top + 1) {
          // Back, if by another way than a key or a wheel.
          way = -1
          return letGo()
        }
      for (const page of host.querySelectorAll<HTMLElement>(STRIP_PAGES)) {
        const { bottom, height } = page.getBoundingClientRect()
        if (bottom > top) return
        if (kept.has(page) || page.querySelector('img')?.complete !== false)
          continue
        page.style.height = `${height}px`
        page.style.overflow = 'clip'
        kept.add(page)
      }
    }
    /** How far it is to where End or Home goes. */
    const left = () =>
      goal.current?.key === 'End'
        ? host.scrollHeight - host.clientHeight - host.scrollTop
        : -host.scrollTop

    const look = () => {
      frame = 0
      if (goal.current?.defaultPrevented) goal.current = undefined
      const moved = readerMoved(host, mark)
      if (moved !== undefined) mark = markStrip(host)
      still = moved === 0 ? still + 1 : 0
      if (moved) until = 0
      if (still < STOPPED || performance.now() < until) {
        if (way) keepAbove()
      } else if (kept.size > 0) {
        way = 0
        letGo()
        still = 0
      } else {
        way = 0
        if (!goal.current) return
        const since = waited && readerMoved(host, waited)
        if (Math.abs(left()) <= 1) {
          waited = markStrip(host)
          if (!pageOnItsWay(host)) goal.current = undefined
          return
        }
        // Scrolled away as it waited, by another way than a key or a hand.
        if (since && Math.sign(since) !== Math.sign(left())) {
          goal.current = undefined
          return
        }
        if (!waited || since !== undefined) host.scrollTop += left()
      }
      frame = requestAnimationFrame(look)
    }
    const watch = () => {
      still = 0
      if (!frame) frame = requestAnimationFrame(look)
    }
    const begin = (to: -1 | 1, key?: KeyboardEvent, start?: StripMark) => {
      goal.current = key
      waited = undefined
      if (anchorsScroll()) {
        way = to
        keepAbove()
      }
      mark = start ?? markStrip(host)
      until = performance.now() + INPUT_COUNTS_MS
      watch()
    }
    const onWheel = (event: WheelEvent) => {
      if (!event.deltaY || event.ctrlKey) return
      const start = correctedWheelStart(event)
      // The hold already corrected the shrink. A wheel reaching the new
      // end is the reader's move, not a clamp for keepPage to undo.
      if (start) stood = start
      begin(event.deltaY > 0 ? 1 : -1, undefined, start)
    }
    const onKey = (event: KeyboardEvent) => {
      const way = keyScrolls(event)
      if (!way) return
      const named =
        (event.key === 'End' || event.key === 'Home') &&
        !(event.ctrlKey || event.altKey || event.metaKey || event.shiftKey)
      begin(way, named ? event : undefined)
    }
    const onHand = () => {
      goal.current = undefined
    }
    // What can leave the strip short of a goal: a scroll that ended, and a
    // page that came or failed.
    const onChange = () => {
      if (goal.current) watch()
    }
    const resized =
      typeof ResizeObserver === 'undefined'
        ? undefined
        : new ResizeObserver(keepPage)
    const column = host.querySelector(STRIP_PAGES)?.parentElement
    if (column) resized?.observe(column)
    // Captured, to put the page back before the listeners that ask whose
    // scroll it was: WebKit can lay out, and say so, before the observer runs.
    host.addEventListener('scroll', keepPage, { passive: true, capture: true })
    host.addEventListener('wheel', onWheel, { passive: true })
    host.addEventListener('keydown', onKey)
    host.addEventListener('touchmove', onHand, { passive: true })
    host.addEventListener('pointerdown', onHand)
    host.addEventListener('scrollend', onChange)
    host.addEventListener('load', onChange, true)
    host.addEventListener('error', onChange, true)
    return () => {
      goal.current = undefined
      cancelAnimationFrame(frame)
      letGo()
      resized?.disconnect()
      host.removeEventListener('scroll', keepPage, true)
      host.removeEventListener('wheel', onWheel)
      host.removeEventListener('keydown', onKey)
      host.removeEventListener('touchmove', onHand)
      host.removeEventListener('pointerdown', onHand)
      host.removeEventListener('scrollend', onChange)
      host.removeEventListener('load', onChange, true)
      host.removeEventListener('error', onChange, true)
    }
  }, [area, strip, place, goal])
}
