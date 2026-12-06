import { act } from 'react'
import { BrowserRouter } from 'react-router'
import { beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { cdp, page, userEvent } from 'vitest/browser'
import '../src/index.css'
import * as aboutApi from '../src/about'
import type { AppProps } from '../src/App'
import { GateContext } from '../src/gate'
import * as library from '../src/library'
import { AppRoutes } from '../src/Routes'
import { scroller } from '../src/scrollKeeper'
import { ABOUT } from './support/about'
import { mount, rerender } from './support/mount'
import { landRouteChunks } from './support/routeChunks'

// Every route's chunk landed first, so a route draws its screen in the
// render that reaches it, which is the render the tests below read. What a
// route draws while its chunk loads is `Routes.lazy.test.tsx`'s.
await landRouteChunks()

/**
 * The page under a reader, under the router the app runs (`BrowserRouter`),
 * with real clicks and nothing in `act`. The routes are real; the comic
 * reader is a stand-in that draws the real top bar with what `Routes.tsx`
 * hands `App`, and leaves on `L` and `Escape` heard on `window`, as `App`
 * does. It names its work's series, to the route and in its top bar, and
 * says it has drawn its first page, only when its buttons are pressed.
 */

vi.mock('../src/App', async () => {
  const { useEffect, useState } = await import('react')
  const { TopBar } = await import('../src/TopBar')
  const { PAGE_LAYOUT_WORDS } = await import('../src/layouts')
  return {
    default: function Reader({
      onLeave,
      leaveTo,
      leavesToSeries,
      onSeries,
      onDrawn,
    }: AppProps) {
      const [series, setSeries] = useState<{ id: number; title: string }>()
      useEffect(() => {
        const hear = (event: KeyboardEvent) => {
          if (event.key === 'l' || event.key === 'Escape') onLeave()
        }
        window.addEventListener('keydown', hear)
        return () => window.removeEventListener('keydown', hear)
      }, [onLeave])
      return (
        <div data-testid="reader">
          <div data-reader-page tabIndex={-1} />
          <TopBar
            editionLine="Raw"
            series={series}
            seriesLeaves={leavesToSeries}
            layoutWords={PAGE_LAYOUT_WORDS}
            settingsOpen={false}
            onSettings={() => {}}
            onLeave={onLeave}
            leaveWord={leaveTo?.word}
          />
          {/* At the foot, clear of the top bar, which takes the pointer. */}
          <div style={{ position: 'fixed', bottom: 0 }}>
            <button
              type="button"
              onClick={() => {
                const named = { id: 7, title: 'Seven' }
                setSeries(named)
                onSeries?.(named)
              }}
            >
              answer lands
            </button>
            <button type="button" onClick={() => onDrawn?.()}>
              drawn
            </button>
          </div>
        </div>
      )
    },
  }
})
vi.mock('../src/about', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/about')>()),
  about: vi.fn(),
}))
vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  status: vi.fn(),
  home: vi.fn(),
  grid: vi.fn(),
  oneSeries: vi.fn(),
  work: vi.fn(),
}))

/** A cover that fails with no request. */
const FAILS = 'data:image/png;base64,!'

/**
 * A 96 by 144 striped PNG, as base64, for covers served over http: a `data:`
 * cover never leaves memory, so it would load whatever the page did.
 */
const PNG =
  'iVBORw0KGgoAAAANSUhEUgAAAGAAAACQCAIAAAB4aPl2AAAA5UlEQVR42u3XMQ0AIBRDQT66UIISJFYWCmBgJFcJl3R4laTZebXmoHBZRwAIECBAgAABAmSAXlJDi2kxFwMECBAgQIAMECBAWkyLuRggQAYIECBAgAAB0mKmxVwMECBAgAABAmSAAGkxLeZigAABMkCAAAECBEiLaTFzMUCAAAECBAgQIAOkxbSYiwECBAiQAQIECBAgLabFXMwAAQIECBAgQIAAmRbTYi4GCBAgQIAMECBAgLSYFnMxQAYIECBAgAABAqTFTIu5GCBAgAABAmSAAAHSYlrMxQABMkCAAAECBAjQ19u7ZynRyjQEzwAAAABJRU5ErkJggg=='
/** Where the covers are served: by `serveCovers`, never by the dev server. */
const SERVED = '/kept-page-covers/'

/**
 * Answers every request under `SERVED` with `PNG` from the browser's own
 * network layer (CDP's `Fetch`) until the test ends: each cover is still
 * requested over http, loaded and decoded, and no file is written, so a run
 * cut short leaves nothing behind and runs side by side share nothing.
 */
async function serveCovers() {
  const session = cdp()
  const answer = ({ requestId }: { requestId: string }) =>
    session
      .send('Fetch.fulfillRequest', {
        requestId,
        responseCode: 200,
        responseHeaders: [{ name: 'Content-Type', value: 'image/png' }],
        body: PNG,
      })
      // A request paused as the test ends is answered after `Fetch.disable`,
      // which refuses it: unheard, that refusal fails the whole run.
      .catch(() => {})
  onTestFinished(async () => {
    await session.send('Fetch.disable')
    session.off('Fetch.requestPaused', answer)
  })
  // The first `send` sets up the server's CDP session for this frame: an
  // `on`, which is not awaited, sent beside it can be given a session of its
  // own, which `Fetch.enable` never reaches, and no cover would load.
  await session.send('Fetch.disable')
  session.on('Fetch.requestPaused', answer)
  await session.send('Fetch.enable', {
    patterns: [{ urlPattern: `*${SERVED}*` }],
  })
}

const volume = (n: number): library.WorkCard => ({
  id: n,
  slug: `v${n}`,
  title: `Volume ${n}`,
  volume: n,
  aligned: false,
  pages: 180,
  editions: [
    {
      key: 'raw',
      label: 'Raw',
      members: 1,
      pages: 180,
      missing: 0,
      cover: FAILS,
    },
  ],
  opens: 'raw',
  unread: true,
})

/**
 * Series 7 with `count` volumes, each cover served over http at an address
 * of round `round`'s own, so no round finds one in the memory cache.
 */
const servedWith = (count: number, round: number) => ({
  ...SEVEN,
  series: { ...SEVEN.series, works: count },
  works: Array.from({ length: count }, (_, i) => {
    const served = volume(i + 1)
    return {
      ...served,
      editions: served.editions.map((edition) => ({
        ...edition,
        cover: `${SERVED}${i + 1}.png?round=${round}`,
      })),
    }
  }),
})

/** Series 7 with `count` volumes. */
const sevenWith = (count: number) => ({
  ...SEVEN,
  series: { ...SEVEN.series, works: count },
  works: Array.from({ length: count }, (_, i) => volume(i + 1)),
})

const SEVEN = {
  series: {
    id: 7,
    title: 'Seven',
    works: 3,
    editions: 1,
    aligned: 0,
    added: 7,
    unread: 3,
    cover: FAILS,
    titles: [],
  },
  works: [volume(1), volume(2), volume(3)],
}

beforeEach(() => {
  localStorage.clear()
  window.scrollTo(0, 0)
  vi.mocked(aboutApi.about).mockResolvedValue(ABOUT)
  vi.mocked(library.status).mockResolvedValue({
    libraries: [{ id: 1, name: 'Volumes', scanned: true }],
    restricted: false,
  })
  vi.mocked(library.home).mockResolvedValue({
    continuing: [],
    added: [],
    read: [],
  })
  vi.mocked(library.grid).mockResolvedValue({ series: [], unfiled: [] })
  vi.mocked(library.oneSeries).mockResolvedValue(SEVEN)
})

/** Real time for answers and effects to land, then a frame. */
async function settle(ms = 150) {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, ms))
  })
  await act(async () => {
    await new Promise((resolve) => requestAnimationFrame(resolve))
  })
}

/**
 * The app's routes at `path`, on a fresh entry of this frame's own history,
 * put back when the test ends, signed in, at a window `width` wide and
 * `height` tall.
 */
async function app(
  width: number,
  path: string,
  height = 844,
): Promise<HTMLElement> {
  const before = location.href
  onTestFinished(() => {
    history.replaceState(null, '', before)
  })
  history.replaceState(null, '', path)
  await page.viewport(width, height)
  const host = mount(
    <BrowserRouter>
      <GateContext.Provider
        value={{
          who: {
            user_id: 1,
            admin: false,
            can_download: false,
            can_stream: false,
            can_stamp: false,
          },
          signOut: () => {},
        }}
      >
        <AppRoutes />
      </GateContext.Provider>
    </BrowserRouter>,
  )
  // The height chain `base.css` gives `#root`.
  host.style.height = '100%'
  await settle()
  return host
}

/** What the document root's `scrollbar-gutter` computes to. */
const rootGutter = () =>
  getComputedStyle(document.documentElement).scrollbarGutter

/** What the document root's `overflow` computes to. */
const rootOverflow = () => getComputedStyle(document.documentElement).overflow

/** The volume tiles drawn, in order. */
const tiles = (host: HTMLElement) => [
  ...host.querySelectorAll<HTMLElement>('.volumes > li'),
]

/** Whether `image` has loaded, with a size. */
const loaded = (image: HTMLImageElement) =>
  image.complete && image.naturalWidth > 0

/**
 * What `read` reads in the first frame after `shell` loses its
 * `display: none`: in a frame callback queued as that style is taken away,
 * before that frame paints.
 */
function firstFrameShown<T>(shell: HTMLElement, read: () => T): Promise<T> {
  return new Promise((resolve, reject) => {
    const never = setTimeout(() => {
      watch.disconnect()
      reject(new Error('the page under the reader was never shown'))
    }, 5000)
    const watch = new MutationObserver(() => {
      if (shell.style.display === 'none') return
      watch.disconnect()
      clearTimeout(never)
      requestAnimationFrame(() => resolve(read()))
    })
    watch.observe(shell, { attributeFilter: ['style'] })
  })
}

/** The router's index of the entry on show. */
const entry = () => (history.state as { idx: number }).idx

/** `count` frames, with nothing in `act`. */
async function frames(count: number) {
  for (let i = 0; i < count; i++) {
    await new Promise((resolve) => requestAnimationFrame(resolve))
  }
}

describe('the page under a reader, in the browser', () => {
  it('sets nothing on the document root from the page under the reader at a phone’s width, round after round', async () => {
    const host = await app(390, '/series/7')
    const reader = page.getByTestId('reader')
    const shell = () => host.querySelector<HTMLElement>('.library')
    // Real clicks, as the app runs, so no update is wrapped in `act`.
    globalThis.IS_REACT_ACT_ENVIRONMENT = false
    try {
      for (const round of [1, 2, 3]) {
        await expect
          .poll(rootGutter, { message: `round ${round}, the series page` })
          .toBe('stable')
        await userEvent.click(
          page.getByRole('link', { name: 'Volume 1', exact: true }),
        )
        await expect.element(reader).toBeInTheDocument()
        expect(
          [rootGutter(), shell()?.style.display],
          `round ${round}, the reader over the page`,
        ).toEqual(['auto', 'none'])
        await userEvent.click(page.getByRole('button', { name: 'Series' }))
        await expect.element(reader).not.toBeInTheDocument()
        expect(shell()?.querySelector('h1')?.textContent).toBe('Seven')
      }
      await expect.poll(rootGutter).toBe('stable')
      // The phone menu left open in the page, with the reader entered over
      // it again by Forward.
      await userEvent.click(page.getByRole('button', { name: 'Menu' }))
      await expect
        .poll(rootOverflow, { message: 'the menu open' })
        .toBe('hidden')
      history.forward()
      await expect.element(reader).toBeInTheDocument()
      expect([
        rootOverflow(),
        shell()?.style.display,
        shell()?.classList.contains('menu-open'),
      ]).toEqual(['visible', 'none', true])
      // Back shows the page with its menu closed and focus left on the body,
      // as an arrival draws it; opened again, the menu holds the root again.
      history.back()
      await expect.element(reader).not.toBeInTheDocument()
      expect([
        shell()?.style.display,
        shell()?.classList.contains('menu-open'),
        document.activeElement,
      ]).toEqual(['', false, document.body])
      await userEvent.click(
        page.getByRole('button', { name: 'Menu', exact: true }),
      )
      await expect
        .poll(rootOverflow, { message: 'the menu open again after Back' })
        .toBe('hidden')
    } finally {
      globalThis.IS_REACT_ACT_ENVIRONMENT = true
    }
  })

  it('comes back to the series page at the scroll it was left at, by the Series button, L, Escape and Back, round after round', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue(sevenWith(60))
    const reader = page.getByTestId('reader')
    const ways: [string, () => Promise<unknown>][] = [
      [
        'the Series button',
        () => userEvent.click(page.getByRole('button', { name: 'Series' })),
      ],
      ['L', () => userEvent.keyboard('l')],
      ['Escape', () => userEvent.keyboard('{Escape}')],
      ['Back', async () => history.back()],
    ]
    // At each width a volume wholly in view at 600, so the click scrolls
    // nothing into view.
    const widths = [
      [390, 844, 'Volume 7'],
      [1280, 800, 'Volume 21'],
    ] as const
    for (const [width, height, volume] of widths) {
      const host = await app(width, '/series/7', height)
      const before = tiles(host)
      globalThis.IS_REACT_ACT_ENVIRONMENT = false
      try {
        for (const round of [1, 2, 3]) {
          for (const [way, leave] of ways) {
            const at = `${width} px, round ${round}, by ${way}`
            scroller().scrollTop = 600
            await frames(2)
            await userEvent.click(
              page.getByRole('link', { name: volume, exact: true }),
            )
            await expect.element(reader).toBeInTheDocument()
            host.querySelector<HTMLElement>('[data-reader-page]')?.focus()
            await leave()
            await expect.element(reader).not.toBeInTheDocument()
            await expect
              .poll(() => scroller().scrollTop, { message: at })
              .toBe(600)
            const after = tiles(host)
            expect(after, at).toHaveLength(60)
            after.forEach((tile, i) => {
              expect(tile, `${at}: tile ${i}`).toBe(before[i])
            })
          }
        }
      } finally {
        globalThis.IS_REACT_ACT_ENVIRONMENT = true
      }
      rerender(null)
      host.remove()
    }
  }, 60_000)

  it('a key pressed in the reader reaches nothing in the page under it', async () => {
    localStorage.setItem(
      'taiyaku.prefs.browse',
      JSON.stringify({ panel: 'on-select' }),
    )
    // Read, never answered: the panel draws "Reading…" meanwhile.
    vi.mocked(library.work).mockReturnValue(new Promise(() => {}))
    const host = await app(1280, '/series/7')
    const reader = page.getByTestId('reader')
    const volume = page.getByRole('link', { name: 'Volume 1', exact: true })
    globalThis.IS_REACT_ACT_ENVIRONMENT = false
    try {
      for (const round of [1, 2, 3]) {
        // From the heading, so the pointer comes into the tile each round.
        await userEvent.hover(page.getByRole('heading', { name: 'Seven' }))
        await userEvent.hover(volume)
        await expect
          .poll(() => host.querySelector('.tile-panel') !== null, {
            message: `round ${round}, the panel drawn`,
          })
          .toBe(true)
        await userEvent.click(volume)
        await expect.element(reader).toBeInTheDocument()
        host.querySelector<HTMLElement>('[data-reader-page]')?.focus()
        await userEvent.keyboard('{Escape}')
        await expect.element(reader).not.toBeInTheDocument()
        expect(
          [
            host.querySelector<HTMLElement>('.library')?.style.display,
            host.querySelector('h1')?.textContent,
          ],
          `round ${round}, the series page`,
        ).toEqual(['', 'Seven'])
      }
    } finally {
      globalThis.IS_REACT_ACT_ENVIRONMENT = true
    }
  })

  it('keeps the page under a reader entered by Forward, and shows it again on Back, round after round', async () => {
    const host = await app(1280, '/series/7')
    const reader = page.getByTestId('reader')
    const before = tiles(host)
    globalThis.IS_REACT_ACT_ENVIRONMENT = false
    try {
      await userEvent.click(
        page.getByRole('link', { name: 'Volume 1', exact: true }),
      )
      await expect.element(reader).toBeInTheDocument()
      history.back()
      await expect.element(reader).not.toBeInTheDocument()
      for (const round of [1, 2, 3]) {
        history.forward()
        await expect.element(reader).toBeInTheDocument()
        history.back()
        await expect.element(reader).not.toBeInTheDocument()
        const after = tiles(host)
        expect(after, `round ${round}`).toHaveLength(3)
        after.forEach((tile, i) => {
          expect(tile, `round ${round}: tile ${i}`).toBe(before[i])
        })
      }
    } finally {
      globalThis.IS_REACT_ACT_ENVIRONMENT = true
    }
  })

  it('shows the page under the reader by the series name as by the Series button, round after round', async () => {
    vi.mocked(library.oneSeries).mockResolvedValue(servedWith(12, 1))
    await serveCovers()
    const host = await app(1280, '/series/7')
    const reader = page.getByTestId('reader')
    const covers = () => [
      ...host.querySelectorAll<HTMLImageElement>('.volumes img'),
    ]
    await expect
      .poll(() => [covers().length, covers().every(loaded)], {
        message: 'the covers loaded',
        timeout: 5000,
      })
      .toEqual([12, true])
    const before = covers()
    globalThis.IS_REACT_ACT_ENVIRONMENT = false
    try {
      for (const round of [1, 2, 3]) {
        const at = `round ${round}`
        await userEvent.click(
          page.getByRole('link', { name: 'Volume 1', exact: true }),
        )
        await expect.element(reader).toBeInTheDocument()
        await userEvent.click(
          page.getByRole('button', { name: 'answer lands' }),
        )
        const name = page.getByRole('link', { name: 'Seven', exact: true })
        await expect.element(name).toBeInTheDocument()
        const entries = history.length
        const from = entry()
        await userEvent.click(name)
        await expect.element(reader).not.toBeInTheDocument()
        expect(
          [location.pathname, entry() - from, history.length - entries],
          at,
        ).toEqual(['/series/7', -1, 0])
        const after = covers()
        expect(after, at).toHaveLength(12)
        after.forEach((img, i) => {
          expect(img, `${at}: cover ${i}`).toBe(before[i])
        })
      }
    } finally {
      globalThis.IS_REACT_ACT_ENVIRONMENT = true
    }
  })

  it('loads the first screen of a Continue book’s series page while it is drawn hidden, round after round', async () => {
    // Two columns of 144 px covers, and four rows of 216 px, fill 390 by 844.
    const firstScreen = 8
    vi.mocked(library.home).mockResolvedValue({
      continuing: [volume(2)],
      added: [],
      read: [],
    })
    await serveCovers()
    const host = await app(390, '/')
    const reader = page.getByTestId('reader')
    const shell = () => host.querySelector<HTMLElement>('.library')
    const covers = () => [
      ...host.querySelectorAll<HTMLImageElement>('.volumes img'),
    ]
    globalThis.IS_REACT_ACT_ENVIRONMENT = false
    try {
      for (const round of [1, 2, 3]) {
        const at = `round ${round}`
        vi.mocked(library.oneSeries).mockResolvedValue(servedWith(12, round))
        const continued = host.querySelector('.continue a[href="/read/v2"]')
        if (!continued) throw new Error(`${at}: no Continue card`)
        await userEvent.click(continued)
        await expect.element(reader).toBeInTheDocument()
        await userEvent.click(
          page.getByRole('button', { name: 'answer lands' }),
        )
        await expect
          .poll(() => location.pathname, { message: `${at}: the rewrite` })
          .toBe('/read/v2')
        expect(shell(), `${at}: nothing under the reader yet`).toBeNull()
        await userEvent.click(page.getByRole('button', { name: 'drawn' }))
        await expect
          .poll(
            () => {
              const first = covers().slice(0, firstScreen)
              return [shell()?.style.display, first.length, first.every(loaded)]
            },
            { message: `${at}: the first screen loaded hidden`, timeout: 5000 },
          )
          .toEqual(['none', firstScreen, true])
        const before = covers()
        const hidden = shell()
        if (!hidden) throw new Error(`${at}: no page under the reader`)
        const shown = firstFrameShown(hidden, () =>
          before.slice(0, firstScreen).map(loaded),
        )
        await userEvent.click(page.getByRole('button', { name: 'Series' }))
        const inFirstFrame = await shown
        await expect.element(reader).not.toBeInTheDocument()
        expect(inFirstFrame, at).toEqual(Array(firstScreen).fill(true))
        const after = covers()
        expect(after, at).toHaveLength(12)
        after.forEach((img, i) => {
          expect(img, `${at}: cover ${i}`).toBe(before[i])
        })
        history.back()
        await expect
          .poll(() => location.pathname, { message: `${at}: back home` })
          .toBe('/')
        await expect
          .poll(() => host.querySelector('.continue a[href="/read/v2"]'))
          .not.toBeNull()
      }
    } finally {
      globalThis.IS_REACT_ACT_ENVIRONMENT = true
    }
  }, 60_000)
})
