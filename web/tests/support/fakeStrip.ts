import { onTestFinished, vi } from 'vitest'

/**
 * A strip of pages with the heights given, scrolled no further than its ends.
 * jsdom lays nothing out, so a page's new height is written to `heights`, and
 * what a browser would then do to the offset is the case's to do.
 */
export function fakeStrip(heights: number[], top: number, view = 500) {
  const area = document.createElement('div')
  const at = { top }
  const room = () => heights.reduce((sum, height) => sum + height, 0)
  Object.defineProperties(area, {
    clientHeight: { get: () => view },
    clientWidth: { get: () => 800 },
    scrollHeight: { get: room },
    scrollTop: {
      get: () => at.top,
      set: (to: number) => {
        at.top = Math.min(Math.max(to, 0), room() - view)
      },
    },
  })
  area.getBoundingClientRect = () => new DOMRect(0, 40, 800, view)
  const pages = heights.map((_, i) => {
    const page = area.appendChild(document.createElement('div'))
    if (i === heights.length - 1) page.dataset.comicScrollFinal = ''
    else page.dataset.comicScrollSlot = String(i)
    page.getBoundingClientRect = () => {
      const start = heights.slice(0, i).reduce((sum, h) => sum + h, 0)
      return new DOMRect(0, 40 + start - at.top, 800, heights[i])
    }
    return page
  })
  document.body.append(area)
  onTestFinished(() => area.remove())
  return { area, at, heights, pages }
}

/** A browser that anchors its scroll, or one that does not. */
export function anchoring(has: boolean) {
  vi.stubGlobal('CSS', { supports: () => has })
  onTestFinished(() => {
    vi.unstubAllGlobals()
  })
}
