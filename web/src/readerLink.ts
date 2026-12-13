import type { FocusEvent, PointerEvent } from 'react'
import { readerPath, type WorkCard } from './library'
import { preloadReaderForPath } from './routeChunks'

/**
 * How long the pointer rests on a link to a reader before the reader's chunk
 * is fetched. A wheel or a pointer sweeping a row of covers crosses each in
 * less and fetches nothing; a pointer that lands on one fetches it
 * (`docs/notes.md`, "The reader link's hover dwell").
 */
export const READER_LINK_DWELL_MS = 120

/**
 * The link the pointer rests on while its dwell runs. One pointer rests on
 * one link, so a dwell starting anywhere ends the one before it.
 */
let resting: { link: Element; timer: ReturnType<typeof setTimeout> } | undefined

/** Ends the dwell running on `link`, or on any link with none named. */
function stopResting(link?: Element) {
  if (resting === undefined || (link && resting.link !== link)) return
  clearTimeout(resting.timer)
  resting = undefined
}

/**
 * Warms the same reader the link opens: once the pointer has rested on it
 * for `READER_LINK_DWELL_MS`, and at once as focus reaches it or a mouse's
 * plain left press lands on it. A pointer that only rests there and leaves
 * before the dwell ends fetches nothing. A tab opened at a reader's address
 * fetches its chunk at once too, from `main.tsx`, and so does the route a
 * click reaches.
 */
export function readerLinkProps(work: WorkCard) {
  const to = readerPath(work)
  const now = (event: PointerEvent<HTMLElement> | FocusEvent<HTMLElement>) => {
    stopResting(event.currentTarget)
    preloadReaderForPath(to)
  }
  // The press itself fetches only for a plain left mouse press, the one that
  // opens the reader in this tab. A touch or pen press may start a swipe
  // across the row, and a modified or other-button press opens no reader
  // here, so this handler leaves those to the dwell; a tap's click reaches
  // the route, which fetches.
  const pressed = (event: PointerEvent<HTMLElement>) => {
    const plain = !(
      event.ctrlKey ||
      event.metaKey ||
      event.shiftKey ||
      event.altKey
    )
    if (event.pointerType === 'mouse' && event.button === 0 && plain) now(event)
  }
  return {
    to,
    onPointerEnter: (event: PointerEvent<HTMLElement>) => {
      const link = event.currentTarget
      stopResting()
      resting = {
        link,
        timer: setTimeout(() => {
          resting = undefined
          // A link drawn away under a resting pointer sends no leave.
          if (link.isConnected) preloadReaderForPath(to)
        }, READER_LINK_DWELL_MS),
      }
    },
    onPointerLeave: (event: PointerEvent<HTMLElement>) => {
      stopResting(event.currentTarget)
    },
    onPointerDown: pressed,
    // Focus has no dwell to wait for: a key that brings it may open the link
    // next. A press that focuses the link fetches here too, whatever its
    // button or keys, at a cost of at most one chunk.
    onFocus: now,
  }
}
