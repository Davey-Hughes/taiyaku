import { act } from 'react'
import {
  BrowserRouter,
  MemoryRouter,
  Route,
  Router,
  Routes,
  UNSAFE_createMemoryHistory,
  useLocation,
  useNavigate,
} from 'react-router'
import { beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import * as aboutApi from '../src/about'
import { Account } from '../src/Account'
import type { Me } from '../src/api'
import { AppRoutes } from '../src/Routes'
import { GateContext } from '../src/gate'
import '../src/index.css'
import * as library from '../src/library'
import { Library } from '../src/Library.tsx'
import { Licence } from '../src/Licence'
import { gridRead, homeRead } from '../src/pageReads'
import { PHONE_LAYOUT, SIDEBAR_LAYOUT } from '../src/phoneLayout'
import { invalidate } from '../src/reads'
import { SEARCH_BOX_ID } from '../src/searchHits'
import { Series } from '../src/Series'
import { Shell } from '../src/Shell.tsx'
import { ABOUT } from './support/about'
import { withoutAct } from './support/act'
import { deferred, flush, land, settleUntil } from './support/async'
import { licenceTextsLanded } from './support/licence'
import { focused } from './support/focused'
import { lengthOf } from './support/length'
import { scrollNeverEnds, stillPage, wheeledTo } from './support/motion'
import { mount, rerender } from './support/mount'
import { mouse } from './support/mouse'
import {
  areaOf,
  coarseRulesOn,
  fingerArea,
  near,
  overlapOf,
  pressArea,
} from './support/pointer'
import { rootFontAt } from './support/rootFont'
import { matchPass, serveFeed } from './support/scanFeed'
import { lowered, SIDEBAR_HEIGHT } from './support/shortWindow'
import { topLevel } from './support/arrangement'

/**
 * The shell and the library's screens at a phone's width and a desktop's —
 * spec 2026-09-17 §7.3. jsdom lays nothing out, so what `Shell.test.tsx`
 * pins as attributes is measured here as what a browser does with them:
 * where Tab can go, whether the document scrolls, whether the page scrolls
 * sideways.
 *
 * The library's requests are mocked. Covers are requested and fail, so each
 * draws `Cover.tsx`'s placeholder, which takes the same box.
 *
 * CI does not run this project (see `vite.config.ts`: no Chromium);
 * `scripts/check-all.sh` does.
 */

// An administrator's shell reads the open count; answered here, so the
// request never leaves the test.
vi.mock('../src/curation', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/curation')>()),
  listProposals: vi.fn(async () => ({
    proposals: [],
    counts: { 'edition-of': 3 },
  })),
}))

// The build's label at the sidebar's foot asks for the build; answered here,
// so the request never leaves the test.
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
  search: vi.fn(),
}))

const series = (
  id: number,
  title: string,
  works: number,
): library.SeriesCard => ({
  id,
  title,
  works,
  editions: works,
  aligned: 0,
  added: id,
  unread: works,
  cover: `/api/works/series-${id}-v01/raw/pages/0/thumb?v=c0ffee-0-1`,
})

const edition = (key: string, label: string): library.EditionCard => ({
  key,
  label,
  members: 1,
  pages: 180,
  missing: 0,
  cover: `/api/works/work/${key}/pages/0/thumb?v=c0ffee-0-1`,
})

const work = (
  id: number,
  title: string,
  editions: library.EditionCard[],
): library.WorkCard => ({
  id,
  slug: `work-${id}`,
  title,
  volume: id,
  aligned: false,
  pages: 180,
  editions,
  opens: editions[0]?.key ?? 'raw',
  unread: true,
})

/** Twenty series, so the home screen is taller than a phone. */
const SERIES = Array.from({ length: 20 }, (_, i) =>
  series(i + 1, `Kaguya-sama wa Kokurasetai ${i + 1}`, 10 + i),
)

/** Six half-read volumes with long titles, more than a phone's width holds. */
const CONTINUING = Array.from({ length: 6 }, (_, i) => ({
  ...work(
    i + 1,
    `Kaguya-sama wa Kokurasetai - Tensai-tachi no Ren'ai Zunousen - Full Color Edition v0${i + 1}`,
    [edition('raw', 'Raw')],
  ),
  unread: false,
}))

/**
 * Five editions whose labels are real ones — a label is generated per volume
 * from member filenames — so the edition selector's longest option and the
 * table's columns are as wide as a real series makes them.
 */
const EDITIONS = [
  'Manga (RAW)',
  'Go-Toubun no Hanayome v03 (RAW) [c024-036].cbz + 11 more',
  'Go-Toubun no Hanayome - Alt Translated - c000.cbz + 6 more',
  'Manga',
  'Go-Toubun no Hanayome - Full Color Edition [Digital] v01.cbz',
].map((label, i) => edition(`e${i}`, label))

/** What `oneSeries` resolves to — an inline type in `library.ts`, spelled out here. */
const SERIES_PAGE: {
  series: library.SeriesDetail
  works: library.WorkCard[]
} = {
  series: {
    ...series(
      7,
      'Go-Toubun_no_Hanayome_Full_Color_Edition_Digital_Kodansha',
      3,
    ),
    titles: [
      {
        title: 'Go-Toubun_no_Hanayome_Full_Color_Edition_Digital_Kodansha',
        kind: 'romaji',
        primary: true,
      },
    ],
  },
  works: [1, 2, 3].map((i) =>
    work(
      i,
      `Go-Toubun no Hanayome - v0${i} (2018) (Digital) (delta-Estate).cbz`,
      EDITIONS,
    ),
  ),
}

/** Every screen inside the shell it lives in, at one window size. */
async function at(
  path: string,
  width: number,
  height = 844,
): Promise<HTMLElement> {
  await page.viewport(width, height)
  let host: HTMLElement | undefined
  await act(async () => {
    host = mount(
      <MemoryRouter initialEntries={[path]}>
        <Routes>
          <Route
            path="/"
            element={
              <Shell>
                <Library />
              </Shell>
            }
          />
          <Route
            path="/series/:id"
            element={
              <Shell>
                <Series />
              </Shell>
            }
          />
        </Routes>
      </MemoryRouter>,
    )
    // The height chain `base.css` gives `#root`, which `mount()`'s host is
    // not: without it `.library`'s `height: 100%` resolves against an
    // auto-height parent and acts as `auto`, and the desktop layout would
    // grow with its content here as it never does in the app.
    host.style.height = '100%'
    await Promise.resolve()
    await Promise.resolve()
  })
  // The search bar debounces its request by 250 ms (`searchHits.ts`); wait
  // it out with real timers.
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 300))
  })
  if (!host) throw new Error('nothing mounted')
  return host
}

function need<T extends Element = HTMLElement>(
  host: ParentNode,
  selector: string,
): T {
  const found = host.querySelector<T>(selector)
  if (!found) throw new Error(`no ${selector}`)
  return found
}

/**
 * Where an element's first run of text draws ink, top and bottom, and its
 * last line's baseline, in the page. A line's range box is the font's ascent
 * and descent, so a baseline is the ascent below its top. The canvas
 * measures the whole run at once, so a wrapped run's top and bottom are its
 * tallest and deepest glyphs, set on its first line and its last.
 */
function inkOf(element: Element): {
  top: number
  bottom: number
  baseline: number
} {
  const text = [...element.childNodes].find(
    (node) => node.nodeType === Node.TEXT_NODE && node.textContent?.trim(),
  )
  if (!text) throw new Error('no text to measure')
  const range = document.createRange()
  range.selectNodeContents(text)
  // One box per line: the ink starts on the first and ends on the last.
  const lines = [...range.getClientRects()]
  const first = lines[0]
  const last = lines.at(-1)
  if (!first || !last) throw new Error('no line to measure')
  const style = getComputedStyle(element)
  const pen = document.createElement('canvas').getContext('2d')
  if (!pen) throw new Error('no canvas')
  pen.font = `${style.fontStyle} ${style.fontWeight} ${style.fontSize} ${style.fontFamily}`
  const metrics = pen.measureText(text.textContent ?? '')
  const baseline = last.top + metrics.fontBoundingBoxAscent
  return {
    top:
      first.top +
      metrics.fontBoundingBoxAscent -
      metrics.actualBoundingBoxAscent,
    bottom: baseline + metrics.actualBoundingBoxDescent,
    baseline,
  }
}

/**
 * How far the page itself scrolls sideways: zero is the spec's promise.
 * Read by scrolling it to its far edge and back, not as `scrollWidth` less
 * `clientWidth`: where the root keeps a scrollbar's gutter (the series
 * grid's, `library.css`), its `clientWidth` is the window's whole width,
 * gutter and all, so that difference is negative, and a page wider than its
 * room by less than the gutter would read as fitting.
 */
const sideways = () => {
  const root = document.documentElement
  const was = root.scrollLeft
  root.scrollLeft = root.scrollWidth
  const far = root.scrollLeft
  root.scrollLeft = was
  return far
}

beforeEach(() => {
  localStorage.clear()
  window.scrollTo(0, 0)
  vi.mocked(aboutApi.about).mockResolvedValue(ABOUT)
  vi.mocked(library.status).mockResolvedValue({
    libraries: [{ id: 1, name: 'Volumes', scanned: true }],
    arrangement: topLevel(1),
    restricted: false,
  })
  vi.mocked(library.home).mockResolvedValue({
    continuing: [],
    added: [],
    read: [],
  })
  vi.mocked(library.grid).mockResolvedValue({ series: SERIES, unfiled: [] })
})

describe('proposal processing in the shell', () => {
  it.each([390, 1440])(
    'keeps proposal processing across the library and out of the reader at %i px',
    async (width) => {
      await page.viewport(width, 844)
      vi.mocked(library.grid).mockResolvedValue({ series: [], unfiled: [] })
      const pending = {
        requested: 1,
        completed: 0,
        applying_through: null,
        retryable_through: null,
        phase: 'waiting' as const,
        latest: null,
        problem: null,
      }
      const scans = {
        ended: 0,
        libraries: [],
        proposal_update: { ...pending, requested: 0, phase: 'idle' as const },
      }
      const server = serveFeed(scans)
      const fromFeed = globalThis.fetch
      vi.stubGlobal('fetch', (input: RequestInfo | URL, init?: RequestInit) =>
        String(input).includes('/works/reading-now')
          ? new Promise<Response>(() => {})
          : fromFeed(input, init),
      )
      let go!: ReturnType<typeof useNavigate>
      const Navigation = () => {
        go = useNavigate()
        return null
      }
      const draw = (admin: boolean) => (
        <MemoryRouter initialEntries={['/proposals']}>
          <GateContext.Provider
            value={{
              who: {
                user_id: 1,
                admin,
                can_download: false,
                can_stream: false,
                can_stamp: false,
              },
              signOut: () => {},
            }}
          >
            <AppRoutes />
            <Navigation />
          </GateContext.Provider>
        </MemoryRouter>
      )
      const host = mount(draw(true))
      host.style.height = '100%'
      const selector = '.proposal-status-line'
      const visible = () =>
        host.querySelector(selector)?.checkVisibility({
          checkVisibilityCSS: true,
        }) === true
      const navigateTo = (to: string | number) =>
        flush(() => {
          if (typeof to === 'number') void go(to)
          else void go(to)
        })
      const stateButton = '.proposal-states button'
      await settleUntil(
        'inbox controls',
        () => !!host.querySelector(stateButton),
        3000,
      )
      const expectedMainTop =
        width === 390
          ? need(host, '.phone-bar').getBoundingClientRect().bottom
          : 0
      const top = need(host, stateButton).getBoundingClientRect().top
      expect(visible()).toBe(false)
      expect(
        need(host, '.proposal-status').getBoundingClientRect().height,
      ).toBe(0)
      expect(need(host, 'main').getBoundingClientRect().top).toBe(
        expectedMainTop,
      )

      await navigateTo('/')
      await settleUntil(
        'idle library controls',
        () => !!host.querySelector('.library-chips'),
        3000,
      )
      expect(
        need(host, '.proposal-status').getBoundingClientRect().height,
      ).toBe(0)
      expect(need(host, 'main').getBoundingClientRect().top).toBe(
        expectedMainTop,
      )
      await navigateTo(-1)
      await settleUntil(
        'inbox before pending',
        () => !!host.querySelector(stateButton),
        3000,
      )

      server.answer({ ...scans, proposal_update: pending, jobs: [matchPass()] })
      await flush(() => document.dispatchEvent(new Event('visibilitychange')))
      await settleUntil('proposal status', visible, 3000)
      expect(need(host, selector).textContent).toContain('waiting to apply')
      expect(need(host, '.proposal-library-progress').textContent).toContain(
        'Matching editions',
      )
      expect(need(host, stateButton).getBoundingClientRect().top).toBe(top)
      const statusBox = need(host, '.proposal-status').getBoundingClientRect()
      expect(
        Math.abs(statusBox.bottom - window.innerHeight),
      ).toBeLessThanOrEqual(1)
      const controls =
        width === 390
          ? [stateButton, '.phone-bar .menu-button', '.phone-bar .search']
          : [stateButton, '.sidebar-column .account-button']
      for (const control of controls) {
        expect(
          overlapOf(
            areaOf(statusBox),
            areaOf(need(host, control).getBoundingClientRect()),
          ),
        ).toBe(0)
      }
      if (width === 390) {
        expect(need(host, '.proposal-status').hasAttribute('inert')).toBe(false)
        await flush(() =>
          need<HTMLButtonElement>(host, '.phone-bar .menu-button').click(),
        )
        expect(need(host, '.proposal-status').hasAttribute('inert')).toBe(true)
        await flush(() => need<HTMLButtonElement>(host, '.menu-close').click())
        expect(need(host, '.proposal-status').hasAttribute('inert')).toBe(false)
      }

      await navigateTo('/')
      await settleUntil(
        'library controls',
        () => !!host.querySelector('.library-chips'),
        3000,
      )
      expect(visible()).toBe(true)
      await navigateTo('/read/reading-now')
      expect(need(host, '.reader-route').checkVisibility()).toBe(true)
      expect(visible()).toBe(false)
      const readingPolls = server.polls()
      server.answer({
        ...scans,
        proposal_update: { ...pending, phase: 'applying', applying_through: 1 },
      })
      await settleUntil(
        'poll during reading',
        () => server.polls() > readingPolls,
        3000,
      )
      await navigateTo(-1)
      await navigateTo(-1)
      await settleUntil(
        'inbox again',
        () => !!host.querySelector(stateButton),
        3000,
      )
      expect(need(host, selector).textContent).toContain(
        'Applying edition changes…',
      )

      server.answer(scans)
      await flush(() => document.dispatchEvent(new Event('visibilitychange')))
      await settleUntil('proposal status idle again', () => !visible(), 3000)
      expect(
        need(host, '.proposal-status').getBoundingClientRect().height,
      ).toBe(0)
      expect(need(host, stateButton).getBoundingClientRect().top).toBe(top)

      rerender(draw(false))
      expect(visible()).toBe(false)
      expect(host.querySelector('.proposal-status')).toBeNull()
    },
  )
})

describe('the shell at 390 px', () => {
  it('keeps the closed menu out of Tab’s reach, and Tab inside the open one', async () => {
    const host = await at('/', 390)
    const column = need(host, '#library-menu')
    const button = need<HTMLButtonElement>(
      host,
      'button[aria-controls="library-menu"]',
    )
    const stopsIn = (inside: boolean) => {
      const focused = document.activeElement
      if (!focused || focused === document.body) return []
      return column.contains(focused) === inside
        ? [focused.outerHTML.slice(0, 80)]
        : []
    }

    // Closed: twelve Tabs from ☰ walk the bar and `<main>`, never the column.
    button.focus()
    const reachedClosed: string[] = []
    for (let i = 0; i < 12; i++) {
      await userEvent.tab()
      reachedClosed.push(...stopsIn(true))
    }
    expect(reachedClosed).toEqual([])

    // Open: focus starts inside, and neither Tab nor Shift+Tab leaves the
    // column for the bar or `<main>`. Focus may leave the document for the
    // browser's own frame, which reads as `body` and is not counted.
    await act(async () => {
      button.click()
    })
    expect(column.contains(document.activeElement)).toBe(true)
    const escaped: string[] = []
    for (let i = 0; i < 30; i++) {
      await userEvent.tab()
      escaped.push(...stopsIn(false))
    }
    need<HTMLElement>(column, 'a[href]').focus()
    for (let i = 0; i < 10; i++) {
      await userEvent.tab({ shift: true })
      escaped.push(...stopsIn(false))
    }
    expect(escaped).toEqual([])
  })

  it('stops the document scrolling while the menu is open, and only then', async () => {
    const host = await at('/', 390)
    const root = document.documentElement
    expect(getComputedStyle(root).overflowY).not.toBe('hidden')
    await act(async () => {
      need<HTMLButtonElement>(
        host,
        'button[aria-controls="library-menu"]',
      ).click()
    })
    expect(getComputedStyle(root).overflowY).toBe('hidden')
    await act(async () => {
      document.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }),
      )
    })
    expect(getComputedStyle(root).overflowY).not.toBe('hidden')
  })

  // Scrolled well past one window's height: a bar held in a box only as
  // tall as the window could not come back that far down.
  it('scrolls the document rather than <main>, and brings the bar back pinned 2000 px down', async () => {
    const host = await at('/', 390)
    expect(getComputedStyle(need(host, 'main')).overflowY).toBe('visible')
    expect(document.documentElement.scrollHeight).toBeGreaterThan(2400)
    scrollNeverEnds()
    window.scrollTo(0, 2000)
    await aFrame()
    await aFrame()
    expect(window.scrollY).toBeGreaterThan(1900)
    const bar = need(host, '.phone-bar')
    expect(bar.getBoundingClientRect().bottom).toBeLessThanOrEqual(0)
    const y = scrollY
    await mouse.moveTo(195, 600)
    await mouse.wheel(-100)
    await stillPage()
    expect({
      moved: scrollY - y,
      top: bar.getBoundingClientRect().top,
    }).toEqual({ moved: -100, top: 0 })
  })

  it('slides the open menu to the left edge above the scrim, and a tap beside it closes it', async () => {
    const host = await at('/', 390)
    const column = need(host, '#library-menu')
    const button = need<HTMLButtonElement>(
      host,
      'button[aria-controls="library-menu"]',
    )
    await act(async () => {
      button.click()
    })
    // Past the slide — the column's transition, however long it takes.
    await act(async () => {
      await Promise.all(column.getAnimations().map((a) => a.finished))
    })
    expect(column.getBoundingClientRect().left).toBe(0)
    expect(column.contains(document.elementFromPoint(100, 400))).toBe(true)
    const close = need(column, '.menu-close')
    const box = close.getBoundingClientRect()
    expect(
      document
        .elementFromPoint(box.left + box.width / 2, box.top + box.height / 2)
        ?.closest('.menu-close'),
    ).toBe(close)
    // Beside the wordmark (spec §7.1): on its row, clear of its text, read
    // from what the wordmark holds.
    const markEl = need(column, '.wordmark')
    const text = document.createRange()
    text.selectNodeContents(markEl)
    const mark = text.getBoundingClientRect()
    expect(box.left).toBeGreaterThan(mark.right)
    // On its row: the button's centre within the wordmark's height.
    const centre = box.top + box.height / 2
    expect(centre).toBeGreaterThan(mark.top)
    expect(centre).toBeLessThan(mark.bottom)
    expect(
      document.elementFromPoint(370, 400)?.classList.contains('scrim'),
    ).toBe(true)
    await act(async () => {
      await userEvent.click(need(host, '.scrim'), {
        position: { x: 370, y: 400 },
      })
    })
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(getComputedStyle(document.documentElement).overflowY).not.toBe(
      'hidden',
    )
  })
})

describe('the shell at 1440 px', () => {
  it('draws the sidebar in its column and no phone bar', async () => {
    const host = await at('/', 1440)
    expect(getComputedStyle(need(host, '.phone-bar')).display).toBe('none')
    const column = need(host, '#library-menu')
    expect(getComputedStyle(column).visibility).toBe('visible')
    const box = column.getBoundingClientRect()
    expect(box.left).toBe(0)
    expect(box.width).toBe(224)
    expect(getComputedStyle(need(host, 'main')).overflowY).toBe('auto')
    expect(getComputedStyle(need(host, '.menu-close')).display).toBe('none')
  })
})

describe('no double-tap zoom on a library page (O673)', () => {
  it('gives a cover, the main that scrolls it, and every element above them up to the root touch-action manipulation, at 1440 px', async () => {
    const host = await at('/', 1440)
    const main = need(host, 'main')
    // WebKit sets the used touch-action back to `auto` at a scroller, so the
    // cover under it takes `manipulation` only by its own rule.
    expect(getComputedStyle(main).overflowY).toBe('auto')
    const up: Element[] = []
    for (
      let el: Element | null = need(host, '.grid a .cover-box');
      el;
      el = el.parentElement
    ) {
      up.push(el)
    }
    expect(up).toContain(main)
    expect(up).toContain(document.body)
    expect(up.at(-1)).toBe(document.documentElement)
    expect(up.map((el) => getComputedStyle(el).touchAction)).toEqual(
      up.map(() => 'manipulation'),
    )
  })
})

describe('the library home at 390 px', () => {
  it('lays out without sideways scroll, with its chips on one line', async () => {
    vi.mocked(library.home).mockResolvedValue({
      continuing: CONTINUING,
      added: [],
      read: [],
    })
    const host = await at('/', 390)
    expect(sideways()).toBe(0)

    // The strip pads itself, so its first cover's hairline is not clipped.
    const strip = need(host, '.continue ul')
    const cover = need(strip, 'img, .cover-missing')
    expect(
      cover.getBoundingClientRect().top - strip.getBoundingClientRect().top,
    ).toBeGreaterThanOrEqual(4)
    expect(
      cover.getBoundingClientRect().left - strip.getBoundingClientRect().left,
    ).toBeGreaterThanOrEqual(4)
    const card = need(strip, 'li').getBoundingClientRect()
    const heading = need(host, '.continue h2').getBoundingClientRect()
    expect(Math.abs(card.left - heading.left)).toBeLessThan(1)
    expect(card.top - heading.bottom).toBeCloseTo(12, 0)

    const tops = [...host.querySelectorAll('.library-chips button')].map(
      (b) => b.getBoundingClientRect().top,
    )
    expect(tops).toHaveLength(4)
    expect(new Set(tops).size).toBe(1)

    // "Added" sorts where the others filter, so it sits at the row's far end.
    const row = need(host, '.library-chips')
    const added = need(row, '.sort')
    expect(
      Math.abs(
        added.getBoundingClientRect().right - row.getBoundingClientRect().right,
      ),
    ).toBeLessThan(1)
  })

  // Measured to the word's ink, not its box: the line box holds more room
  // above the capitals than below the baseline, so equal boxes would not
  // look equal. A coarse pointer makes the heading row taller than the
  // field, which moves the word against the field's edge.
  it.each(['fine', 'coarse'] as const)(
    'sets the Continue heading as far below the search field as above the covers, with a %s pointer',
    async (pointer) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      vi.mocked(library.home).mockResolvedValue({
        continuing: CONTINUING,
        added: [],
        read: [],
      })
      const host = await at('/', 390)
      await document.fonts.ready
      const ink = inkOf(need(host, '.continue h2'))
      const field = need(host, '.page-head .search-box input')
      const above = ink.top - field.getBoundingClientRect().bottom
      // The cover's hairline is a 1px shadow outside its box.
      const cover = need(host, '.continue ul img, .continue ul .cover-missing')
      const below = cover.getBoundingClientRect().top - 1 - ink.bottom
      // Chromium gives the canvas's metrics in whole pixels, so a reading can
      // be a pixel out; the half pixel past that is unevenness no one sees.
      expect(Math.abs(above - below)).toBeLessThanOrEqual(1.5)
    },
  )
})

describe('the series page and search at 390 px', () => {
  beforeEach(() => {
    vi.mocked(library.oneSeries).mockResolvedValue(SERIES_PAGE)
    vi.mocked(library.search).mockResolvedValue({
      query: 'go-toubun',
      series: SERIES,
      unfiled: [],
    })
  })

  it('lays the series grid out without sideways scroll, edition selector and all', async () => {
    const host = await at('/series/7', 390)
    expect(host.querySelector('.volumes')).not.toBeNull()
    expect(host.querySelector('.edition-selector select')).not.toBeNull()
    expect(sideways()).toBe(0)
  })

  // From baseline to ink top: a descender in the back word or the title
  // would otherwise decide the spacing. A finger's back button is 8px taller
  // than a mouse's (`library.css`), half of it under the word; the title
  // stays out of that target rather than make up for it.
  it.each(['fine', 'coarse'] as const)(
    'sets the title no further below the back button than the edition row is below the title, View centred on it, with a %s pointer',
    async (pointer) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      const host = await at('/series/7', 390)
      await document.fonts.ready
      const back = inkOf(need(host, 'main .page-back'))
      const heading = need(host, '.page-head h1')
      const title = inkOf(heading)
      const row = need(host, '.edition-selector').getBoundingClientRect()
      const above = title.top - back.baseline
      const below = row.top - title.baseline
      expect(above).toBeLessThanOrEqual(below + (pointer === 'coarse' ? 4 : 0))
      // Nothing between the back button and the title's line but View's
      // centring. The browser's own h1 margins would stand there, and they
      // widen the gap below the title as much as the one above, so the
      // comparison above cannot see them.
      const view = need(host, '.page-head .view-button')
      const line = heading.getBoundingClientRect()
      expect(
        line.top - need(host, 'main .page-back').getBoundingClientRect().bottom,
      ).toBeLessThanOrEqual(
        Math.max(0, (view.getBoundingClientRect().height - line.height) / 2) +
          0.5,
      )
      const middle = (box: DOMRect) => (box.top + box.bottom) / 2
      expect(
        Math.abs(
          middle(view.getBoundingClientRect()) -
            middle(heading.getBoundingClientRect()),
        ),
      ).toBeLessThan(1)
    },
  )

  it('lays the series table out without sideways scroll, the table scrolling in its box', async () => {
    localStorage.setItem(
      'taiyaku.prefs.browse',
      JSON.stringify({ layout: 'table' }),
    )
    const host = await at('/series/7', 390)
    const box = need(host, '.table-scroll')
    expect(box.scrollWidth).toBeGreaterThan(box.clientWidth)
    expect(sideways()).toBe(0)
  })

  it('lays search out without sideways scroll', async () => {
    const host = await at('/?q=go-toubun', 390)
    expect(host.querySelector('.search-hits .grid')).not.toBeNull()
    expect(sideways()).toBe(0)
  })

  it('lays search out without sideways scroll, in a long-named library chosen in the sidebar', async () => {
    // The sidebar is what narrows a search (spec §2): its library's page is
    // the scope, and the box's placeholder carries the library's whole name.
    const name =
      'Go-Toubun no Hanayome - Full Color Edition [Digital] (Kodansha)'
    vi.mocked(library.status).mockResolvedValue({
      libraries: [
        { id: 1, name: 'Volumes', scanned: true },
        { id: 2, name, scanned: true },
      ],
      arrangement: topLevel(1, 2),
      restricted: false,
    })
    const host = await at('/', 390)
    await clickWithMouse(need(host, 'button.menu-button'))
    // Past the slide, so the press lands on the link and not where it was.
    const column = need(host, '#library-menu')
    await act(async () => {
      await Promise.all(column.getAnimations().map((a) => a.finished))
    })
    await clickWithMouse(need(column, 'a[href="/?library=2"]'))
    const box = need<HTMLInputElement>(host, 'input[type="search"]')
    expect(box.placeholder).toBe(`Search ${name}`)
    expect(sideways()).toBe(0)
    await act(async () => {
      await userEvent.fill(box, 'go-toubun')
    })
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 300))
    })
    expect(vi.mocked(library.search)).toHaveBeenLastCalledWith('go-toubun', {
      library: 2,
    })
    expect(host.querySelector('.search-hits .grid')).not.toBeNull()
    expect(sideways()).toBe(0)
  })
})

describe('the library chip row — O156', () => {
  for (const width of [1440, 390]) {
    it(`keeps its four buttons where they were at ${width} px`, async () => {
      const host = await at('/', width)
      const row = need(host, '.library-chips')
      const gap = Number.parseFloat(getComputedStyle(row).columnGap)
      const edges = row.getBoundingClientRect()
      const boxes = [...row.querySelectorAll('button')].map((b) =>
        b.getBoundingClientRect(),
      )
      expect(boxes).toHaveLength(4)
      const [all, multi, unread, added] = boxes
      // One line, the filters a column gap apart from the row's start, and
      // "Added" at the row's far end.
      expect(new Set(boxes.map((b) => Math.round(b.top))).size).toBe(1)
      expect(all.left).toBeCloseTo(edges.left, 0)
      expect(multi.left - all.right).toBeCloseTo(gap, 0)
      expect(unread.left - multi.right).toBeCloseTo(gap, 0)
      expect(added.right).toBeCloseTo(edges.right, 0)
    })
  }
})

describe('the skip link — O174', () => {
  for (const width of [1440, 390]) {
    it(`is the first Tab stop at ${width} px, drawn on screen, and Enter lands in main`, async () => {
      const host = await at('/', width)
      const link = need<HTMLAnchorElement>(host, '.skip-link')
      const main = need(host, 'main')
      // No fragment to start from, whichever case ran before: a link that
      // was followed rather than handled leaves `#content` in the frame's
      // URL, and following it again from there would change nothing.
      history.replaceState(
        null,
        '',
        window.location.pathname + window.location.search,
      )
      // A stop before the shell, so the first real Tab starts inside the
      // test's frame — a key pressed before anything in it has focus goes to
      // the frame around it.
      const before = document.createElement('button')
      before.textContent = 'before'
      document.body.prepend(before)
      try {
        before.focus()
        await userEvent.tab()
        expect(document.activeElement).toBe(link)
        // Out of the grid and the flow (`shell.css`), read here while it
        // has focus.
        expect(getComputedStyle(link).position).toBe('fixed')
        const box = link.getBoundingClientRect()
        expect(box.width).toBeGreaterThan(1)
        expect(box.left).toBeGreaterThanOrEqual(0)
        expect(box.top).toBeGreaterThanOrEqual(0)
        expect(box.right).toBeLessThanOrEqual(window.innerWidth)
        expect(box.bottom).toBeLessThanOrEqual(window.innerHeight)
        // Nothing drawn over it.
        expect(
          document.elementFromPoint(
            box.left + box.width / 2,
            box.top + box.height / 2,
          ),
        ).toBe(link)
        const url = window.location.href
        await act(async () => {
          await userEvent.keyboard('{Enter}')
        })
        expect(document.activeElement).toBe(main)
        expect(getComputedStyle(main).outlineStyle).toBe('none')
        expect(window.location.href).toBe(url)
        await userEvent.tab()
        // The next stop is `main`'s first, and `main` stops being focusable
        // the moment focus leaves it.
        expect(document.activeElement).toBe(
          main.querySelector('a[href], button, input, select, textarea'),
        )
        expect(main.hasAttribute('tabindex')).toBe(false)
      } finally {
        before.remove()
      }
    })
  }

  it('leaves a click on plain text in main where it was, not on main', async () => {
    // `/series/7` shows its title, a heading nobody can press.
    vi.mocked(library.oneSeries).mockResolvedValue(SERIES_PAGE)
    const host = await at('/series/7', 1440)
    const main = need(host, 'main')
    const title = need(host, 'main h1')
    await act(async () => {
      await userEvent.click(title)
    })
    // A focusable `main` would have taken this click's focus, and the next
    // Tab would have started from its top.
    expect(document.activeElement).not.toBe(main)
    expect(main.hasAttribute('tabindex')).toBe(false)
  })

  it('is not drawn until it has focus', async () => {
    const host = await at('/', 1440)
    const box = need(host, '.skip-link').getBoundingClientRect()
    expect(box.width).toBeLessThanOrEqual(1)
    expect(box.height).toBeLessThanOrEqual(1)
  })
})

/**
 * The Library view's heading row as the search box arrives. The box is drawn
 * once the status lands (`Library.tsx`'s `offered`), after the first paint,
 * so a row that grew to take it would move View and push everything under
 * it down on every cold load. A coarse pointer sizes both the box and View
 * differently (`base.css`, `shell.css`), so the row is measured under each.
 */
describe('the Library view’s heading row as the search box arrives', () => {
  // Coarse first at each width: the fine case's pointer check after it is
  // what shows the coarse rules were switched back.
  it.each([
    [1440, 'coarse'],
    [1440, 'fine'],
    [390, 'coarse'],
    [390, 'fine'],
  ] as const)(
    'stays put at %i px with a %s pointer',
    async (width, pointer) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      let land: (status: library.LibraryStatus) => void = () => {}
      vi.mocked(library.status).mockReturnValue(
        new Promise((resolve) => {
          land = resolve
        }),
      )
      // An empty grid lets the chips draw while the search box still waits
      // for status. A grid with rows would bring the box on its own.
      vi.mocked(library.grid).mockResolvedValue({ series: [], unfiled: [] })
      const host = await at('/', width)
      // THE POINTER THIS CASE NAMES, read from a coarse-pointer rule that is
      // not View's or the row's: More's 44 px floor.
      expect(getComputedStyle(need(host, '.account-button')).minHeight).toBe(
        pointer === 'coarse' ? '44px' : '0px',
      )
      const measure = () => ({
        head: need(host, '.page-head').getBoundingClientRect().height,
        view: need(host, '.view-button').getBoundingClientRect().top,
        chips: need(host, '.library-chips').getBoundingClientRect().top,
      })
      expect(host.querySelector(`#${SEARCH_BOX_ID}`)).toBeNull()
      // View is a finger's 44 px under a coarse pointer (spec 2026-09-17 §7.1).
      if (pointer === 'coarse') {
        expect(
          need(host, '.view-button').getBoundingClientRect().height,
        ).toBeGreaterThanOrEqual(44)
      }
      const before = measure()
      await act(async () => {
        land({
          libraries: [{ id: 1, name: 'Volumes', scanned: true }],
          arrangement: topLevel(1),
          restricted: false,
        })
      })
      need(host, `#${SEARCH_BOX_ID}`)
      expect(measure()).toEqual(before)
    },
  )
})

describe('a first Library draw', () => {
  it.each(['quick', 'slow'] as const)(
    'reveals a %s initial load without showing an empty shell first',
    async (speed) => {
      serveFeed({ ended: 0, libraries: [] })
      await page.viewport(1440, 844)
      const home = deferred<library.HomeLists>()
      vi.mocked(library.home).mockReturnValueOnce(home.promise)
      let host!: HTMLElement
      await act(async () => {
        host = mount(
          <MemoryRouter>
            <AppRoutes />
          </MemoryRouter>,
        )
      })
      expect(
        need(host, '.library').checkVisibility({ visibilityProperty: true }),
      ).toBe(false)

      if (speed === 'slow') {
        await settleUntil(
          'the visible loading message',
          () =>
            host.querySelector('main [role="status"]')?.checkVisibility({
              visibilityProperty: true,
            }) === true,
          2000,
        )
        expect(host.querySelector('.library-chips')).toBeNull()
      }
      await flush(() =>
        home.resolve({ continuing: CONTINUING, added: [], read: [] }),
      )
      await land()
      expect(
        need(host, '.library').checkVisibility({ visibilityProperty: true }),
      ).toBe(true)
      expect(need(host, '.continue').checkVisibility()).toBe(true)
      expect(need(host, '.library-chips').checkVisibility()).toBe(true)
      expect(need(host, 'main .grid').checkVisibility()).toBe(true)
    },
  )

  it('shows loading feedback if status is the only answer an empty Library still needs', async () => {
    serveFeed({ ended: 0, libraries: [] })
    const status = deferred<library.LibraryStatus>()
    vi.mocked(library.status).mockReturnValueOnce(status.promise)
    vi.mocked(library.grid).mockResolvedValueOnce({ series: [], unfiled: [] })
    let host!: HTMLElement
    await act(async () => {
      host = mount(
        <MemoryRouter>
          <AppRoutes />
        </MemoryRouter>,
      )
    })
    await settleUntil(
      'the visible loading message',
      () =>
        host.querySelector('main [role="status"]')?.checkVisibility({
          visibilityProperty: true,
        }) === true,
      1000,
    )
    expect(host.querySelector('.library-chips')).toBeNull()
    await flush(() =>
      status.resolve({
        libraries: [{ id: 1, name: 'Volumes', scanned: true }],
        arrangement: topLevel(1),
        restricted: false,
      }),
    )
    await land()
    expect(need(host, 'main .empty h2').textContent).toBe('Nothing to read yet')
  })
})

/** The library a read is narrowed to, where it names one. */
const libraryOf = (narrow?: library.Narrow) =>
  narrow !== undefined && 'library' in narrow ? narrow.library : undefined

describe('a first switch between Libraries', () => {
  it('opens a fast uncached Library without drawing loading feedback', async () => {
    serveFeed({ ended: 0, libraries: [] })
    vi.mocked(library.grid).mockImplementation(async (narrow) => ({
      series: libraryOf(narrow) === 1 ? [series(30, 'Destination', 1)] : SERIES,
      unfiled: [],
    }))
    const host = await at('/', 1440)
    await flush(() =>
      need<HTMLAnchorElement>(host, 'a[href="/?library=1"]').click(),
    )
    await land()
    expect(need(host, 'main .grid').textContent).toContain('Destination')
    expect(host.querySelector('.library-switch-loading')).toBeNull()
  })

  it('keeps the current selection and body until the destination can draw', async () => {
    serveFeed({ ended: 0, libraries: [] })
    const grid = deferred<library.Grid>()
    const home = deferred<library.HomeLists>()
    vi.mocked(library.grid)
      .mockClear()
      .mockImplementation((narrow) =>
        libraryOf(narrow) === 1
          ? grid.promise
          : Promise.resolve({ series: SERIES, unfiled: [] }),
      )
    vi.mocked(library.home)
      .mockClear()
      .mockImplementation((narrow) =>
        libraryOf(narrow) === 1
          ? home.promise
          : Promise.resolve({ continuing: CONTINUING, added: [], read: [] }),
      )
    const host = await at('/', 1440)
    const current = () =>
      host.querySelector('.sidebar a[aria-current="page"]')?.textContent
    const original = need(host, 'main .grid')
    const position = original.getBoundingClientRect().top
    await flush(() =>
      need<HTMLAnchorElement>(host, 'a[href="/?library=1"]').click(),
    )
    await land()
    expect(current()).toBe('Libraries')
    expect(host.querySelector('main .grid')).toBe(original)
    expect(host.querySelector('.continue')).not.toBeNull()
    expect(host.querySelector('.library-switch-loading')).toBeNull()
    await expect
      .element(page.getByText('Loading…', { exact: true }))
      .toBeVisible()
    expect(original.getBoundingClientRect().top).toBe(position)

    await flush(() => home.resolve({ continuing: [], added: [], read: [] }))
    await land()
    expect(current()).toBe('Libraries')
    expect(host.querySelector('main .grid')).toBe(original)

    await flush(() =>
      grid.resolve({ series: [series(30, 'Destination', 1)], unfiled: [] }),
    )
    await land()
    expect(current()).toBe('Volumes')
    expect(need(host, 'main .grid').textContent).toContain('Destination')
    expect(host.querySelector('.continue')).toBeNull()
    expect(host.querySelector('.library-switch-loading')).toBeNull()
    expect(
      vi
        .mocked(library.grid)
        .mock.calls.filter(([narrow]) => libraryOf(narrow) === 1),
    ).toEqual([[{ library: 1 }, expect.any(Function)]])
    expect(
      vi
        .mocked(library.home)
        .mock.calls.filter(([narrow]) => libraryOf(narrow) === 1),
    ).toEqual([[{ library: 1 }, expect.any(Function)]])
  })

  it('cancels a stalled Library switch with Escape and ignores its late answer', async () => {
    serveFeed({ ended: 0, libraries: [] })
    const grid = deferred<library.Grid>()
    vi.mocked(library.grid).mockImplementation((narrow) =>
      libraryOf(narrow) === 1
        ? grid.promise
        : Promise.resolve({ series: SERIES, unfiled: [] }),
    )
    const host = await at('/', 1440)
    const destination = need<HTMLAnchorElement>(host, 'a[href="/?library=1"]')
    const source = need(host, 'main .grid')
    await act(async () => {
      destination.focus()
      destination.click()
    })
    expect(destination.getAttribute('aria-busy')).toBe('true')
    await act(async () => userEvent.keyboard('{Escape}'))
    expect(destination.hasAttribute('aria-busy')).toBe(false)
    await flush(() => grid.resolve({ series: [], unfiled: [] }))
    await land()
    expect(host.querySelector('main .grid')).toBe(source)
    expect(need(host, '.sidebar a[aria-current="page"]').textContent).toBe(
      'Libraries',
    )
  })

  it('retries an Escape-cancelled Library switch before its first grid answers', async () => {
    serveFeed({ ended: 0, libraries: [] })
    const first = deferred<library.Grid>()
    const retry = deferred<library.Grid>()
    const requests = [first, retry]
    vi.mocked(library.grid).mockImplementation((narrow) => {
      if (libraryOf(narrow) !== 1)
        return Promise.resolve({ series: SERIES, unfiled: [] })
      const request = requests.shift()
      if (request === undefined) throw new Error('Unexpected extra request')
      return request.promise
    })
    const host = await at('/', 1440)
    const destination = need<HTMLAnchorElement>(host, 'a[href="/?library=1"]')
    await flush(() => destination.click())
    await act(async () => userEvent.keyboard('{Escape}'))
    expect(destination.hasAttribute('aria-busy')).toBe(false)

    await flush(() => destination.click())
    expect(requests).toHaveLength(0)
    await flush(() =>
      retry.resolve({ series: [series(30, 'Retried grid', 1)], unfiled: [] }),
    )
    await land()
    expect(need(host, '.sidebar a[aria-current="page"]').textContent).toBe(
      'Volumes',
    )
    expect(need(host, 'main .grid').textContent).toContain('Retried grid')

    await flush(() =>
      first.resolve({ series: [series(31, 'Abandoned grid', 1)], unfiled: [] }),
    )
    await land()
    expect(need(host, 'main .grid').textContent).toContain('Retried grid')
    expect(need(host, 'main .grid').textContent).not.toContain('Abandoned grid')
  })

  it('opens the latest choice even if it fails, and ignores the earlier answer', async () => {
    serveFeed({ ended: 0, libraries: [] })
    vi.mocked(library.status).mockResolvedValue({
      libraries: [
        { id: 1, name: 'Volumes', scanned: true },
        { id: 2, name: 'Comics', scanned: true },
      ],
      arrangement: topLevel(1, 2),
      restricted: false,
    })
    const earlier = deferred<library.Grid>()
    const latest = deferred<library.Grid>()
    vi.mocked(library.grid)
      .mockClear()
      .mockImplementation((narrow) => {
        if (libraryOf(narrow) === 1) return earlier.promise
        if (libraryOf(narrow) === 2) return latest.promise
        return Promise.resolve({ series: SERIES, unfiled: [] })
      })
    const host = await at('/', 1440)
    const choose = (id: number) =>
      flush(() =>
        need<HTMLAnchorElement>(host, `a[href="/?library=${id}"]`).click(),
      )
    const current = () =>
      host.querySelector('.sidebar a[aria-current="page"]')?.textContent

    await choose(1)
    await expect
      .element(page.getByText('Loading…', { exact: true }))
      .toBeVisible()
    await choose(2)
    expect(current()).toBe('Libraries')
    expect(need(host, 'a[href="/?library=1"]').hasAttribute('aria-busy')).toBe(
      false,
    )

    await flush(() => latest.reject(new Error('Could not read Comics')))
    await land()
    expect(current()).toBe('Comics')
    expect(need(host, 'main [role="alert"]').textContent).toBe(
      'Could not read Comics',
    )
    expect(
      vi
        .mocked(library.grid)
        .mock.calls.filter(([narrow]) => libraryOf(narrow) === 2),
    ).toEqual([[{ library: 2 }, expect.any(Function)]])

    await flush(() =>
      earlier.resolve({ series: [series(30, 'Earlier', 1)], unfiled: [] }),
    )
    await land()
    expect(current()).toBe('Comics')
    expect(need(host, 'main [role="alert"]').textContent).toBe(
      'Could not read Comics',
    )
  })

  it('does not push a destination after history has already moved', async () => {
    serveFeed({ ended: 0, libraries: [] })
    const grid = deferred<library.Grid>()
    vi.mocked(library.grid).mockImplementation((narrow) =>
      libraryOf(narrow) === 1
        ? grid.promise
        : Promise.resolve({ series: SERIES, unfiled: [] }),
    )
    const history = UNSAFE_createMemoryHistory()
    let host!: HTMLElement
    await act(async () => {
      // Keep the old location committed, as BrowserRouter can while the
      // history update's transition is still waiting for a commit.
      host = mount(
        <Router location={history.location} navigator={history}>
          <Shell>
            <Library />
          </Shell>
        </Router>,
      )
    })
    await land()
    await flush(() =>
      need<HTMLAnchorElement>(host, 'a[href="/?library=1"]').click(),
    )
    await land()
    expect(history.location.search).toBe('')

    history.push('/series/7')
    await flush(() => grid.resolve({ series: [], unfiled: [] }))
    await land()
    expect(history.location.pathname).toBe('/series/7')
  })

  it('keeps showing the source when a scan invalidates an unfinished switch', async () => {
    serveFeed({ ended: 0, libraries: [] })
    const before = deferred<library.Grid>()
    const after = deferred<library.Grid>()
    vi.mocked(library.grid)
      .mockResolvedValueOnce({ series: SERIES, unfiled: [] })
      .mockReturnValueOnce(before.promise)
      .mockReturnValueOnce(after.promise)
    const host = await at('/', 1440)
    const current = () =>
      host.querySelector('.sidebar a[aria-current="page"]')?.textContent
    await flush(() =>
      need<HTMLAnchorElement>(host, 'a[href="/?library=1"]').click(),
    )
    await land()
    await act(async () =>
      invalidate(gridRead({ library: 1 }), homeRead({ library: 1 })),
    )
    await flush(() => before.resolve({ series: [], unfiled: [] }))
    await land()
    expect(current()).toBe('Libraries')
    expect(need(host, 'main .grid').textContent).toContain(SERIES[0].title)

    await flush(() =>
      after.resolve({ series: [series(30, 'After scan', 1)], unfiled: [] }),
    )
    await land()
    expect(current()).toBe('Volumes')
    expect(need(host, 'main .grid').textContent).toContain('After scan')
  })
})

/**
 * The shell, signed in, on a route that matches every path: a link
 * followed inside it lands on a screen that still has the shell, so what
 * the shell does on arrival can be read. `screen` is what it draws in its
 * `<main>`, a line with nothing to press unless a case names a screen.
 */
async function shellAt(
  path: string,
  width: number,
  admin: boolean,
  screen: React.ReactNode = (
    <p className="plain">Nothing here can be pressed.</p>
  ),
  height = 844,
): Promise<HTMLElement> {
  await page.viewport(width, height)
  const who: Me = {
    user_id: 1,
    admin,
    can_download: false,
    can_stream: false,
    can_stamp: false,
  }
  let host: HTMLElement | undefined
  await act(async () => {
    host = mount(
      <MemoryRouter initialEntries={[path]}>
        <GateContext.Provider value={{ who, signOut: () => {} }}>
          <Routes>
            <Route path="*" element={<Shell>{screen}</Shell>} />
          </Routes>
        </GateContext.Provider>
      </MemoryRouter>,
    )
    host.style.height = '100%'
    await Promise.resolve()
    await Promise.resolve()
  })
  if (!host) throw new Error('nothing mounted')
  return host
}

/**
 * A real press and release at the middle of `el`. Each is its own `act`, so
 * whatever the press changes is drawn before the release lands, as it is
 * for a hand: a panel the press closed is gone from under the click.
 */
async function clickWithMouse(el: Element) {
  const box = el.getBoundingClientRect()
  await mouse.moveTo(box.left + box.width / 2, box.top + box.height / 2)
  await act(async () => {
    await mouse.press()
  })
  await act(async () => {
    await mouse.release()
  })
}

/**
 * Takes any lift off the wordmarks' names until the test ends, so a box read
 * after it is where the wordmark's row alone puts the name.
 */
function unliftNames() {
  const plain = document.createElement('style')
  plain.textContent =
    '.wordmark-name { position: static !important; translate: none !important; transform: none !important; margin: 0 !important; padding: 0 !important }'
  document.head.append(plain)
  onTestFinished(() => plain.remove())
}

/**
 * How far under its row's middle the middle of the line drawn by `el`'s
 * `pseudo` lies, and whether its transform moves it by whole pixels, so
 * that it paints on device rows; or the transform itself where that is not
 * a translation up or down alone. A `::before` is placed in `el` by its
 * `top` (`.group-collapse`), an `::after` centred by its flex row
 * (`.sidebar-heading`).
 */
function loweredBy(el: Element, pseudo: '::before' | '::after') {
  const style = getComputedStyle(el, pseudo)
  const m = new DOMMatrix(style.transform)
  const translation =
    m.is2D && m.a === 1 && m.b === 0 && m.c === 0 && m.d === 1 && m.e === 0
  if (!translation) return style.transform
  const placed =
    pseudo === '::before'
      ? Number.parseFloat(style.top) +
        Number.parseFloat(style.height) / 2 -
        el.getBoundingClientRect().height / 2
      : 0
  return {
    below: Math.round((placed + m.f) * 100) / 100,
    whole: Number.isInteger(m.f),
  }
}

/** The drawer in the phone layout, opened and past its slide. */
async function openDrawer(host: HTMLElement) {
  await clickWithMouse(need(host, 'button.menu-button'))
  const column = need(host, '#library-menu')
  await act(async () => {
    await Promise.all(column.getAnimations().map((a) => a.finished))
  })
}

/**
 * A real wheel over the open drawer until its column is at its end, where a
 * reader must turn it to reach More once the foot scrolls with the list,
 * read once the column is still (three frames with no change).
 */
async function wheelDrawerToEnd(host: HTMLElement) {
  const column = need(host, '#library-menu')
  const box = column.getBoundingClientRect()
  await mouse.moveTo(box.left + box.width / 2, box.top + box.height / 2)
  const end = () => column.scrollHeight - column.clientHeight
  for (let turn = 0; column.scrollTop < end() - 1 && turn < 20; turn++) {
    await mouse.wheel(Math.ceil(end() - column.scrollTop))
    let still = 0
    let was = column.scrollTop
    while (still < 3) {
      await aFrame()
      still = column.scrollTop === was ? still + 1 : 0
      was = column.scrollTop
    }
  }
  // The fixture tells: the wheel took the column to its end.
  expect(end() - column.scrollTop).toBeLessThanOrEqual(1)
}

/** Whether a press at the middle of `el`'s box lands on `el`. */
function hitsItself(el: Element): boolean {
  const box = el.getBoundingClientRect()
  return el.contains(
    document.elementFromPoint(
      box.left + box.width / 2,
      box.top + box.height / 2,
    ),
  )
}

/** A colour token as the browser resolves it, whichever scheme is in force. */
function tokenIn(host: HTMLElement, token: string): string {
  const probe = document.createElement('span')
  probe.style.color = `var(${token})`
  host.append(probe)
  const colour = getComputedStyle(probe).color
  probe.remove()
  return colour
}

/**
 * **The phone layout, narrow or short** (O305): the stylesheets, the drawer
 * and the cover lists turn on the one condition `phoneLayout.ts` writes, so
 * at each window here they agree. Each size is a pixel either side of one
 * bound, or inside a layout by one bound alone, a phone held sideways among
 * them.
 */
describe('the phone layout, narrow or short', () => {
  it.each([
    [899, 800, true],
    [900, 800, false],
    [1280, 499, true],
    [1280, 500, false],
    [956, 440, true],
    [440, 956, true],
    [1280, 800, false],
  ] as const)('agrees on the layout at %ix%i', async (width, height, phone) => {
    const host = await at('/', width, height)
    const root = document.documentElement
    const main = need(host, 'main')
    const fill = getComputedStyle(need(host, '.library')).getPropertyValue(
      '--tile-fill',
    )
    expect({
      query: matchMedia(PHONE_LAYOUT).matches,
      fill: fill.trim() === '1',
      bar: need(host, '.phone-bar').checkVisibility(),
      document:
        root.scrollHeight > root.clientHeight &&
        getComputedStyle(main).overflowY !== 'auto',
    }).toEqual({ query: phone, fill: phone, bar: phone, document: phone })
  })

  it.each([
    ['width', 899, 800, 900, 800],
    ['height', 1280, 499, 1280, 500],
    ['height, from a phone held sideways', 956, 440, 956, 800],
  ] as const)(
    'closes the drawer as the window leaves the phone layout by %s',
    async (_, width, height, toWidth, toHeight) => {
      const host = await at('/', width, height)
      const button = need(host, 'button.menu-button')
      await openDrawer(host)
      const open = () => ({
        expanded: button.getAttribute('aria-expanded'),
        drawer: host.querySelector('.library.menu-open') !== null,
      })
      // The fixture tells: the click opened the drawer.
      expect(open()).toEqual({ expanded: 'true', drawer: true })
      await act(async () => {
        await page.viewport(toWidth, toHeight)
        await new Promise((resolve) => {
          requestAnimationFrame(() => requestAnimationFrame(resolve))
        })
      })
      expect({
        sidebar: matchMedia(SIDEBAR_LAYOUT).matches,
        ...open(),
      }).toEqual({ sidebar: true, expanded: 'false', drawer: false })
    },
  )

  it('scrolls the document rather than <main>, and ☰ opens the drawer onto its first link, at 956×440', async () => {
    const host = await at('/', 956, 440)
    const main = need(host, 'main')
    window.scrollTo(0, 200)
    main.scrollTop = 200
    expect([Math.round(window.scrollY), main.scrollTop]).toEqual([200, 0])
    window.scrollTo(0, 0)
    await openDrawer(host)
    expect({
      expanded: need(host, 'button.menu-button').getAttribute('aria-expanded'),
      focused:
        document.activeElement === need(host, '#library-menu nav a[href]'),
    }).toEqual({ expanded: 'true', focused: true })
  })
})

/** More's panel, by the id its button controls. */
const panelOf = (host: HTMLElement) =>
  need(
    host,
    `[id="${need(host, 'button.account-button').getAttribute('aria-controls')}"]`,
  )

describe('More, with a real mouse and real keys — spec §1', () => {
  it('opens on a click, and a second click on the button closes it', async () => {
    const host = await shellAt('/', 1440, true)
    const button = need<HTMLButtonElement>(host, 'button.account-button')
    await clickWithMouse(button)
    expect(button.getAttribute('aria-expanded')).toBe('true')
    expect(panelOf(host).checkVisibility()).toBe(true)
    // The press lands on the button, which is outside the panel and inside
    // what the panel belongs to: it must not close the panel only for the
    // click to open it again.
    await clickWithMouse(button)
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(panelOf(host).checkVisibility()).toBe(false)
  })

  it('closes on a click outside it, on text nothing can focus', async () => {
    const host = await shellAt('/', 1440, true)
    const button = need<HTMLButtonElement>(host, 'button.account-button')
    await clickWithMouse(button)
    expect(button.getAttribute('aria-expanded')).toBe('true')
    // Plain text, so no focus moves: only the press can close it.
    await clickWithMouse(need(host, 'main .plain'))
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(panelOf(host).checkVisibility()).toBe(false)
  })

  it('follows a click on a link inside it, closes, and marks More there', async () => {
    const host = await shellAt('/', 1440, true)
    const button = need<HTMLButtonElement>(host, 'button.account-button')
    await clickWithMouse(button)
    await clickWithMouse(need(panelOf(host), 'a[href="/config"]'))
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(panelOf(host).checkVisibility()).toBe(false)
    expect(button.hasAttribute('data-here')).toBe(true)
    expect(getComputedStyle(need(button, '.account-name')).color).toBe(
      tokenIn(host, '--accent'),
    )
  })

  it('opens on Enter with focus left on the button, Tab enters the panel, and Escape there closes it', async () => {
    const host = await shellAt('/', 1440, true)
    const button = need<HTMLButtonElement>(host, 'button.account-button')
    // Inside the frame first: a key pressed before anything here has focus
    // goes to the frame around the test.
    await act(async () => button.focus())
    await act(async () => {
      await userEvent.keyboard('{Enter}')
    })
    expect(button.getAttribute('aria-expanded')).toBe('true')
    expect(document.activeElement).toBe(button)
    // The panel is drawn above the button and follows it in the document,
    // so the next stop is its first link.
    expect(panelOf(host).getBoundingClientRect().bottom).toBeLessThanOrEqual(
      button.getBoundingClientRect().top,
    )
    await act(async () => {
      await userEvent.keyboard('{Tab}')
    })
    expect(document.activeElement).toBe(
      need(panelOf(host), 'a[href="/proposals"]'),
    )
    await act(async () => {
      await userEvent.keyboard('{Escape}')
    })
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(panelOf(host).checkVisibility()).toBe(false)
    expect(document.activeElement).toBe(button)
  })

  // Following a link closes the panel, which hides the link that had focus:
  // left there, the next Tab would start again from the top of the document.
  it('gives focus back to the button after Enter on a link inside it', async () => {
    const host = await shellAt('/', 1440, true)
    const button = need<HTMLButtonElement>(host, 'button.account-button')
    // Inside the frame first: a key pressed before anything here has focus
    // goes to the frame around the test.
    await act(async () => button.focus())
    await act(async () => {
      await userEvent.keyboard('{Enter}')
    })
    await act(async () => {
      await userEvent.keyboard('{Tab}')
    })
    await act(async () => {
      await userEvent.keyboard('{Tab}')
    })
    expect(document.activeElement).toBe(
      need(panelOf(host), 'a[href="/config"]'),
    )
    await act(async () => {
      await userEvent.keyboard('{Enter}')
    })
    expect(button.hasAttribute('data-here')).toBe(true)
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(document.activeElement).toBe(button)
  })

  // Inside the phone drawer the navigation closes the drawer too, and the
  // drawer's own close sends focus to ☰, which is what opened it.
  it('leaves focus on ☰ after Enter on one of its links inside the drawer', async () => {
    const host = await shellAt('/', 390, true)
    const menu = need<HTMLButtonElement>(
      host,
      'button[aria-controls="library-menu"]',
    )
    await act(async () => menu.click())
    const button = need<HTMLButtonElement>(host, 'button.account-button')
    await act(async () => button.focus())
    await act(async () => {
      await userEvent.keyboard('{Enter}')
    })
    await act(async () => {
      await userEvent.keyboard('{Tab}')
    })
    await act(async () => {
      await userEvent.keyboard('{Tab}')
    })
    expect(document.activeElement).toBe(
      need(panelOf(host), 'a[href="/config"]'),
    )
    await act(async () => {
      await userEvent.keyboard('{Enter}')
    })
    expect(button.hasAttribute('data-here')).toBe(true)
    expect(menu.getAttribute('aria-expanded')).toBe('false')
    expect(document.activeElement).toBe(menu)
  })

  it('closes More and not the drawer on one Escape, and the drawer on the next', async () => {
    // `popover.ts`: one Escape closes the innermost thing open.
    const host = await shellAt('/', 390, true)
    const menu = need<HTMLButtonElement>(
      host,
      'button[aria-controls="library-menu"]',
    )
    await act(async () => menu.click())
    const button = need<HTMLButtonElement>(host, 'button.account-button')
    await act(async () => button.focus())
    await act(async () => {
      await userEvent.keyboard('{Enter}')
    })
    expect(button.getAttribute('aria-expanded')).toBe('true')
    await act(async () => {
      await userEvent.keyboard('{Escape}')
    })
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(menu.getAttribute('aria-expanded')).toBe('true')
    expect(document.activeElement).toBe(button)
    await act(async () => {
      await userEvent.keyboard('{Escape}')
    })
    expect(menu.getAttribute('aria-expanded')).toBe('false')
    expect(document.activeElement).toBe(menu)
  })

  /**
   * The panel opens upward over the build's label, which stands above More
   * (the user's ruling of 2026-10-27). Read by what the browser would hit at
   * a point: a panel clipped by the foot or the column, or painted under the
   * label, fails here though its box is where it should be.
   */
  it.each([1280, 390])(
    'draws its panel whole and over the label above it, and Escape or a click outside closes it, at %i px',
    async (width) => {
      const host = await shellAt('/', width, true)
      if (matchMedia(PHONE_LAYOUT).matches) await openDrawer(host)
      const button = need<HTMLButtonElement>(host, 'button.account-button')
      const label = need(host, '.version-label a')
      await clickWithMouse(button)
      expect(button.getAttribute('aria-expanded')).toBe('true')
      const panel = panelOf(host)
      const drawn = panel.getBoundingClientRect()
      expect(drawn.bottom).toBeLessThanOrEqual(
        button.getBoundingClientRect().top,
      )
      const hits = (x: number, y: number) =>
        panel.contains(document.elementFromPoint(x, y))
      expect([
        hits(drawn.left + 1, drawn.top + 1),
        hits(drawn.right - 1, drawn.top + 1),
        hits(drawn.left + 1, drawn.bottom - 1),
        hits(drawn.right - 1, drawn.bottom - 1),
      ]).toEqual([true, true, true, true])
      // A full window has room for all of it: nothing inside to scroll.
      expect(panel.scrollHeight).toBe(panel.clientHeight)
      const under = label.getBoundingClientRect()
      expect(
        hits(under.left + under.width / 2, under.top + under.height / 2),
      ).toBe(true)

      await act(async () => {
        await userEvent.keyboard('{Escape}')
      })
      expect(button.getAttribute('aria-expanded')).toBe('false')
      expect(document.activeElement).toBe(button)

      await clickWithMouse(button)
      expect(button.getAttribute('aria-expanded')).toBe('true')
      // Theme's legend: text nothing can focus, in the column at both widths.
      await clickWithMouse(need(host, '.theme-control legend'))
      expect(button.getAttribute('aria-expanded')).toBe('false')
      expect(panelOf(host).checkVisibility()).toBe(false)
    },
  )

  /**
   * A window too short for the panel above More, as a phone held on its
   * side can be: the column clips the panel at its top. So the panel is held
   * to the room above More and scrolls inside it, using all of that room,
   * and every entry can be brought into view and pressed, while More stays
   * clear of it and in view, also where the text is made larger while it is
   * open. Where the window shrinks, as a phone turned on its side does, or the
   * pointer turns coarse, which makes the rows their tallest, More stands
   * lower and the panel opens whole above it, every entry still within reach.
   */
  it.each([
    ['opened in it', 'opened', true],
    // The foot scrolls with the list on a short screen, so after these two
    // changes More stands lower in the drawer than the list's end puts it,
    // and the panel has the room to open whole (`held` false).
    ['shrunk to while it is open', 'shrunk', false],
    ['with the text made larger while it is open', 'larger text', true],
    // The one row red where only the column is observed: it guards the
    // observation of the foot and of More's own `nav`.
    [
      'with the pointer turned coarse while it is open',
      'coarse pointer',
      false,
    ],
  ] as const)(
    'holds its panel inside a short window %s, every entry within reach, in the drawer with a coarse pointer',
    async (_, form, held) => {
      if (form !== 'coarse pointer') onTestFinished(coarseRulesOn())
      const host = await shellAt('/', 390, true)
      if (form !== 'shrunk') await page.viewport(390, 280)
      await openDrawer(host)
      // A short window's foot follows the list, so More is at its end.
      if (form !== 'shrunk') await wheelDrawerToEnd(host)
      const button = need<HTMLButtonElement>(host, 'button.account-button')
      await clickWithMouse(button)
      if (form === 'shrunk') {
        await act(async () => {
          await page.viewport(390, 280)
        })
      }
      if (form === 'larger text') rootFontAt('20px')
      if (form === 'coarse pointer') onTestFinished(coarseRulesOn())
      // Two frames: a change of size is answered in the frame after it.
      await aFrame()
      await aFrame()
      expect(button.getAttribute('aria-expanded')).toBe('true')
      const panel = panelOf(host)
      const drawn = panel.getBoundingClientRect()
      const more = button.getBoundingClientRect()
      // Held to the column's top, past its padding, and no lower: it uses
      // the room it has, and what does not fit scrolls. Or whole below it.
      const column = need(host, '#library-menu')
      const top =
        column.getBoundingClientRect().top +
        Number.parseFloat(getComputedStyle(column).paddingTop)
      expect({
        inside: drawn.top >= top,
        held: drawn.top === top,
        scrolls: panel.scrollHeight > panel.clientHeight,
      }).toEqual({ inside: true, held, scrolls: held })
      expect(drawn.bottom).toBeLessThanOrEqual(more.top)
      expect(more.bottom).toBeLessThanOrEqual(
        column.getBoundingClientRect().top +
          column.clientTop +
          column.clientHeight,
      )
      expect(
        button.contains(
          document.elementFromPoint(
            more.left + more.width / 2,
            more.top + more.height / 2,
          ),
        ),
      ).toBe(true)
      const links = [...panel.querySelectorAll('a')]
      expect(links).toHaveLength(3)
      const reached = links.map((link) => {
        link.scrollIntoView({ block: 'nearest' })
        const box = link.getBoundingClientRect()
        return link.contains(
          document.elementFromPoint(
            box.left + box.width / 2,
            box.top + box.height / 2,
          ),
        )
      })
      expect(reached).toEqual([true, true, true])
      await clickWithMouse(need(panel, 'a[href="/account"]'))
      expect(button.hasAttribute('data-here')).toBe(true)
    },
  )

  /**
   * Tab and Shift+Tab scroll a short window's panel to the entry they reach,
   * and each is drawn with its whole focus ring: the panel's edges cut none
   * of it, at the foot of the list or at its head.
   */
  it('draws each entry’s whole focus ring as Tab and Shift+Tab scroll a short window’s panel to it, in the drawer with a coarse pointer', async () => {
    onTestFinished(coarseRulesOn())
    const host = await shellAt('/', 390, true)
    await page.viewport(390, 280)
    await openDrawer(host)
    // A short window's foot follows the list, so More is at its end.
    await wheelDrawerToEnd(host)
    const button = need<HTMLButtonElement>(host, 'button.account-button')
    // Inside the frame first: a key pressed before anything here has focus
    // goes to the frame around the test.
    await act(async () => button.focus())
    await act(async () => {
      await userEvent.keyboard('{Enter}')
    })
    const panel = panelOf(host)
    expect(panel.scrollHeight).toBeGreaterThan(panel.clientHeight)
    /** Where focus is, and whether the panel's scrollport cuts its ring. */
    const ring = () => {
      const at = document.activeElement
      if (!(at instanceof HTMLElement) || !panel.contains(at)) {
        return { at: at?.outerHTML.slice(0, 60) ?? 'nothing', cut: true }
      }
      const style = getComputedStyle(at)
      expect(style.outlineStyle).toBe('solid')
      const reach =
        Number.parseFloat(style.outlineOffset) +
        Number.parseFloat(style.outlineWidth)
      const box = at.getBoundingClientRect()
      const drawn = panel.getBoundingClientRect()
      const left = drawn.left + panel.clientLeft
      const top = drawn.top + panel.clientTop
      return {
        at: at.getAttribute('href'),
        cut:
          box.left - reach < left ||
          box.top - reach < top ||
          box.right + reach > left + panel.clientWidth ||
          box.bottom + reach > top + panel.clientHeight,
      }
    }
    const seen = []
    for (const shift of [false, false, false, true, true]) {
      await act(async () => {
        await userEvent.tab({ shift })
      })
      seen.push(ring())
    }
    expect(seen).toEqual([
      { at: '/proposals', cut: false },
      { at: '/config', cut: false },
      { at: '/account', cut: false },
      { at: '/config', cut: false },
      { at: '/proposals', cut: false },
    ])
  })

  it.each([
    ['/proposals', true],
    ['/config', true],
    ['/config/libraries', true],
    ['/account', true],
    ['/', false],
    ['/?library=1', false],
    ['/series/3', false],
  ])(
    'draws an administrator’s More in the accent on %s: %s',
    async (path, accent) => {
      const host = await shellAt(path, 1440, true)
      const name = getComputedStyle(
        need(host, 'button.account-button .account-name'),
      )
      expect(name.color === tokenIn(host, '--accent')).toBe(accent)
    },
  )

  it.each([
    ['/account', true],
    ['/', false],
    ['/proposals', true],
    ['/config', true],
  ])(
    'draws anyone else’s More in the accent on %s: %s',
    async (path, accent) => {
      const host = await shellAt(path, 1440, false)
      const name = getComputedStyle(
        need(host, 'a.account-button .account-name'),
      )
      expect(name.color === tokenIn(host, '--accent')).toBe(accent)
    },
  )
})

/**
 * **The drawer on a short screen** (O307, O309): the open drawer is the
 * sidebar column's 14rem, and under 500 px tall its foot follows the
 * navigation, which then has the whole drawer, and comes into view at the
 * end of the list. More stays within reach there: a reader wheels to it,
 * and a window turned short with its panel open brings it into view. Eight
 * libraries, which in a phone's rows make the navigation longer than a
 * phone held sideways is tall.
 */
describe('the drawer on a short screen', () => {
  beforeEach(() => {
    vi.mocked(library.status).mockResolvedValue({
      libraries: [
        'Artbooks',
        'Books',
        'Comics',
        'Light novels',
        'Magazines',
        'Raw',
        'Volumes',
        'Webtoons',
      ].map((name, i) => ({ id: i + 1, name, scanned: true })),
      arrangement: topLevel(1, 2, 3, 4, 5, 6, 7, 8),
      restricted: false,
    })
  })

  /** The part of the column it shows, inside its border. */
  const viewOf = (column: HTMLElement) => {
    const top = column.getBoundingClientRect().top + column.clientTop
    return { top, bottom: top + column.clientHeight }
  }

  /** Where the column's content begins, past its padding (the notch's). */
  const contentTop = (column: HTMLElement) =>
    column.getBoundingClientRect().top +
    Number.parseFloat(getComputedStyle(column).paddingTop)

  /** Scrolls `panel`, and nothing around it, until `el` is in its view. */
  const intoPanelView = (panel: HTMLElement, el: Element) => {
    const top = panel.getBoundingClientRect().top + panel.clientTop
    const bottom = top + panel.clientHeight
    const box = el.getBoundingClientRect()
    if (box.top < top) panel.scrollTop -= top - box.top
    else if (box.bottom > bottom) panel.scrollTop += box.bottom - bottom
  }

  it('draws the open drawer at the sidebar column’s 14rem, at 956×440', async () => {
    const host = await shellAt('/', 1280, true, undefined, 800)
    const column = need(host, '#library-menu')
    const content = () => {
      const style = getComputedStyle(column)
      return (
        column.clientWidth -
        Number.parseFloat(style.paddingLeft) -
        Number.parseFloat(style.paddingRight)
      )
    }
    // The fixture tells: the sidebar stands at 1280×800.
    expect(matchMedia(SIDEBAR_LAYOUT).matches).toBe(true)
    const beside = content()
    await act(async () => {
      await page.viewport(956, 440)
    })
    await aFrame()
    await aFrame()
    await openDrawer(host)
    expect({
      width: column.getBoundingClientRect().width,
      content: content(),
    }).toEqual({ width: 224, content: beside })
  })

  it.each([
    ['static', 956, 440],
    ['static', 899, 499],
    ['sticky', 899, 500],
    ['sticky', 440, 956],
    ['sticky', 1280, 800],
  ] as const)('sets the foot %s at %i×%i', async (position, width, height) => {
    const host = await shellAt('/', width, true, undefined, height)
    expect(getComputedStyle(need(host, '.sidebar-foot')).position).toBe(
      position,
    )
  })

  // A phone's coarse pointer, as a phone held sideways has: its rows, a
  // finger's 44 px, make the list longer than the drawer is tall, where a
  // fine pointer's leave More in view above the window's bottom.
  it('gives the navigation the whole drawer at 956×440', async () => {
    onTestFinished(coarseRulesOn())
    const host = await shellAt('/', 956, true, undefined, 440)
    await openDrawer(host)
    const column = need(host, '#library-menu')
    const foot = need(column, '.sidebar-foot')
    const links = [...column.querySelectorAll('.sidebar-libraries a')]
    // The fixture tells: every library listed, the drawer at its top, and
    // more in it than it shows.
    expect(links).toHaveLength(8)
    expect(column.scrollTop).toBe(0)
    expect(column.scrollHeight).toBeGreaterThan(column.clientHeight)
    const view = viewOf(column)
    /** The library links wholly inside the column's view, clear of the foot. */
    const shown = () => {
      const clear = Math.min(view.bottom, foot.getBoundingClientRect().top)
      return links.filter((link) => {
        const box = link.getBoundingClientRect()
        return box.top >= view.top && box.bottom <= clear
      }).length
    }
    expect(foot.getBoundingClientRect().top).toBeGreaterThanOrEqual(view.bottom)
    const drawn = shown()
    // The control: the foot as a taller screen's, sticky at the bottom.
    foot.style.position = 'sticky'
    expect(drawn).toBeGreaterThan(shown())
  })

  it.each(['fine', 'coarse'] as const)(
    'opens More’s panel whole at the end of the drawer at 956×440, %s pointer',
    async (pointer) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      const host = await shellAt('/', 956, true, undefined, 440)
      await openDrawer(host)
      await wheelDrawerToEnd(host)
      const button = need(host, 'button.account-button')
      await clickWithMouse(button)
      expect(button.getAttribute('aria-expanded')).toBe('true')
      const column = need(host, '#library-menu')
      const panel = panelOf(host)
      const drawn = panel.getBoundingClientRect()
      const links = [...panel.querySelectorAll('a')]
      expect(links).toHaveLength(3)
      expect({
        top: drawn.top >= contentTop(column),
        bottom: drawn.bottom <= button.getBoundingClientRect().top,
        whole: panel.scrollHeight <= panel.clientHeight,
        links: links.map(hitsItself),
      }).toEqual({
        top: true,
        bottom: true,
        whole: true,
        links: [true, true, true],
      })
    },
  )

  // A phone's coarse pointer, for the reason "gives the navigation the whole
  // drawer" gives.
  it('keeps More and its panel within reach when a phone turns sideways with them open', async () => {
    onTestFinished(coarseRulesOn())
    const host = await shellAt('/', 440, true, undefined, 956)
    await openDrawer(host)
    const button = need(host, 'button.account-button')
    await clickWithMouse(button)
    await act(async () => {
      await page.viewport(956, 440)
    })
    // Two frames: a change of size is answered in the frame after it.
    await aFrame()
    await aFrame()
    const column = need(host, '#library-menu')
    const panel = panelOf(host)
    // The fixture tells: the drawer and the panel are still open, and the
    // foot now follows the navigation.
    expect({
      drawer: host.querySelector('.library.menu-open') !== null,
      panel: button.getAttribute('aria-expanded'),
      foot: getComputedStyle(need(column, '.sidebar-foot')).position,
    }).toEqual({ drawer: true, panel: 'true', foot: 'static' })
    const links = [...panel.querySelectorAll('a')]
    expect(links).toHaveLength(3)
    expect({
      more: hitsItself(button),
      top: panel.getBoundingClientRect().top >= contentTop(column),
      links: links.map((link) => {
        intoPanelView(panel, link)
        return hitsItself(link)
      }),
    }).toEqual({ more: true, top: true, links: [true, true, true] })
  })

  // More is brought back by scrolling the drawer alone: the page under the
  // drawer stays where the reader left it, mid-page, and the phone bar with
  // it. A window shortened with the panel open leaves More below the
  // drawer's view, which is what makes the hold scroll.
  it('brings More back into a shortened drawer without scrolling the page under it', async () => {
    onTestFinished(coarseRulesOn())
    const host = await shellAt(
      '/',
      956,
      true,
      <div style={{ blockSize: '4000px' }} />,
      440,
    )
    await wheeledTo(host, 1500)
    // ☰ by key, focused without a scroll: the wheel may have carried the
    // bar out of view, and the page must stay where the wheel left it.
    const menu = need<HTMLButtonElement>(host, 'button.menu-button')
    await act(async () => menu.focus({ preventScroll: true }))
    await act(async () => {
      await userEvent.keyboard('{Enter}')
    })
    const column = need(host, '#library-menu')
    await act(async () => {
      await Promise.all(column.getAnimations().map((a) => a.finished))
    })
    await wheelDrawerToEnd(host)
    const button = need(host, 'button.account-button')
    const y = window.scrollY
    // The fixture tells: the page is mid-page, the drawer open, and a window
    // 300 px tall leaves More below the drawer's view.
    expect(y).toBeGreaterThan(1000)
    expect(host.querySelector('.library.menu-open')).not.toBeNull()
    expect(button.getBoundingClientRect().bottom).toBeGreaterThan(300)
    await clickWithMouse(button)
    const pressed = window.scrollY
    await act(async () => {
      await page.viewport(956, 300)
    })
    // Two frames: a change of size is answered in the frame after it.
    await aFrame()
    await aFrame()
    // `closeTo(y, 0)`: within half a pixel of where the wheel left it.
    expect({
      panel: button.getAttribute('aria-expanded'),
      pressed,
      shortened: window.scrollY,
      more: button.getBoundingClientRect().bottom <= viewOf(column).bottom,
    }).toEqual({
      panel: 'true',
      pressed: expect.closeTo(y, 0),
      shortened: expect.closeTo(y, 0),
      more: true,
    })
  })
})

describe('View, with a real mouse and real keys — spec §2', () => {
  beforeEach(() => {
    vi.mocked(library.oneSeries).mockResolvedValue(SERIES_PAGE)
  })

  const panelOf = (host: HTMLElement) =>
    need(
      host,
      `[id="${need(host, 'button.view-button').getAttribute('aria-controls')}"]`,
    )

  it('opens on Enter with focus left on the button, Tab enters the panel, and Escape closes it from there or from the button', async () => {
    const host = await at('/series/7', 1440)
    const button = need<HTMLButtonElement>(host, 'button.view-button')
    // Inside the frame first: a key pressed before anything here has focus
    // goes to the frame around the test.
    await act(async () => button.focus())
    await act(async () => {
      await userEvent.keyboard('{Enter}')
    })
    expect(button.getAttribute('aria-expanded')).toBe('true')
    expect(document.activeElement).toBe(button)
    // The panel is drawn below the button and follows it in the document,
    // so the next stop is its first control, Layout.
    expect(panelOf(host).getBoundingClientRect().top).toBeGreaterThanOrEqual(
      button.getBoundingClientRect().bottom,
    )
    await act(async () => {
      await userEvent.keyboard('{Tab}')
    })
    expect(document.activeElement).toBe(need(panelOf(host), 'select'))
    await act(async () => {
      await userEvent.keyboard('{Escape}')
    })
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(panelOf(host).checkVisibility()).toBe(false)
    expect(document.activeElement).toBe(button)
    await act(async () => {
      await userEvent.keyboard('{Enter}')
    })
    expect(button.getAttribute('aria-expanded')).toBe('true')
    await act(async () => {
      await userEvent.keyboard('{Escape}')
    })
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(document.activeElement).toBe(button)
  })

  it('closes on a click outside it, on text nothing can focus, and not on one inside it', async () => {
    const host = await at('/series/7', 1440)
    const button = need<HTMLButtonElement>(host, 'button.view-button')
    await clickWithMouse(button)
    expect(button.getAttribute('aria-expanded')).toBe('true')
    // The panel's own padding, where no control is: inside, so it stays.
    const box = panelOf(host).getBoundingClientRect()
    await mouse.moveTo(box.left + 4, box.top + 4)
    await act(async () => {
      await mouse.press()
    })
    await act(async () => {
      await mouse.release()
    })
    expect(button.getAttribute('aria-expanded')).toBe('true')
    expect(panelOf(host).checkVisibility()).toBe(true)
    // The series title, plain text, so no focus moves: only the press can
    // close it.
    await clickWithMouse(need(host, '.page-head h1'))
    expect(button.getAttribute('aria-expanded')).toBe('false')
    expect(panelOf(host).checkVisibility()).toBe(false)
  })
})

/**
 * The build's label above More — spec §4. `VersionLabel.test.tsx` pins what
 * it says and where it is current; this is what a browser draws of that:
 * its colour, the line it holds before the answer, and a real press on it
 * inside the drawer.
 */
describe('the build’s label', () => {
  it('is followed from the drawer with a real press, which closes it as a library link does', async () => {
    const host = await shellAt('/', 390, false)
    const menu = need<HTMLButtonElement>(host, 'button.menu-button')
    await clickWithMouse(menu)
    // Past the slide, so the press lands on the link and not where it was.
    const column = need(host, '#library-menu')
    await act(async () => {
      await Promise.all(column.getAnimations().map((a) => a.finished))
    })
    const label = need<HTMLAnchorElement>(column, '.version-label a')
    expect(label.checkVisibility()).toBe(true)
    await clickWithMouse(label)
    expect(label.getAttribute('aria-current')).toBe('page')
    expect(menu.getAttribute('aria-expanded')).toBe('false')
  })

  it.each([
    ['/about', true],
    ['/about/licence', true],
    ['/', false],
    ['/account', false],
  ])('draws the label in the accent on %s: %s', async (path, accent) => {
    const host = await shellAt(path, 1440, false)
    const label = getComputedStyle(need(host, '.version-label a'))
    expect(label.color === tokenIn(host, '--accent')).toBe(accent)
  })

  it('is muted text at the 14px floor where it is not current', async () => {
    const host = await shellAt('/', 1440, false)
    const label = getComputedStyle(need(host, '.version-label a'))
    expect(label.color).toBe(tokenIn(host, '--muted'))
    expect(label.fontSize).toBe('14px')
  })

  // Coarse first at each width: the fine case's pointer check after it is
  // what shows the coarse rules were switched back.
  it.each([
    [1440, 'coarse'],
    [1440, 'fine'],
    [390, 'coarse'],
  ] as const)(
    'holds its line at %i px with a %s pointer, so the foot does not move as the answer lands',
    async (width, pointer) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      const answer = deferred<aboutApi.About>()
      vi.mocked(aboutApi.about).mockReturnValue(answer.promise)
      const host = await shellAt('/', width, false)
      // THE POINTER THIS CASE NAMES, read from a coarse-pointer rule that is
      // not the label's: More's 44 px floor.
      expect(getComputedStyle(need(host, '.account-button')).minHeight).toBe(
        pointer === 'coarse' ? '44px' : '0px',
      )
      if (matchMedia(PHONE_LAYOUT).matches) {
        await clickWithMouse(need(host, 'button.menu-button'))
        const column = need(host, '#library-menu')
        await act(async () => {
          await Promise.all(column.getAnimations().map((a) => a.finished))
        })
      }
      const measure = () => ({
        foot: need(host, '.sidebar-foot').getBoundingClientRect().height,
        more: need(host, '.account-button').getBoundingClientRect().top,
      })
      expect(host.querySelector('.version-label a')).toBeNull()
      const before = measure()
      await act(async () => {
        answer.resolve(ABOUT)
      })
      const link = need(host, '.version-label a')
      expect(measure()).toEqual(before)
      // A finger's row under a coarse pointer (spec 2026-09-17 §7.1).
      if (pointer === 'coarse') {
        expect(link.getBoundingClientRect().height).toBeGreaterThanOrEqual(44)
      }
    },
  )
})

/**
 * The sidebar's foot reads the build's label, then More, then Theme (the
 * user's ruling of 2026-10-27). A browser draws a hovered link's address
 * over the window's bottom-left corner, so Theme, which holds no link, takes
 * that corner, and the label and More stand above it. In both of More's
 * shapes: an administrator's button and anyone else's link.
 */
describe('the sidebar’s foot', () => {
  const footOf = (host: HTMLElement) => {
    const foot = need(host, '#library-menu .sidebar-foot')
    return {
      foot,
      label: need(foot, '.version-label'),
      more: need(foot, '.account-button'),
      theme: need(foot, '.theme-control'),
    }
  }

  const SHAPES = [
    [1280, true],
    [1280, false],
    [390, true],
    [390, false],
  ] as const

  it.each(SHAPES)(
    'draws the label, More, then Theme in the window’s bottom corner, at %i px (admin: %s)',
    async (width, admin) => {
      const host = await shellAt('/', width, admin)
      if (matchMedia(PHONE_LAYOUT).matches) await openDrawer(host)
      const { foot, label, more, theme } = footOf(host)
      expect(need(label, 'a').checkVisibility()).toBe(true)
      const box = (el: Element) => el.getBoundingClientRect()
      expect(box(label).bottom).toBeLessThanOrEqual(box(more).top)
      expect(box(more).bottom).toBeLessThanOrEqual(box(theme).top)
      const padding = Number.parseFloat(getComputedStyle(foot).paddingBottom)
      expect(box(theme).bottom).toBe(box(foot).bottom - padding)
      expect(box(foot).bottom).toBe(window.innerHeight)
    },
  )

  it.each(SHAPES)(
    'takes Tab from the navigation to the label, More, then Theme, at %i px (admin: %s)',
    async (width, admin) => {
      const host = await shellAt('/', width, admin)
      if (matchMedia(PHONE_LAYOUT).matches) await openDrawer(host)
      const { label, more, theme } = footOf(host)
      const stops = new Map<Element, string>([
        [need(label, 'a'), 'the label'],
        [more, 'More'],
        [need(theme, 'input:checked'), 'Theme'],
      ])
      const links = need(host, 'nav.sidebar').querySelectorAll('a[href]')
      const last = links[links.length - 1]
      if (!(last instanceof HTMLElement)) throw new Error('no sidebar link')
      // Inside the frame first: a key pressed before anything here has focus
      // goes to the frame around the test.
      await act(async () => last.focus())
      const reached: string[] = []
      for (let i = 0; i < 3; i++) {
        await userEvent.tab()
        const at = document.activeElement
        reached.push(
          (at && stops.get(at)) ?? at?.outerHTML.slice(0, 60) ?? 'nothing',
        )
      }
      expect(reached).toEqual(['the label', 'More', 'Theme'])
    },
  )
})

/**
 * A library group's heading in the sidebar (`Sidebar.tsx`): its rule is the
 * button that collapses it, a row's height at least, running to the column's
 * edge, and a press on it moves nothing above the group.
 */
describe('a library group in the sidebar', () => {
  beforeEach(() => {
    vi.mocked(library.status).mockResolvedValue({
      libraries: [
        { id: 1, name: 'Volumes', scanned: true },
        { id: 2, name: 'Raw', scanned: true },
        { id: 3, name: 'Comics', scanned: true },
        { id: 4, name: 'Light novels', scanned: true },
      ],
      arrangement: [
        { kind: 'library', id: 3 },
        { kind: 'group', id: 7, name: 'Manga', libraries: [1, 2] },
        { kind: 'group', id: 8, name: 'Ebooks', libraries: [4] },
      ],
      restricted: false,
    })
  })

  it.each(['fine', 'coarse'] as const)(
    'draws its rule as a %s pointer’s row to the column’s edge, and a press moves nothing above it',
    async (pointer) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      const host = await shellAt('/', 1280, false, undefined, 800)
      // The faces' arrival moves the rows; only the press is measured.
      await document.fonts.ready
      const nav = need(host, 'nav.sidebar')
      const button = need<HTMLButtonElement>(
        nav,
        'button[aria-label="Manga libraries"]',
      )
      const box = button.getBoundingClientRect()
      expect(box.height).toBeGreaterThanOrEqual(pointer === 'coarse' ? 44 : 24)
      expect(box.right).toBeCloseTo(
        nav.getBoundingClientRect().right -
          Number.parseFloat(getComputedStyle(nav).paddingRight),
        1,
      )
      const libraries = need(nav, 'h2.sidebar-heading')
      const line = () => {
        const style = getComputedStyle(button, '::before')
        return [style.height, style.backgroundColor]
      }
      const rule = getComputedStyle(libraries, '::after').backgroundColor
      expect(line()).toEqual(['1px', rule])
      const above = [
        libraries,
        need(nav, 'a[href="/?library=3"]'),
        need(nav, 'a[href="/?group=7"]'),
        button,
      ]
      const where = () => above.map((el) => el.getBoundingClientRect().toJSON())
      const before = where()
      const ebooks = need(nav, 'button[aria-label="Ebooks libraries"]')
      const below = ebooks.getBoundingClientRect().top
      await clickWithMouse(button)
      expect(button.getAttribute('aria-expanded')).toBe('false')
      expect(line()).toEqual(['2px', rule])
      expect(where()).toEqual(before)
      // The control: the group's libraries went, so the group after it rose.
      expect(ebooks.getBoundingClientRect().top).toBeLessThan(below)
      await mouse.moveTo(box.left + box.width / 2, 790)
      expect(line()).toEqual(['1px', rule])
    },
  )

  it('names each group’s heading for the group alone', async () => {
    const host = await shellAt('/', 1280, false, undefined, 800)
    const nav = need(host, 'nav.sidebar')
    const named = (name: string) =>
      page.getByRole('heading', { name, exact: true }).elements()
    expect(named('Manga')).toEqual([
      need(nav, 'a[href="/?group=7"]').closest('h3'),
    ])
    expect(named('Ebooks')).toEqual([
      need(nav, 'a[href="/?group=8"]').closest('h3'),
    ])
  })

  /**
   * Names that fill the row or pass its end, one of them with nowhere to
   * break: each wraps, and leaves its rule a pointer's room.
   */
  it.each([
    ['fine', 24],
    ['coarse', 44],
  ] as const)(
    'leaves a group of any name a rule a %s pointer can press, %i px each way',
    async (pointer, least) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      const names = [
        'Manga',
        'Light novels and poetry',
        'Books I have not read yet',
        'x'.repeat(40),
        '日本語のライトノベルと文学',
        'Last',
      ]
      vi.mocked(library.status).mockResolvedValue({
        libraries: names.map((_, i) => ({
          id: i + 1,
          name: `Library ${i + 1}`,
          scanned: true,
        })),
        arrangement: names.map((name, i) => ({
          kind: 'group',
          id: i + 1,
          name,
          libraries: [i + 1],
        })),
        restricted: false,
      })
      const host = await shellAt('/', 1280, false, undefined, 1400)
      await document.fonts.ready
      const nav = need(host, 'nav.sidebar')
      const edge =
        nav.getBoundingClientRect().right -
        Number.parseFloat(getComputedStyle(nav).paddingRight)
      const groups = [...nav.querySelectorAll('li.sidebar-group')].map(
        (group) => ({
          group,
          heading: need(group, 'h3'),
          link: need(group, 'h3 a'),
          button: need(group, 'button'),
        }),
      )
      expect(groups.map(({ link }) => link.textContent)).toEqual(names)
      for (const { link, button } of groups) {
        const name = link.textContent ?? ''
        const box = button.getBoundingClientRect()
        expect(box.width, name).toBeGreaterThanOrEqual(least)
        expect(box.height, name).toBeGreaterThanOrEqual(least)
        expect(box.right, name).toBeCloseTo(edge, 1)
        expect(link.getBoundingClientRect().right, name).toBeLessThan(box.left)
        expect(loweredBy(button, '::before'), name).toEqual({
          below: 3,
          whole: true,
        })
      }
      expect(nav.scrollWidth).toBe(nav.clientWidth)
      const lines = groups.map(({ link }) => {
        const words = document.createRange()
        words.selectNodeContents(link)
        return new Set([...words.getClientRects()].map((r) => r.top)).size
      })
      // The fixture tells: the first and last names take one line, and the
      // others more.
      expect(lines.map((count) => count > 1)).toEqual([
        false,
        true,
        true,
        true,
        true,
        false,
      ])
      // Each collapsed in turn: its heading and all above it stay, and the
      // group under it rises to the same place under it whatever its name.
      const tops = () =>
        groups.flatMap(({ heading }) => {
          const { top, bottom } = heading.getBoundingClientRect()
          return [top, bottom]
        })
      const under: number[] = []
      for (const [n, { button, group }] of groups.slice(0, -1).entries()) {
        const before = tops()
        await clickWithMouse(button)
        expect(group.querySelector('ul')).toBeNull()
        const after = tops()
        expect(after.slice(0, 2 * n + 2), names[n]).toEqual(
          before.slice(0, 2 * n + 2),
        )
        under.push(after[2 * n + 2] - after[2 * n + 1])
      }
      for (const room of under) expect(room).toBeCloseTo(under[0], 1)
      expect(under[0]).toBeGreaterThan(0)
    },
  )

  // The browser's 16 px root: `--text-h3` is 20 px, `--text-body` 16 and
  // `--text-ui` 14.
  it('sets the Libraries heading over a group’s, a group’s over a library’s name, and Theme at the UI size', async () => {
    const host = await shellAt('/', 1280, false, undefined, 800)
    expect(
      [
        'nav.sidebar > h2.sidebar-heading',
        'li.sidebar-group > h3.sidebar-heading',
        'li.sidebar-group a[href="/?library=1"]',
        'nav.sidebar > ul > li > a[href="/?library=3"]',
        'legend.sidebar-heading',
      ].map((selector) => getComputedStyle(need(host, selector)).fontSize),
    ).toEqual(['20px', '18px', '16px', '16px', '14px'])
  })

  /**
   * A group's libraries stand `--space-2` in from its heading, on every
   * line of a name that wraps, and a library in no group stands flush with
   * the headings, before a group or after one. The indent is the link's own,
   * so a press in it opens the library.
   */
  it.each(['fine', 'coarse'] as const)(
    'sets a group’s libraries in from its heading, and no other library (%s pointer)',
    async (pointer) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      vi.mocked(library.status).mockResolvedValue({
        libraries: [
          { id: 1, name: 'Volumes', scanned: true },
          {
            id: 2,
            name: 'Originals from every source, sorted by series',
            scanned: true,
          },
          { id: 3, name: 'Comics', scanned: true },
          { id: 4, name: 'Poetry', scanned: true },
        ],
        arrangement: [
          { kind: 'library', id: 3 },
          { kind: 'group', id: 7, name: 'Manga', libraries: [1, 2] },
          { kind: 'library', id: 4 },
        ],
        restricted: false,
      })
      const host = await shellAt('/', 1280, false, undefined, 800)
      await document.fonts.ready
      const nav = need(host, 'nav.sidebar')
      const edge =
        nav.getBoundingClientRect().left +
        Number.parseFloat(getComputedStyle(nav).paddingLeft)
      /** Where each line of a link's words starts, from the list's edge. */
      const starts = (href: string) => {
        const words = document.createRange()
        words.selectNodeContents(need(nav, `a[href="${href}"]`))
        return [...words.getClientRects()].map(
          (line) => Math.round((line.left - edge) * 100) / 100,
        )
      }
      const wrapped = starts('/?library=2')
      // The fixture tells: the long name takes more than one line, and the
      // last library follows the group.
      expect(wrapped.length).toBeGreaterThan(1)
      expect(need(nav, 'a[href="/?library=4"]').closest('li')?.className).toBe(
        'after-group',
      )
      expect({
        heading: starts('/?group=7'),
        before: starts('/?library=3'),
        after: starts('/?library=4'),
        grouped: starts('/?library=1'),
        wrapped,
      }).toEqual({
        heading: [0],
        before: [0],
        after: [0],
        grouped: [8],
        wrapped: wrapped.map(() => 8),
      })
      /** What a press half way into the indent lands on, on each line. */
      const pressed = (href: string) => {
        const link = need(nav, `a[href="${href}"]`)
        const words = document.createRange()
        words.selectNodeContents(link)
        return [...words.getClientRects()].map(
          (line) =>
            document
              .elementFromPoint(edge + 4, line.top + line.height / 2)
              ?.closest('a') === link,
        )
      }
      expect({
        grouped: pressed('/?library=1'),
        wrapped: pressed('/?library=2'),
      }).toEqual({ grouped: [true], wrapped: wrapped.map(() => true) })
    },
  )

  /**
   * From a group's heading to its first library is the step from one
   * library to the next: rows a fine pointer's line or a finger's 44 px, the
   * list's gap apart, with `--space-2` more room above a group (`--space-3`
   * under a coarse pointer), and the Libraries heading one step over the
   * first row, middle to middle. At a fine pointer a group's words stand on
   * a library row's baseline; a coarse pointer centres each row's words.
   */
  it.each([
    ['fine', 24, 8],
    ['coarse', 44, 12],
  ] as const)(
    'steps from a group’s heading to its first library as from one library to the next (%s pointer, %i px rows, %i px more above a group)',
    async (pointer, row, room) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      const host = await shellAt('/', 1280, false, undefined, 800)
      await document.fonts.ready
      const nav = need(host, 'nav.sidebar')
      const link = (href: string) => need(nav, `a[href="${href}"]`)
      const rowOf = (href: string) => {
        const found = link(href).closest(href.includes('group') ? 'h3' : 'li')
        if (!found) throw new Error(`no row for ${href}`)
        return found.getBoundingClientRect()
      }
      const [above, heading, first, second] = [
        '/?library=3',
        '/?group=7',
        '/?library=1',
        '/?library=2',
      ].map(rowOf)
      const under = first.top - heading.bottom
      const between = second.top - first.bottom
      const middle = (box: DOMRect) => (box.top + box.bottom) / 2
      const libraries = need(nav, 'h2.sidebar-heading').getBoundingClientRect()
      const baselines = ['/?group=7', '/?library=1', '/?library=2'].map(
        (href) => inkOf(link(href)).baseline,
      )
      const steps = [baselines[1] - baselines[0], baselines[2] - baselines[1]]
      // Even within a twentieth of a pixel: each row lies on the layout's
      // 1/64 px grid.
      const apart = (one: number, other: number) =>
        Math.abs(one - other) < 0.05 ? 0 : one - other
      expect({
        rows: [heading.height, first.height, second.height],
        gap: apart(under, between),
        room: apart(heading.top - above.bottom - under, room),
        libraries: apart(
          middle(above) - middle(libraries),
          middle(second) - middle(first),
        ),
        words: pointer === 'fine' ? apart(steps[0], steps[1]) : 'centred',
      }).toEqual({
        rows: [row, row, row],
        gap: 0,
        room: 0,
        libraries: 0,
        words: pointer === 'fine' ? 0 : 'centred',
      })
      // The fixture tells: the libraries stand apart.
      expect(between).toBeGreaterThan(0)
    },
  )

  /**
   * A library in no group drawn after a group stands under a plain rule, in
   * the room a group takes above it, and the rule lies about midway between
   * the words above and below it: within a pixel and a half of halfway
   * between the middles of their letters, names here with no descender.
   */
  it.each(['fine', 'coarse'] as const)(
    'rules off a library after a group in a group’s room, about midway between the words (%s pointer)',
    async (pointer) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      vi.mocked(library.status).mockResolvedValue({
        libraries: [
          { id: 1, name: 'Volumes', scanned: true },
          { id: 2, name: 'Raw', scanned: true },
          { id: 3, name: 'Comics', scanned: true },
          { id: 4, name: 'Light novels', scanned: true },
        ],
        arrangement: [
          { kind: 'group', id: 7, name: 'Manga', libraries: [1, 2] },
          { kind: 'library', id: 3 },
          { kind: 'group', id: 8, name: 'Ebooks', libraries: [4] },
        ],
        restricted: false,
      })
      const host = await shellAt('/', 1280, false, undefined, 800)
      await document.fonts.ready
      const nav = need(host, 'nav.sidebar')
      const link = (href: string) => need(nav, `a[href="${href}"]`)
      const raw = link('/?library=2')
      const comics = link('/?library=3')
      const ruled = comics.closest('li')
      const rawRow = raw.closest('li')
      const ebooks = link('/?group=8').closest('h3')
      if (!ruled || !rawRow || !ebooks) throw new Error('a row is missing')
      // The fixture tells: the rule is drawn, 1 px in the headings' line.
      const edge = getComputedStyle(ruled)
      expect([
        ruled.className,
        edge.borderTopWidth,
        edge.borderTopColor,
      ]).toEqual([
        'after-group',
        '1px',
        getComputedStyle(need(nav, 'h2.sidebar-heading'), '::after')
          .backgroundColor,
      ])
      const groupRoom =
        ebooks.getBoundingClientRect().top -
        ruled.getBoundingClientRect().bottom
      const room =
        comics.getBoundingClientRect().top -
        rawRow.getBoundingClientRect().bottom
      const rule = ruled.getBoundingClientRect().top + 0.5
      const letters = (el: Element) => {
        const { top, bottom } = inkOf(el)
        return (top + bottom) / 2
      }
      const off = rule - (letters(raw) + letters(comics)) / 2
      expect({
        room: Math.abs(room - groupRoom) < 0.05 ? 0 : room - groupRoom,
        midway: Math.abs(off) <= 1.5 ? 'about' : off,
      }).toEqual({ room: 0, midway: 'about' })
    },
  )

  /**
   * Every heading's line, a group's collapse among them, lies 0.2em of its
   * heading's size under the row's middle, at the middle of the lower-case
   * letters (O932's design, "Sidebar"), moved there by a transform so
   * nothing around it moves; a group's still thickens about it.
   */
  it.each(['fine', 'coarse'] as const)(
    'lowers each heading’s line 0.2em of its heading by a transform, a group’s under the pointer too (%s pointer)',
    async (pointer) => {
      if (pointer === 'coarse') onTestFinished(coarseRulesOn())
      const host = await shellAt('/', 1280, false, undefined, 800)
      await document.fonts.ready
      const nav = need(host, 'nav.sidebar')
      const collapse = need(nav, 'button[aria-label="Manga libraries"]')
      const lowered = () => [
        loweredBy(need(nav, 'h2.sidebar-heading'), '::after'),
        loweredBy(collapse, '::before'),
        loweredBy(need(host, 'legend.sidebar-heading'), '::after'),
      ]
      // 0.2em to the whole pixel: of the Libraries heading's 20 px, 4; of
      // a group's 18 px rounded down, 3; and of Theme's 14 px, 2.8 to 3.
      const whole = [
        { below: 4, whole: true },
        { below: 3, whole: true },
        { below: 3, whole: true },
      ]
      expect(lowered()).toEqual(whole)
      const box = collapse.getBoundingClientRect()
      await mouse.moveTo(box.left + box.width / 2, box.top + box.height / 2)
      // The fixture tells: the pointer is over the rule, which thickened.
      expect(getComputedStyle(collapse, '::before').height).toBe('2px')
      expect(lowered()).toEqual(whole)
      await mouse.moveTo(box.left + box.width / 2, 790)
    },
  )
})

/**
 * **A screen with the catalog's address does not scroll the document at a
 * desktop width**, where `<main>` is what scrolls. The address's live region
 * is out of the flow, so it is placed in the box of its nearest positioned
 * ancestor, and where no ancestor is positioned that is the window's: a row
 * lower in `<main>`'s content than the window is tall then stretches the
 * document past the window. The account screen draws its row lower than
 * About does, under the password form, and the window here is shorter than
 * that, which the case checks first.
 */
describe('a screen with the catalog’s address, at a desktop width', () => {
  it('leaves the document unscrolled on the account screen in a short window', async () => {
    // The account screen's lists, answered empty.
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: string) =>
        Response.json(
          input === '/api/me/library-arrangement'
            ? { revision: 0, items: [] }
            : [],
        ),
      ),
    )
    onTestFinished(() => {
      vi.unstubAllGlobals()
    })
    const host = await shellAt(
      '/account',
      1280,
      false,
      <Account placement="page" onSignedOut={() => {}} />,
    )
    const row = need(host, '.catalog-address')
    const main = need(host, 'main')
    const depth = () =>
      row.getBoundingClientRect().top -
      main.getBoundingClientRect().top +
      main.scrollTop
    // The row is put lower than a window still tall enough for the sidebar
    // reaches.
    lowered(main, depth(), SIDEBAR_HEIGHT + 100)
    await page.viewport(1280, SIDEBAR_HEIGHT)
    await act(async () => {
      await new Promise((resolve) => {
        setTimeout(resolve, 0)
      })
    })
    expect(matchMedia(SIDEBAR_LAYOUT).matches).toBe(true)
    expect(need(row, '[role="status"]').className).toBe('visually-hidden')
    expect(depth()).toBeGreaterThan(innerHeight)
    expect(document.documentElement.scrollHeight).toBeLessThanOrEqual(
      innerHeight,
    )
  })
})

/**
 * **The licence page's way up to About is a finger's 44 px under a coarse
 * pointer in the shell itself** (spec 2026-09-17 §7.1), where it sits just
 * under the phone bar. The bar is drawn over `<main>`, so where the two
 * meet the bar takes the press. Its target is its box grown about its
 * middle to 44 px (`fingerArea`), and that area shares nothing with the
 * bar's box, so none of it is under the bar; hit testing along its middle
 * row and column (`pressArea`) finds that whole area pressable.
 */
describe('the licence page’s way up, under the phone bar', () => {
  it('is a finger’s 44 px with a coarse pointer, none of it under the bar', async () => {
    onTestFinished(coarseRulesOn())
    const host = await shellAt('/about/licence', 390, false, <Licence />)
    await licenceTextsLanded()
    await document.fonts.ready
    const back = need(host, '.back a')
    const target = fingerArea(back)
    const bar = areaOf(need(host, '.phone-bar').getBoundingClientRect())
    expect(overlapOf(target, bar)).toBe(0)
    expect(pressArea(back)).toEqual(near(target))
  })
})

/**
 * The phone bar's wordmark is the way to `/` too, named as the sidebar's
 * is (`the sidebar’s wordmark`), and a finger's 44 px with a coarse
 * pointer, inside the bar and over neither ☰ nor Search beside it.
 */
describe('the phone bar’s wordmark', () => {
  // The column's grows (`the sidebar’s wordmark`); the bar's is as it was.
  it('is drawn as it was: the name at 20 px, unlifted, and the seal at 12 px in 4px 3px 3px', async () => {
    const host = await shellAt('/config/rules', 390, true)
    await document.fonts.ready
    const home = need(host, '.phone-bar a:has(.wordmark)')
    const name = need(home, '.wordmark-name')
    const seal = getComputedStyle(need(home, '.seal'))
    const drawn = name.getBoundingClientRect().toJSON()
    unliftNames()
    expect({
      name: getComputedStyle(name).fontSize,
      seal: [seal.fontSize, seal.padding],
      at: drawn,
    }).toEqual({
      name: '20px',
      seal: ['12px', '4px 3px 3px'],
      at: name.getBoundingClientRect().toJSON(),
    })
  })

  it('is a link to /, named “taiyaku, Libraries”, as the sidebar’s wordmark is', async () => {
    const host = await shellAt('/config/rules', 390, true)
    const home = need(host, '.phone-bar a:has(.wordmark)')
    expect(home.getAttribute('href')).toBe('/')
    expect(
      page
        .getByRole('link', { name: 'taiyaku, Libraries', exact: true })
        .elements(),
    ).toEqual([home])
  })

  it('is a finger’s 44 px with a coarse pointer, inside the bar and over neither ☰ nor Search', async () => {
    onTestFinished(coarseRulesOn())
    const host = await shellAt('/config/rules', 390, true)
    await document.fonts.ready
    const home = need(host, '.phone-bar a:has(.wordmark)')
    const target = fingerArea(home)
    expect(pressArea(home)).toEqual(near(target))
    const bar = areaOf(need(host, '.phone-bar').getBoundingClientRect())
    expect(overlapOf(target, bar)).toBeCloseTo(target.width * target.height, 1)
    for (const beside of ['.menu-button', '.search']) {
      const drawn = areaOf(need(host, beside).getBoundingClientRect())
      expect(overlapOf(target, drawn), beside).toBe(0)
    }
  })
})

/**
 * The fragment the router holds, drawn where a test can read it. Declared
 * inside a function, for the reason `Gate.test.tsx`'s `probe` gives.
 */
function routerFragment() {
  function RouterFragment() {
    return <output data-fragment={useLocation().hash} />
  }
  return <RouterFragment />
}

/**
 * The licence page in the shell, signed in, under the router the app runs,
 * `BrowserRouter`, at this frame's own address with no fragment, which
 * `path="*"` matches and which is put back when the test ends. The texts
 * and the faces have landed, and focus is on the way up, so a click that
 * follows is not the frame's first input. `routerFragment()` draws the
 * router's fragment beside the page.
 */
async function licenceInShell(width: number): Promise<HTMLElement> {
  const before = location.href
  onTestFinished(() => {
    history.replaceState(null, '', before)
  })
  history.replaceState(null, '', `${location.pathname}${location.search}`)
  await page.viewport(width, 844)
  const who: Me = {
    user_id: 1,
    admin: false,
    can_download: false,
    can_stream: false,
    can_stamp: false,
  }
  const host = mount(
    <BrowserRouter>
      <GateContext.Provider value={{ who, signOut: () => {} }}>
        <Routes>
          <Route
            path="*"
            element={
              <Shell>
                <Licence />
                {routerFragment()}
              </Shell>
            }
          />
        </Routes>
      </GateContext.Provider>
    </BrowserRouter>,
  )
  host.style.height = '100%'
  await licenceTextsLanded()
  await document.fonts.ready
  act(() => {
    need(host, '.back a').focus()
  })
  return host
}

/** A frame, inside `act`, for whatever the router's render of a new location runs. */
async function aFrame() {
  await act(async () => {
    await new Promise((resolve) => requestAnimationFrame(resolve))
  })
}

/** A real click on the contents link to `fragment`, once its heading has focus. */
async function follow(host: HTMLElement, fragment: string) {
  const link = need(host, `nav[aria-label="Contents"] a[href="${fragment}"]`)
  await act(async () => {
    await userEvent.click(link)
  })
  await expect.poll(() => document.activeElement).toBe(need(host, fragment))
  await aFrame()
}

/**
 * Back `entries` entries, one as the browser's own button goes and more as
 * its history menu jumps, with the router's render of it held a task so it
 * runs after the browser has put back the scroll it keeps for the entry. In
 * the app that order is the scheduler's to choose; this forces the order in
 * which the browser's restore would undo the page's landing.
 */
async function back(entries = 1) {
  await act(async () => {
    const popped = new Promise((resolve) => {
      window.addEventListener('popstate', resolve, { once: true })
    })
    history.go(-entries)
    await popped
    await new Promise((resolve) => setTimeout(resolve, 0))
  })
  await aFrame()
}

/**
 * The part of the window the page is seen through: `<main>`, which scrolls
 * at a desktop width, below the phone bar, which covers the window's top at
 * a phone's width, where the document scrolls instead. The bar goes up with
 * the page, and its box can be wholly above the window, so the view's top
 * is never above the window's.
 */
function viewOf(host: HTMLElement) {
  const main = need(host, 'main').getBoundingClientRect()
  return {
    top: Math.max(
      0,
      main.top,
      need(host, '.phone-bar').getBoundingClientRect().bottom,
    ),
    bottom: Math.min(main.bottom, innerHeight),
  }
}

/** Whether all of `el` is in the view. */
function inView(host: HTMLElement, el: Element) {
  const view = viewOf(host)
  const box = el.getBoundingClientRect()
  return box.top >= view.top && box.bottom <= view.bottom
}

/** How far each of the two scrollers is scrolled: `<main>`, and the document. */
const scrolled = (host: HTMLElement) => [
  need(host, 'main').scrollTop,
  Math.round(scrollY),
]

/**
 * **A contents link followed at a phone's width lands its licence's heading
 * below the phone bar**, which covers the top of the view there: the
 * heading's top edge, the top of its section, is not under the bar, and a
 * press at the middle of the heading lands on it, so the bar is not drawn
 * over it. The router hears the fragment change, and focus is on the
 * heading a frame after it has drawn the new location. Each link is clicked
 * from wherever the last one left the view.
 */
describe('the licence page’s contents, under the phone bar', () => {
  it('land each licence’s heading below the bar, focus on it', async () => {
    const host = await licenceInShell(390)
    const landed = []
    for (const link of host.querySelectorAll('nav[aria-label="Contents"] a')) {
      await act(async () => {
        await userEvent.click(link)
      })
      const heading = need(host, link.getAttribute('href') ?? '')
      await expect.poll(() => document.activeElement).toBe(heading)
      await aFrame()
      const bar = need(host, '.phone-bar').getBoundingClientRect()
      const middle = heading.getBoundingClientRect()
      const hit = document.elementFromPoint(
        middle.left + middle.width / 2,
        middle.top + middle.height / 2,
      )
      landed.push([
        heading.textContent,
        need(host, '[data-fragment]').dataset.fragment,
        document.activeElement === heading,
        middle.top >= bar.bottom,
        hit !== null && heading.contains(hit),
      ])
    }
    expect(landed).toEqual([
      ['taiyaku', '#taiyaku', true, true, true],
      ['Shippori Mincho B1', '#shippori-mincho-b1', true, true, true],
      ['Zen Kaku Gothic New', '#zen-kaku-gothic-new', true, true, true],
      ['taiyaku marks', '#taiyaku-marks', true, true, true],
      ['Literata', '#literata', true, true, true],
      ['EB Garamond', '#eb-garamond', true, true, true],
      ['Libre Baskerville', '#libre-baskerville', true, true, true],
      ['Lora', '#lora', true, true, true],
      ['Source Serif 4', '#source-serif-4', true, true, true],
      ['Inter', '#inter', true, true, true],
      ['DM Sans', '#dm-sans', true, true, true],
      ['Atkinson Hyperlegible', '#atkinson-hyperlegible', true, true, true],
      ['JetBrains Mono', '#jetbrains-mono', true, true, true],
      ['hayro', '#hayro', true, true, true],
      ['Foxit fonts', '#foxit-fonts', true, true, true],
      ['Adobe CMaps', '#adobe-cmaps', true, true, true],
      ['dav1d', '#dav1d', true, true, true],
      ['libarchive', '#libarchive', true, true, true],
    ])
  })

  // A jump down carries the bar out, and only a new page, not a fragment of
  // the one shown, would bring it back in.
  it('leaves the bar out of view after a contents link jumps down', async () => {
    const host = await licenceInShell(390)
    expect(scrollY).toBe(0)
    const links = host.querySelectorAll('nav[aria-label="Contents"] a')
    const last = links[links.length - 1]
    await follow(host, last?.getAttribute('href') ?? '')
    const bar = need(host, '.phone-bar').getBoundingClientRect()
    expect({ down: scrollY > bar.height, out: bar.bottom <= 0 }).toEqual({
      down: true,
      out: true,
    })
  })

  // Followed by Enter from the page's end, as a keyboard reader goes: Shift+Tab
  // back to the first contents link, which stands above every heading, End,
  // which leaves focus on it, and Enter, so the jump to its heading is up. A
  // click would first scroll up to the link, and the jump from there is down.
  // The click that `follow` makes first gives the frame focus, so the keys
  // reach the page.
  it('lands a heading a contents link jumps up to clear of the bar the jump brings in', async () => {
    const host = await licenceInShell(390)
    await follow(host, '#taiyaku-marks')
    // The keys from here are outside `act`, as the app runs: the router
    // hears the fragment Enter follows as a `popstate`, and commits it in a
    // transition.
    await withoutAct(async () => {
      const link = need(host, 'nav[aria-label="Contents"] a')
      // Every link on the page bounds the walk, so the loop reaches the first
      // contents link regardless of the licence count.
      const limit = host.querySelectorAll('a[href]').length
      for (
        let turn = 0;
        document.activeElement !== link && turn < limit;
        turn++
      ) {
        await userEvent.tab({ shift: true })
      }
      expect(document.activeElement, 'on the first contents link').toBe(link)
      await userEvent.keyboard('{End}')
      await stillPage()
      const from = scrollY
      expect({
        focus: document.activeElement === link,
        end:
          Math.abs(
            from - (document.documentElement.scrollHeight - innerHeight),
          ) <= 1,
      }).toEqual({ focus: true, end: true })
      await userEvent.keyboard('{Enter}')
      const heading = need(host, link.getAttribute('href') ?? '')
      await expect.poll(() => document.activeElement).toBe(heading)
      await new Promise((resolve) => requestAnimationFrame(resolve))
      const bar = need(host, '.phone-bar').getBoundingClientRect()
      const middle = heading.getBoundingClientRect()
      const hit = document.elementFromPoint(
        middle.left + middle.width / 2,
        middle.top + middle.height / 2,
      )
      expect({
        up: scrollY < from - bar.height,
        top: bar.top,
        clear: middle.top >= bar.bottom,
        hit: hit !== null && heading.contains(hit),
      }).toEqual({ up: true, top: 0, clear: true, hit: true })
    })
  })
})

/**
 * **Back to top, on the heading's line or at the box's foot, pressed at a
 * phone's width, lands the page's top below the phone bar**: both scrollers
 * at their tops, the title's top edge not under the bar, a press at the
 * middle of the title landing on it, and focus on it, with the fragment gone
 * from the router's address. Pressed from a licence a contents link has
 * landed, so the view starts far down the page.
 */
describe('the licence page’s Back to top, under the phone bar', () => {
  it.each([
    ['heading', ':scope > .settings-section-head'],
    ['foot', ':scope > .settings-box'],
  ] as const)(
    'at the %s, lands the page’s top below the bar, focus on its title',
    async (_, part) => {
      const host = await licenceInShell(390)
      await follow(host, '#zen-kaku-gothic-new')
      expect(scrolled(host)).not.toEqual([0, 0])
      const section = need(host, '#zen-kaku-gothic-new').closest(
        '.settings-section',
      )
      const links = [
        ...(section?.querySelector(part)?.querySelectorAll('a') ?? []),
      ].filter((each) => each.textContent?.endsWith('Back to top'))
      expect(links).toHaveLength(1)
      const link = links[0]
      if (!link) throw new Error('no Back to top')
      await act(async () => {
        await userEvent.click(link)
      })
      await aFrame()
      const title = need(host, 'h1')
      const bar = need(host, '.phone-bar').getBoundingClientRect()
      const box = title.getBoundingClientRect()
      const hit = document.elementFromPoint(
        box.left + box.width / 2,
        box.top + box.height / 2,
      )
      expect({
        fragment: need(host, '[data-fragment]').dataset.fragment,
        scrolled: scrolled(host),
        focus: document.activeElement === title,
        belowBar: box.top >= bar.bottom,
        hit: hit !== null && title.contains(hit),
      }).toEqual({
        fragment: '',
        scrolled: [0, 0],
        focus: true,
        belowBar: true,
        hit: true,
      })
    },
  )
})

/**
 * **Back puts the view where the address it goes back to says**, at a
 * desktop width, where `<main>` scrolls and the browser keeps no scroll of
 * its own for it, and at a phone's, where the document scrolls. To the
 * page's own address, with no fragment: the page's top, the contents in
 * view, focus left where the link put it. To another licence's fragment:
 * that licence, landed as following its link lands it, focus on its
 * heading.
 */
describe('the licence page’s contents, and Back', () => {
  it.each([1280, 390])(
    'at %i px, Back from a licence to the page’s own address puts the page’s top in view',
    async (width) => {
      const host = await licenceInShell(width)
      await follow(host, '#zen-kaku-gothic-new')
      expect(scrolled(host)).not.toEqual([0, 0])
      await back()
      expect({
        fragment: need(host, '[data-fragment]').dataset.fragment,
        scrolled: scrolled(host),
        contents: inView(host, need(host, 'nav[aria-label="Contents"]')),
        focus: focused(),
      }).toEqual({
        fragment: '',
        scrolled: [0, 0],
        contents: true,
        focus: 'Zen Kaku Gothic New',
      })
    },
  )

  it.each([1280, 390])(
    'at %i px, Back from one licence to another lands on that licence, focus on its heading',
    async (width) => {
      const host = await licenceInShell(width)
      await follow(host, '#shippori-mincho-b1')
      await follow(host, '#zen-kaku-gothic-new')
      await back()
      const heading = need(host, '#shippori-mincho-b1')
      const section = heading.closest('.settings-section')
      if (!section) throw new Error('no section')
      expect({
        fragment: need(host, '[data-fragment]').dataset.fragment,
        focus: focused(),
        heading: Math.round(
          heading.getBoundingClientRect().top -
            Number.parseFloat(getComputedStyle(heading).scrollMarginTop),
        ),
        section: section.getBoundingClientRect().top >= viewOf(host).top,
      }).toEqual({
        fragment: '#shippori-mincho-b1',
        focus: 'Shippori Mincho B1',
        heading: 0,
        section: true,
      })
    },
  )

  // Two entries of one address, two apart: the router hands back the
  // location it already had, so only the browser's `popstate` says the
  // history moved. The reader has scrolled on into the GPL's text first,
  // and focus is moved off the heading, so a landing has to put it back.
  it.each([1280, 390])(
    'at %i px, Back two entries from one licence’s fragment to the same fragment lands on that licence again',
    async (width) => {
      const host = await licenceInShell(width)
      await follow(host, '#taiyaku')
      await follow(host, '#shippori-mincho-b1')
      await follow(host, '#taiyaku')
      const heading = need(host, '#taiyaku')
      act(() => {
        need(host, '.back a').focus({ preventScroll: true })
        heading.closest('.settings-section')?.scrollIntoView({ block: 'end' })
      })
      expect({ focus: focused(), heading: inView(host, heading) }).toEqual({
        focus: '‹ About',
        heading: false,
      })
      await back(2)
      expect({
        fragment: need(host, '[data-fragment]').dataset.fragment,
        focus: focused(),
        heading: Math.round(
          heading.getBoundingClientRect().top -
            Number.parseFloat(getComputedStyle(heading).scrollMarginTop),
        ),
      }).toEqual({
        fragment: '#taiyaku',
        focus: 'taiyaku',
        heading: 0,
      })
    },
  )

  // Under React's own scheduler rather than `act`, which draws every update
  // it holds at once: the page's count of the history's moves is never drawn
  // beside the location the history has left, so Back lands on the licence
  // it goes to and never first on the licence it leaves. Focus is moved off
  // that licence's heading first, so a landing on it would be heard.
  it('at 1280 px, Back under React’s own scheduler lands only on the licence it goes to', async () => {
    const host = await licenceInShell(1280)
    await follow(host, '#shippori-mincho-b1')
    await follow(host, '#zen-kaku-gothic-new')
    act(() => {
      need(host, '.back a').focus()
    })
    const landed: string[] = []
    host.addEventListener('focusin', (event) => {
      if (event.target instanceof HTMLElement) landed.push(event.target.id)
    })
    await withoutAct(async () => {
      const popped = new Promise((resolve) => {
        window.addEventListener('popstate', resolve, { once: true })
      })
      history.back()
      await popped
      await new Promise((resolve) => requestAnimationFrame(resolve))
    })
    expect(landed).toEqual(['shippori-mincho-b1'])
  })
})

/**
 * The sidebar's wordmark is the way to `/`, as its Libraries heading is
 * (the user's ruling of 2026-10-26): a link named for both, drawn at rest
 * as the plain wordmark, with the sidebar links' ring and hover.
 * Login's wordmark is a heading's words (`Login.test.tsx`).
 */
describe('the sidebar’s wordmark', () => {
  /** The column's wordmark, and the link it is drawn in. */
  const wordmarkOf = (host: HTMLElement) => {
    const mark = need(host, '#library-menu .wordmark')
    const link = mark.closest('a')
    if (!link) throw new Error('the sidebar’s wordmark is no link')
    return { mark, link, name: need(mark, '.wordmark-name') }
  }

  it('is a link to /, where the Libraries heading goes, named “taiyaku, Libraries”', async () => {
    const host = await shellAt('/config/rules', 1440, true)
    const { link } = wordmarkOf(host)
    expect(link.getAttribute('href')).toBe('/')
    expect(link.getAttribute('href')).toBe(
      need(host, '.sidebar-heading a').getAttribute('href'),
    )
    expect(
      page
        .getByRole('link', { name: 'taiyaku, Libraries', exact: true })
        .elements(),
    ).toEqual([link])
  })

  it('goes to / on a real press', async () => {
    const host = await shellAt('/config/rules', 1440, true)
    const heading = need(host, '.sidebar-heading a')
    expect(heading.getAttribute('aria-current')).toBeNull()
    await clickWithMouse(wordmarkOf(host).link)
    expect(heading.getAttribute('aria-current')).toBe('page')
  })

  it('is drawn at rest as the plain wordmark, and takes the sidebar links’ hover and focus ring', async () => {
    const host = await shellAt('/config/rules', 1440, true)
    const { link, name } = wordmarkOf(host)
    const library = need(host, '.sidebar-libraries a')
    const column = need(host, '#library-menu')
    // At rest: the pointer is where the last test left it, which may be over
    // the wordmark, so it is put over the page's content first.
    const main = need(host, 'main').getBoundingClientRect()
    await mouse.moveTo(main.left + main.width / 2, main.top + main.height / 2)
    expect(getComputedStyle(link).color).toBe(getComputedStyle(column).color)
    expect(
      [link, name].map((el) => getComputedStyle(el).textDecorationLine),
    ).toEqual(['none', 'none'])

    const hovered = async (el: Element, drawn: Element) => {
      const box = el.getBoundingClientRect()
      await mouse.moveTo(box.left + box.width / 2, box.top + box.height / 2)
      return getComputedStyle(drawn).textDecorationLine
    }
    expect(await hovered(library, library)).toBe('underline')
    expect(await hovered(link, name)).toBe('underline')

    // Reached by Tab, so each is `:focus-visible` as a person's Tab makes it.
    const ring = async (el: Element) => {
      act(() => {
        need(host, '.skip-link').focus()
      })
      for (let i = 0; i < 8 && document.activeElement !== el; i++) {
        await userEvent.tab()
      }
      expect(document.activeElement).toBe(el)
      const style = getComputedStyle(el)
      return [
        style.outlineStyle,
        style.outlineWidth,
        style.outlineColor,
        style.outlineOffset,
      ]
    }
    const libraryRing = await ring(library)
    expect(libraryRing[0]).toBe('solid')
    expect(await ring(link)).toEqual(libraryRing)
  })

  /**
   * A finger's 44 px with a coarse pointer, as every link in the column
   * is, though the target grows and not the box (`shell.css`): drawn at
   * 44, the link would push the column's links down under it. The target
   * covers none of them, nor Close beside it in the drawer.
   */
  it.each([1440, 390])(
    'is a finger’s 44 px with a coarse pointer, drawn where it stood and over no other control, at %i px',
    async (width) => {
      onTestFinished(coarseRulesOn())
      const host = await shellAt('/config/rules', width, true)
      if (matchMedia(PHONE_LAYOUT).matches) await openDrawer(host)
      await document.fonts.ready
      const { mark, link } = wordmarkOf(host)
      const target = fingerArea(link)
      expect(pressArea(link)).toEqual(near(target))
      expect(link.getBoundingClientRect().toJSON()).toEqual(
        mark.getBoundingClientRect().toJSON(),
      )
      expect(need(host, 'nav.sidebar').getBoundingClientRect().top).toBe(
        link.getBoundingClientRect().bottom,
      )
      const others = [
        ...need(host, '#library-menu').querySelectorAll('a[href], button'),
      ].filter((other) => other !== link && other.checkVisibility())
      expect(others.length).toBeGreaterThan(1)
      expect(
        others
          .filter(
            (other) =>
              overlapOf(target, areaOf(other.getBoundingClientRect())) > 0,
          )
          .map((other) => other.outerHTML.slice(0, 60)),
      ).toEqual([])
    },
  )

  /**
   * Opening the drawer gives focus to the Libraries heading's link, the
   * first of the navigation's, and not to the wordmark's above it, which
   * leads to the same place: Close, beside the wordmark, is one Shift+Tab
   * back (spec 2026-09-17 §7.1), and the wordmark one more.
   */
  it('gives focus, as the drawer opens, to the Libraries heading’s link, Close one Shift+Tab before it and the wordmark’s link one more', async () => {
    const host = await shellAt('/config/rules', 390, true)
    await openDrawer(host)
    expect(document.activeElement).toBe(
      page.getByRole('link', { name: 'Libraries', exact: true }).element(),
    )
    await userEvent.tab({ shift: true })
    expect(document.activeElement).toBe(need(host, 'button.menu-close'))
    await userEvent.tab({ shift: true })
    expect(document.activeElement).toBe(wordmarkOf(host).link)
  })

  it.each([1440, 390])(
    'stands where the plain wordmark stood, its link as big as the wordmark, at %i px',
    async (width) => {
      const host = await shellAt('/config/rules', width, true)
      if (matchMedia(PHONE_LAYOUT).matches) await openDrawer(host)
      const { mark, link } = wordmarkOf(host)
      const column = need(host, '#library-menu').getBoundingClientRect()
      const seal = need(mark, '.seal').getBoundingClientRect()
      const inset = lengthOf(host, '--space-4')
      expect([seal.left - column.left, seal.top - column.top]).toEqual([
        inset,
        inset,
      ])
      expect(link.getBoundingClientRect().toJSON()).toEqual(
        mark.getBoundingClientRect().toJSON(),
      )
      expect(need(host, 'nav.sidebar').getBoundingClientRect().top).toBe(
        link.getBoundingClientRect().bottom,
      )
    },
  )

  /**
   * The column's wordmark 2pt over `--text-h3`, its seal's glyphs and
   * padding grown in the same ratio, and the name lifted 0.155em so that its
   * letters, not its line box, are centred on the seal (O932's design,
   * "Sidebar"): by an offset, so the wordmark's box and what lies under it
   * stay where they were. In the drawer too, the same sidebar.
   */
  it.each([1280, 390])(
    'is set 2pt over --text-h3, its seal in proportion, its name lifted 0.155em and nothing else moved, at %i px',
    async (width) => {
      const host = await shellAt('/', width, false, undefined, 800)
      if (matchMedia(PHONE_LAYOUT).matches) await openDrawer(host)
      await document.fonts.ready
      const { mark, link, name } = wordmarkOf(host)
      const seal = need(mark, '.seal')
      const nav = need(host, 'nav.sidebar')
      const px = (value: string) =>
        Math.round(Number.parseFloat(value) * 100) / 100
      // Within the layout's 1/64 px for each of a box's parts, or as it is.
      const nearTo = (actual: number, expected: number) =>
        Math.abs(actual - expected) < 0.05 ? expected : actual
      const size = Number.parseFloat(getComputedStyle(name).fontSize)
      const sealStyle = getComputedStyle(seal)
      // 20 px and 2pt, and the bar's 12 px seal in 4px 3px 3px times 17/15,
      // as tall as the bar's 33.4 px times 17/15 whatever its glyphs advance.
      expect({
        name: px(`${size}`),
        seal: [
          sealStyle.fontSize,
          sealStyle.paddingTop,
          sealStyle.paddingRight,
          sealStyle.paddingBottom,
          sealStyle.paddingLeft,
        ].map(px),
        sealHeight: nearTo(seal.getBoundingClientRect().height, 37.85),
      }).toEqual({
        name: 22.67,
        seal: [13.6, 4.53, 3.4, 3.4, 3.4],
        sealHeight: 37.85,
      })
      const where = () =>
        [link, seal, name, nav].map((el) => el.getBoundingClientRect().toJSON())
      const [linkAt, sealAt, nameAt, navAt] = where()
      unliftNames()
      const [linkPlain, sealPlain, namePlain, navPlain] = where()
      expect({
        link: linkAt,
        seal: sealAt,
        nav: navAt,
        nameHeight: nameAt.height,
        lift: Math.round((namePlain.top - nameAt.top) * 10) / 10,
      }).toEqual({
        link: linkPlain,
        seal: sealPlain,
        nav: navPlain,
        nameHeight: namePlain.height,
        lift: Math.round(0.155 * size * 10) / 10,
      })
    },
  )
})
