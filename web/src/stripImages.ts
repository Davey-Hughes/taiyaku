import { type RefObject, useLayoutEffect, useRef } from 'react'
import { anchorsScroll } from './bookImageLoading'
import { samePage } from './pageSize'
import { STRIP_PAGES } from './stripMotion'

/** Width over height of an ordinary page, and of a joined spread, in CSS. */
const PAGE_SHAPE = '2 / 3'
const SPREAD_SHAPE = '4 / 3'

/**
 * The shape the strip holds for a page until its image tells its own. The
 * server knows no page's size, so this is a guess. With no height, every page
 * would be on screen at once: nothing to scroll to, nothing for lazy loading
 * to hold back, and the last page in view of a reader who never went there.
 */
export function stripShape(spread: boolean | undefined): string {
  return spread ? SPREAD_SHAPE : PAGE_SHAPE
}

/**
 * How one of the strip's pages is fetched: `lazy`, by the browser as it comes
 * near the reader or by `useRestOfStrip` before that. Every page at once where
 * the browser does not anchor its scroll (Safari before 27), since there each
 * page that loads above the reader moves theirs.
 *
 * With `useRestOfStrip`, the one place that decides it, for every page the
 * strip draws.
 */
export function stripImageLoading(): 'lazy' | 'eager' {
  return anchorsScroll() ? 'lazy' : 'eager'
}

/**
 * How many pages are asked for at once: half of the six connections a browser
 * gives a host, so a page the reader goes to meanwhile does not wait its turn.
 */
const AT_ONCE = 3

/**
 * Fetches the whole strip while `running`, so a reader who scrolls on meets
 * pages and not empty room: those within a view of the reader first, then the
 * rest, those ahead before those behind. The rest get what the near ones leave
 * free and do not wait for the last of them, which may never answer.
 *
 * On the elements and not in the render: which page is next turns on where the
 * strip stands, which no render follows.
 */
export function useRestOfStrip(
  area: RefObject<HTMLElement | null>,
  strip: boolean,
  running: boolean,
): void {
  const run = useRef<() => void>(undefined)
  const runs = useRef(running)

  // In the commit that draws the strip: a cached page answers right after it.
  useLayoutEffect(() => {
    const host = area.current
    if (!strip || !host || stripImageLoading() === 'eager') return
    /** The address each image last had an answer for, a failure included. */
    const answers = new WeakMap<Element, string>()
    const asked = new Set<HTMLImageElement>()
    const waits = (image: HTMLImageElement) => {
      const src = image.getAttribute('src')
      const answer = answers.get(image)
      return src !== null && !(answer && samePage(answer, src))
    }
    const next = () => {
      if (!runs.current) return
      for (const image of asked) {
        if (image.isConnected && waits(image)) continue
        // Or Firefox would fetch its next size at once, however far away it is.
        // Chromium and WebKit fetch a new size of every page at once anyway.
        image.setAttribute('loading', 'lazy')
        asked.delete(image)
      }
      const pages = [...host.querySelectorAll<HTMLElement>(STRIP_PAGES)]
      const view = host.getBoundingClientRect()
      const ends = pages.map((page) => page.getBoundingClientRect())
      const first = ends.findIndex((page) => page.bottom > view.top + 1)
      const at = first < 0 ? pages.length : first
      const order = [...pages.keys()]
      const waiting = [
        ...order.slice(at),
        ...order.slice(0, at).reverse(),
      ].flatMap((index) => {
        const image = pages[index].querySelector('img')
        return image && waits(image) ? [{ index, image }] : []
      })
      const near = ({ index }: { index: number }) =>
        ends[index].bottom > view.top - view.height &&
        ends[index].top < view.bottom + view.height
      waiting.sort((a, b) => Number(near(b)) - Number(near(a)))
      for (const { image } of waiting) {
        if (asked.size >= AT_ONCE) return
        image.setAttribute('loading', 'eager')
        asked.add(image)
      }
    }
    const answer = (event: Event) => {
      const image = event.target
      const src = image instanceof HTMLImageElement && image.getAttribute('src')
      if (!src) return
      answers.set(image, src)
      next()
    }
    run.current = next
    host.addEventListener('load', answer, true)
    host.addEventListener('error', answer, true)
    next()
    return () => {
      run.current = undefined
      host.removeEventListener('load', answer, true)
      host.removeEventListener('error', answer, true)
    }
  }, [area, strip])

  useLayoutEffect(() => {
    runs.current = running
    run.current?.()
  }, [running])
}
