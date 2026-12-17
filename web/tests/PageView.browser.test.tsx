import { act } from 'react'
import { describe, expect, it } from 'vitest'
import { createCohort } from '../src/cohort'
import { createDecodeQueue, type Decodable } from '../src/decode'
import { PageView } from '../src/PageView'
import { mount, rerender } from './support/mount'

/**
 * `PageView` in a real browser, which is the only place several of its
 * guarantees are observable at all.
 *
 * The `node` project covers every rule this component is assembled from —
 * `decode.ts`'s gate, `ordering.ts`'s monotonicity, `cohort.ts`'s barrier — and
 * cannot cover the assembly: `App.tsx` and `PageView` need a DOM, and `jsdom`
 * has no layout engine (`getBoundingClientRect` returns zeroes) and no real
 * `HTMLImageElement.decode()`. Both are load-bearing here.
 */

/** A 2x2 PNG as a data URL, so a decode is real but instant and needs no server. */
const TINY =
  'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEElEQVR4nGM4IScHRAwQCgAfJgQRoo8irwAAAABJRU5ErkJggg=='

/** A second image, distinguishable from the first by its own data URL. */
const OTHER =
  'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAEElEQVR4nGOQszkBRAwQCgAdHgSJ5Ed7/AAAAABJRU5ErkJggg=='

/** Waits until `check` holds, or gives up — a decode is real here, so nothing is synchronous. */
async function until(check: () => boolean, ms = 2000): Promise<void> {
  const deadline = performance.now() + ms
  while (performance.now() < deadline) {
    if (check()) return
    await act(async () => {
      await new Promise((r) => setTimeout(r, 10))
    })
  }
  throw new Error('condition never held')
}

const src = () => document.querySelector('img')?.getAttribute('src') ?? ''

describe('PageView, in a browser', () => {
  it('draws its source once the real decode has resolved', async () => {
    mount(<PageView src={TINY} alt="a page" buffered={true} />)
    await until(() => src() === TINY)
    const img = document.querySelector('img') as HTMLImageElement
    expect(img.complete).toBe(true)
    expect(img.naturalWidth).toBeGreaterThan(0)
  })

  // The guarantee the whole page-turn mechanism rests on: an already-drawn page
  // stays on screen until the incoming one can be painted, so a turn never
  // lands on a blank frame. Unobservable without a real decode.
  it('keeps the outgoing page on screen until the incoming one has decoded', async () => {
    mount(<PageView src={TINY} alt="a page" buffered={true} />)
    await until(() => src() === TINY)

    // A source that can never decode: the gate must hold the old page rather
    // than blank the cell.
    const broken = 'data:image/png;base64,not-a-png'
    rerender(<PageView src={broken} alt="a page" buffered={true} />)
    await act(async () => {
      await new Promise((r) => setTimeout(r, 120))
    })
    // Either still the old page, or the broken one presented deliberately once
    // its decode rejected — never an empty `src`, which is the blank frame.
    expect(src()).not.toBe('')
  })

  it('reports the source it is drawing, which is what the two-page geometry reads', async () => {
    const seen: (string | undefined)[] = []
    mount(
      <PageView
        src={TINY}
        alt="a page"
        buffered={true}
        onShown={(s) => seen.push(s)}
      />,
    )
    await until(() => seen.includes(TINY))
    expect(seen[seen.length - 1]).toBe(TINY)
  })

  // `two` mode's layout, in a real one. `cellsFor` mirrors one slot into both
  // cells when a group has a single page, and `App.tsx` reads "both cells are
  // drawing the same source" as the signal to hide the second. This is the
  // arithmetic of that, measured rather than assumed — and it is exactly what
  // `jsdom` cannot answer, since it has no layout.
  it('gives two cells equal width in a flex row, which is what a pair depends on', async () => {
    const host = mount(
      <div style={{ display: 'flex', width: '600px', height: '200px' }}>
        <div style={{ flex: 1, minWidth: 0, height: '100%' }}>
          <PageView src={TINY} alt="left" buffered={true} />
        </div>
        <div style={{ flex: 1, minWidth: 0, height: '100%' }}>
          <PageView src={OTHER} alt="right" buffered={true} />
        </div>
      </div>,
    )
    await until(() => host.querySelectorAll('img').length === 2)
    const cells = [...host.querySelectorAll('img')].map(
      (i) => i.parentElement?.parentElement as HTMLElement,
    )
    const widths = cells.map((c) => Math.round(c.getBoundingClientRect().width))
    expect(widths[0]).toBe(300)
    expect(widths[1]).toBe(300)
  })

  it('collapses one cell to nothing when a spread spans the group, leaving the other full width', async () => {
    const host = mount(
      <div style={{ display: 'flex', width: '600px', height: '200px' }}>
        <div style={{ flex: 1, minWidth: 0, height: '100%' }}>
          <PageView src={TINY} alt="spread" buffered={true} />
        </div>
        <div
          style={{
            flex: '0 0 0',
            width: 0,
            minWidth: 0,
            height: '100%',
            overflow: 'hidden',
          }}
        >
          <PageView src={TINY} alt="mirror" buffered={true} />
        </div>
      </div>,
    )
    await until(() => host.querySelectorAll('img').length === 2)
    const cells = [...host.querySelectorAll('img')].map(
      (i) => i.parentElement?.parentElement as HTMLElement,
    )
    expect(Math.round(cells[0]?.getBoundingClientRect().width ?? 0)).toBe(600)
    expect(Math.round(cells[1]?.getBoundingClientRect().width ?? 0)).toBe(0)
  })

  // A pair's first pages become visible together, here with real decodes and
  // one shared cohort, the right half's held until the test lets it go.
  it('draws the first pages of a pair in one frame, the faster half waiting on the slower', async () => {
    const cohort = createCohort()
    const queue = createDecodeQueue(3)
    const stamps: number[] = []
    let release!: () => void
    const held = new Promise<void>((resolve) => {
      release = resolve
    })
    const late = () => {
      const image = new Image()
      const decode = image.decode.bind(image)
      image.decode = () => held.then(decode)
      return image
    }
    const cell = (src: string, alt: string, makeImage?: () => Decodable) => (
      <PageView
        src={src}
        alt={alt}
        buffered={true}
        holdFirst={true}
        cohort={cohort}
        decodeQueue={queue}
        makeImage={makeImage}
        onShown={(shown) => {
          if (shown !== undefined) stamps.push(performance.now())
        }}
      />
    )
    const host = mount(
      <div style={{ display: 'flex', width: '600px', height: '200px' }}>
        {cell(TINY, 'left')}
        {cell(OTHER, 'right', late)}
      </div>,
    )
    const sources = () =>
      [...host.querySelectorAll('img')].map((img) => img.getAttribute('src'))

    // Long past the left half's own decode.
    await act(async () => {
      await new Promise((r) => setTimeout(r, 120))
    })
    expect(sources()).toEqual([null, null])
    expect(stamps).toEqual([])

    release()
    await until(() => stamps.length >= 2)
    expect(sources()).toEqual([TINY, OTHER])
    const gap = Math.abs((stamps[1] as number) - (stamps[0] as number))
    // Generous: the assertion is "one frame", not a specific number.
    expect(gap).toBeLessThan(16)
  })
})
