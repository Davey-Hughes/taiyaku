import { act } from 'react'
import { MemoryRouter } from 'react-router'
import { beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import { GateContext, type Gated } from '../src/gate'
import type { Position } from '../src/resolver'
import { fakeResolver, whole } from './support/fixtures'
import { focused } from './support/focused'
import '../src/index.css'
import { mount } from './support/mount'

/**
 * `b` in two-page mode, with real keys in a real browser (O426): the pair on
 * screen splits at its second slot, so its first page stands alone and
 * pairing restarts at the next; a second `b` from the lone page undoes it,
 * and a press that would change no pair stores nothing.
 *
 * Read off the screen: each cell of the page area, left to right, as its
 * page's alt text, a hidden cell in parentheses.
 *
 * The mocks are `App.browser.test.tsx`'s, for the reasons its header gives.
 * CI does not run this project; the gate does.
 */

const ports = vi.hoisted(() => ({
  getSidecarWithEtag: vi.fn(),
  getProgressPositions: vi.fn(),
  pageArtwork: false,
  getNotes: vi.fn(),
  putNotes: vi.fn(),
  putProgress: vi.fn(),
  patchAlignment: vi.fn(),
  me: vi.fn(),
  logout: vi.fn(),
  listKeys: vi.fn(),
  listSessions: vi.fn(),
  wasmResolver: vi.fn(),
  workDetail: vi.fn(),
}))

vi.mock('taiyaku-wasm', () => ({
  default: async () => undefined,
  WasmSidecar: {
    fromJson: () => {
      throw new Error(
        'taiyaku-wasm is mocked: nothing here may build a real sidecar',
      )
    },
  },
}))

vi.mock('../src/resolver', () => ({
  wasmResolver: ports.wasmResolver,
  ensureWasmInit: async () => undefined,
}))

vi.mock('../src/api', async (importOriginal) => {
  const api = await importOriginal<typeof import('../src/api')>()
  return {
    ...api,
    pageUrl(...args: Parameters<typeof api.pageUrl>) {
      if (!ports.pageArtwork) return api.pageUrl(...args)
      const [, edition, page] = args
      const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="600" height="900"><rect width="600" height="900" fill="hsl(${page * 47},80%,35%)"/><title>${edition} page ${page}</title></svg>`
      return `data:image/svg+xml,${encodeURIComponent(svg)}`
    },
    getSidecarWithEtag: ports.getSidecarWithEtag,
    getProgressPositions: ports.getProgressPositions,
    getNotes: ports.getNotes,
    putNotes: ports.putNotes,
    putProgress: ports.putProgress,
    patchAlignment: ports.patchAlignment,
    me: ports.me,
    logout: ports.logout,
    listKeys: ports.listKeys,
    listSessions: ports.listSessions,
  }
})

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  work: ports.workDetail,
}))

const { default: App } = await import('../src/App')

const WORK = 'vol-01'

/** Twelve pages, so a stored break leaves pairs on both sides of it. */
const PAGES = 12

const REGROUP = 'taiyaku.prefs.regroup'

const administrator: Gated = {
  who: {
    user_id: 1,
    admin: true,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  },
  signOut: () => {},
}

/** The volume's details, its English edition `english` pages long. */
const volume = (english: number, raw = PAGES) => {
  const edition = (key: string, label: string, pages: number) => ({
    key,
    label,
    members: 1,
    pages,
    missing: 0,
    cover: `/api/works/${WORK}/${key}/pages/0/thumb?v=c0ffee-0-1`,
  })
  return {
    id: 1,
    slug: WORK,
    title: 'Volume One',
    volume: 1,
    aligned: true,
    pages: raw,
    editions: [edition('raw', 'Raw', raw), edition('en', 'English', english)],
    opens: 'raw',
    alignments: [],
    series: null,
  }
}

function useEdition(rawSlots: Position[], rawPages = rawSlots.length) {
  ports.workDetail.mockResolvedValue(volume(rawSlots.length, rawPages))
  const pairs: Record<string, number> = {}
  for (let i = 0; i < rawSlots.length; i++) {
    pairs[`raw|en|${i}`] = i
    pairs[`en|raw|${i}`] = i
  }
  ports.wasmResolver.mockImplementation(async () =>
    fakeResolver({ raw: rawSlots, en: whole(rawSlots.length) }, pairs),
  )
}

beforeEach(() => {
  localStorage.clear()
  vi.clearAllMocks()
  ports.pageArtwork = false
  localStorage.setItem('taiyaku.prefs.layout', JSON.stringify({ mode: 'two' }))
  ports.getNotes.mockResolvedValue({
    doc: { work: WORK, notes: [] },
    etag: 'n1',
  })
  ports.putProgress.mockResolvedValue({ kind: 'saved' })
  ports.logout.mockResolvedValue(undefined)
  ports.listKeys.mockResolvedValue([])
  ports.listSessions.mockResolvedValue([])
  ports.me.mockResolvedValue({
    user_id: 1,
    admin: true,
    can_download: true,
    can_stream: true,
  })
  ports.workDetail.mockResolvedValue(volume(PAGES))
  const pairs: Record<string, number> = {}
  for (let i = 0; i < PAGES; i++) {
    pairs[`raw|en|${i}`] = i
    pairs[`en|raw|${i}`] = i
  }
  ports.wasmResolver.mockImplementation(async () =>
    fakeResolver({ raw: whole(PAGES), en: whole(PAGES) }, pairs),
  )
})

/**
 * The reader at 1440×900 in two-page mode unless a test has stored another
 * layout, read `reading`, on `slot` of `raw`, with `breaks` stored as the
 * reader's own, and keyboard focus on its page: until something in the test
 * frame has focus, a real key goes to the frame.
 */
async function reader(reading: 'ltr' | 'rtl', slot: number, breaks?: number[]) {
  ports.getSidecarWithEtag.mockResolvedValue({
    json: JSON.stringify({
      work: { reading },
      editions: { en: {}, raw: {} },
      hub: 'raw',
      alignments: [{ from: 'raw', to: 'en', quality: { verdict: 'sound' } }],
    }),
    etag: 's1',
  })
  ports.getProgressPositions.mockResolvedValue([
    { edition: 'raw', slot, updated: 'now' },
  ])
  if (breaks) {
    localStorage.setItem(
      REGROUP,
      JSON.stringify({ breaks: { [WORK]: { raw: breaks } } }),
    )
  }
  await page.viewport(1440, 900)
  mount(
    <MemoryRouter>
      <div style={{ position: 'fixed', inset: 0 }}>
        <GateContext value={administrator}>
          <App work={WORK} onLeave={() => {}} />
        </GateContext>
      </div>
    </MemoryRouter>,
  )
  const deadline = performance.now() + 2000
  while (document.querySelector('[data-reader-page] img') === null) {
    if (performance.now() > deadline) throw new Error('no page drawn')
    await act(async () => {
      await new Promise((r) => setTimeout(r, 10))
    })
  }
  ;(document.querySelector('[data-reader-page]') as HTMLElement).focus()
}

/** The page area's cells, left to right: each one's page, in parentheses when hidden. */
function onScreen(): string {
  const area = document.querySelector('[data-reader-page]') as HTMLElement
  return [...area.querySelectorAll('img')]
    .map((img) => ({ img, left: img.getBoundingClientRect().left }))
    .sort((a, b) => a.left - b.left)
    .map(({ img }) =>
      img.closest('[aria-hidden="true"]') ? `(${img.alt})` : img.alt,
    )
    .join(' | ')
}

/**
 * Up to two seconds for the screen to read `expected`, with nothing in
 * `act`, then the assertion, so a miss shows what is drawn instead.
 */
async function reads(expected: string, step: string) {
  const deadline = performance.now() + 2000
  while (onScreen() !== expected && performance.now() < deadline) {
    await new Promise((r) => setTimeout(r, 10))
  }
  expect(onScreen(), step).toBe(expected)
}

const stored = () => JSON.parse(localStorage.getItem(REGROUP) ?? '{}').breaks

/**
 * The edition each cell of the page area draws, read off its image's route,
 * `/api/works/<work>/<edition>/pages/<index>`: a raw page and an English page
 * can share their alt text.
 */
function editionsOnScreen(): string[] {
  const area = document.querySelector('[data-reader-page]') as HTMLElement
  return [
    ...new Set(
      [...area.querySelectorAll('img')].map(
        (img) =>
          /\/api\/works\/[^/]+\/([^/]+)\/pages\//.exec(
            img.getAttribute('src') ?? '',
          )?.[1] ?? '?',
      ),
    ),
  ]
}

/**
 * `reads`, and every cell drawn from `edition`. Both waited for together: a
 * cell takes its alt text at once and its image only once that has decoded
 * (`PageView`'s `presentWhenDecoded`), so the route can trail the words.
 */
async function readsIn(edition: string, expected: string, step: string) {
  const seen = () => ({ cells: onScreen(), editions: editionsOnScreen() })
  const want = { cells: expected, editions: [edition] }
  const deadline = performance.now() + 2000
  while (
    (seen().cells !== expected || seen().editions.join() !== edition) &&
    performance.now() < deadline
  ) {
    await new Promise((r) => setTimeout(r, 10))
  }
  expect(seen(), step).toEqual(want)
}

/** Up to two seconds for `condition` to hold. */
async function until(condition: () => boolean) {
  const deadline = performance.now() + 2000
  while (!condition()) {
    if (performance.now() > deadline) throw new Error('condition never held')
    await new Promise((r) => setTimeout(r, 10))
  }
}

async function finalArtwork() {
  await until(() => {
    const images = [
      ...document.querySelectorAll<HTMLImageElement>('[data-reader-page] img'),
    ]
    return (
      images.length === 2 &&
      images.every(
        (image) =>
          image.complete &&
          image.naturalWidth > 0 &&
          /(?:page%2010|page%2011)%3C%2Ftitle/.test(image.currentSrc),
      ) &&
      images[0].currentSrc !== images[1].currentSrc
    )
  })
}

/** Up to two seconds for the top bar's button whose words are `text`. */
async function button(text: string): Promise<HTMLButtonElement> {
  const find = () =>
    [...document.querySelectorAll('button')].find((b) => b.textContent === text)
  const deadline = performance.now() + 2000
  while (find() === undefined && performance.now() < deadline) {
    await new Promise((r) => setTimeout(r, 10))
  }
  const found = find()
  if (!found) throw new Error(`no ${text} button`)
  return found
}

/** How many reading positions have been sent so far. */
const sent = () => ports.putProgress.mock.calls.length

/**
 * Up to two seconds for one reading position, `expected`, to be sent after
 * the first `since`, and then nothing more: progress is written 400 ms after
 * the move that set it, so a write of an earlier step would land here too.
 */
async function saves(
  since: number,
  expected: { edition: string; slot: number },
  step: string,
) {
  const deadline = performance.now() + 2000
  while (sent() === since && performance.now() < deadline) {
    await new Promise((r) => setTimeout(r, 10))
  }
  await new Promise((r) => setTimeout(r, 100))
  expect(
    ports.putProgress.mock.calls.slice(since).map(([, at]) => at),
    step,
  ).toEqual([expect.objectContaining(expected)])
}

/** Past the 400 ms a move waits to be written, and nothing sent after `since`. */
async function savesNothing(since: number, step: string) {
  await new Promise((r) => setTimeout(r, 600))
  expect(ports.putProgress.mock.calls.slice(since), step).toEqual([])
}

/**
 * Real keys, outside `act`, as a reader presses them: the pairing changes on
 * a preference write and a render, and nothing here waits for it but the
 * screen.
 */
async function outsideAct(run: () => Promise<void>) {
  globalThis.IS_REACT_ACT_ENVIRONMENT = false
  try {
    await run()
  } finally {
    globalThis.IS_REACT_ACT_ENVIRONMENT = true
  }
}

describe('b realigns two-page pairs from the pair on screen, with real keys (O426)', () => {
  it('left to right: on a pair an arrow reached, its first page stands alone and pairing restarts at the next; back and b again restore it', async () => {
    await reader('ltr', 2)
    await outsideAct(async () => {
      await reads('page 3 | page 4', 'start')
      await userEvent.keyboard('{ArrowRight}')
      await reads(
        'page 5 | page 6',
        'the arrow lands on the pair at slots 4 and 5',
      )
      for (let round = 0; round < 2; round++) {
        await userEvent.keyboard('b')
        await reads('page 5 | (page 5)', `round ${round}: b`)
        expect(stored(), `round ${round}: b`).toEqual({ [WORK]: { raw: [5] } })
        await userEvent.keyboard('{ArrowRight}')
        await reads('page 6 | page 7', `round ${round}: →`)
        await userEvent.keyboard('{ArrowLeft}')
        await reads('page 5 | (page 5)', `round ${round}: ←`)
        await userEvent.keyboard('b')
        await reads('page 5 | page 6', `round ${round}: b again`)
        expect(stored(), `round ${round}: b again`).toEqual({
          [WORK]: { raw: [] },
        })
      }
    })
  })

  it('right to left, the mirror: the first page read stands alone and pairing restarts at the next', async () => {
    await reader('rtl', 2)
    await outsideAct(async () => {
      await reads('page 4 | page 3', 'start')
      await userEvent.keyboard('{ArrowLeft}')
      await reads(
        'page 6 | page 5',
        'the arrow lands on the pair at slots 4 and 5',
      )
      await userEvent.keyboard('b')
      await reads('(page 5) | page 5', 'b')
      expect(stored(), 'b').toEqual({ [WORK]: { raw: [5] } })
      await userEvent.keyboard('{ArrowLeft}')
      await reads('page 7 | page 6', '←')
      await userEvent.keyboard('{ArrowRight}')
      await reads('(page 5) | page 5', '→')
      await userEvent.keyboard('b')
      await reads('page 6 | page 5', 'b again')
      expect(stored(), 'b again').toEqual({ [WORK]: { raw: [] } })
    })
  })

  /**
   * A restore, a switch to two-page mode or a swap can leave the reader on
   * a pair's second slot: `b` there stands the pair's first page alone and
   * keeps it on screen, and a second `b` undoes it.
   */
  it('from a pair’s second slot, a restored place, b stands the pair’s first page alone, and b again undoes it', async () => {
    await reader('ltr', 5)
    await outsideAct(async () => {
      await reads('page 5 | page 6', 'start, on the pair at slots 4 and 5')
      await userEvent.keyboard('b')
      await reads('page 5 | (page 5)', 'b')
      expect(stored(), 'b').toEqual({ [WORK]: { raw: [5] } })
      await userEvent.keyboard('b')
      await reads('page 5 | page 6', 'b again')
      expect(stored(), 'b again').toEqual({ [WORK]: { raw: [] } })
    })
  })

  /**
   * O433: the second of those three ways. One page at slot 5 is the
   * precondition that names the slot, since the pair drawn after the switch
   * looks the same from either of its slots.
   */
  it('from a pair’s second slot, after a switch to two pages, b stands the pair’s first page alone, and b again undoes it', async () => {
    localStorage.setItem(
      'taiyaku.prefs.layout',
      JSON.stringify({ mode: 'single' }),
    )
    await reader('ltr', 5)
    await outsideAct(async () => {
      await reads('page 6', 'start, one page at slot 5')
      // Tab puts the bars up, and the Layout control is in the top bar. Keys
      // reach it, not a click: a pointer press ends the keyboard's hold on
      // the bars (`focus.ts`'s `useKeyboardBars`), and Escape would then
      // leave the reader rather than put focus back on the page.
      await userEvent.tab()
      const two = await button('Two pages')
      for (let i = 0; i < 30 && focused() !== 'Two pages'; i++) {
        await userEvent.tab()
      }
      expect(focused(), 'Tab reaches Two pages').toBe('Two pages')
      await userEvent.keyboard('{Enter}')
      await until(() => two.getAttribute('aria-pressed') === 'true')
      await userEvent.keyboard('{Escape}')
      await reads('page 5 | page 6', 'two pages, on the pair at slots 4 and 5')
      expect(focused(), 'Escape leaves focus on the page').toBe('page')
      // Still slot 5: the switch moved nothing.
      await savesNothing(0, 'the switch')
      await userEvent.keyboard('b')
      await reads('page 5 | (page 5)', 'b')
      expect(stored(), 'b').toEqual({ [WORK]: { raw: [5] } })
      await saves(0, { edition: 'raw', slot: 4 }, 'b')
      await userEvent.keyboard('b')
      await reads('page 5 | page 6', 'b again')
      expect(stored(), 'b again').toEqual({ [WORK]: { raw: [] } })
      await savesNothing(1, 'b again')
    })
  })

  /**
   * O433: the third. Here a swap keeps the pairs (`alignedPairs.ts`), so it
   * leaves the reader on a second slot only from one: raw slot 5, restored,
   * the second of `(4, 5)`. English has three pages ahead, so that is English
   * slot 8, the second of `(7, 8)`, and slot 5 is in another English pair,
   * where a press read from the authority's slot would break. The press makes
   * English the reading authority (`navigate`), where the swap alone moved
   * nothing.
   */
  it('from a pair’s second slot, after a swap, b stands the swapped-to edition’s first page alone there, and b again undoes it', async () => {
    const english = PAGES + 3
    ports.workDetail.mockResolvedValue(volume(english))
    const pairs: Record<string, number> = {}
    for (let i = 0; i < PAGES; i++) {
      pairs[`raw|en|${i}`] = i + 3
      pairs[`en|raw|${i + 3}`] = i
    }
    ports.wasmResolver.mockImplementation(async () =>
      fakeResolver({ raw: whole(PAGES), en: whole(english) }, pairs),
    )
    await reader('ltr', 5)
    await outsideAct(async () => {
      await readsIn('raw', 'page 5 | page 6', 'start, raw slots 4 and 5')
      await userEvent.keyboard(' ')
      await readsIn('en', 'page 8 | page 9', 'Space, English slots 7 and 8')
      await savesNothing(0, 'a swap is no move')
      await userEvent.keyboard('b')
      await readsIn('en', 'page 8 | (page 8)', 'b')
      expect(stored(), 'b').toEqual({ [WORK]: { en: [8] } })
      await saves(0, { edition: 'en', slot: 7 }, 'b')
      await userEvent.keyboard('b')
      await readsIn('en', 'page 8 | page 9', 'b again')
      expect(stored(), 'b again').toEqual({ [WORK]: { en: [] } })
      await savesNothing(1, 'b again')
    })
  })

  it('a pair at an odd slot realigns at its own second slot', async () => {
    // A break at 5: `(0,1), (2,3), 4, (5,6), (7,8), (9,10), 11`.
    await reader('ltr', 7, [5])
    await outsideAct(async () => {
      await reads('page 8 | page 9', 'start')
      await userEvent.keyboard('b')
      await reads('page 8 | (page 8)', 'b')
      expect(stored()).toEqual({ [WORK]: { raw: [5, 8] } })
    })
  })

  it('at the last page standing alone, b stores nothing', async () => {
    await reader('ltr', 11, [5])
    await outsideAct(async () => {
      await reads('page 12 | (page 12)', 'start')
      const before = localStorage.getItem(REGROUP)
      await userEvent.keyboard('b')
      await new Promise((r) => setTimeout(r, 200))
      expect(localStorage.getItem(REGROUP)).toBe(before)
      expect(onScreen()).toBe('page 12 | (page 12)')
    })
  })

  /**
   * The last pair on screen is the volume read to its end (O809): an arrow
   * onto it writes the last slot, though the reader stands on its first, and
   * an arrow off it writes the slot it lands on.
   */
  it('left to right: an arrow onto the last pair saves the last slot, and an arrow back saves where it lands', async () => {
    ports.pageArtwork = true
    await reader('ltr', 8)
    await outsideAct(async () => {
      await reads('page 9 | page 10', 'start')
      await userEvent.keyboard('{ArrowRight}')
      await reads('page 11 | page 12', 'the arrow lands on the last pair')
      await finalArtwork()
      await saves(0, { edition: 'raw', slot: PAGES - 1 }, '→')
      await userEvent.keyboard('{ArrowLeft}')
      await reads('page 9 | page 10', '←')
      await saves(1, { edition: 'raw', slot: 8 }, '←')
    })
  })

  it('right to left, the mirror: an arrow onto the last pair saves the last slot, and an arrow back saves where it lands', async () => {
    ports.pageArtwork = true
    await reader('rtl', 8)
    await outsideAct(async () => {
      await reads('page 10 | page 9', 'start')
      await userEvent.keyboard('{ArrowLeft}')
      await reads('page 12 | page 11', 'the arrow lands on the last pair')
      await finalArtwork()
      await saves(0, { edition: 'raw', slot: PAGES - 1 }, '←')
      await userEvent.keyboard('{ArrowRight}')
      await reads('page 10 | page 9', '→')
      await saves(1, { edition: 'raw', slot: 8 }, '→')
    })
  })
})

describe('two-page spread sizing and RTL solo placement (O892, O893)', () => {
  it('places an odd-length RTL volume’s final solo page in the right cell, hides the left, and completes at slot 2 (O893)', async () => {
    ports.pageArtwork = true
    useEdition(whole(3))
    await reader('rtl', 0)
    await outsideAct(async () => {
      await reads('page 2 | page 1', 'start')
      await userEvent.keyboard('{ArrowLeft}')
      await reads('(page 3) | page 3', 'solo final page')
      const imgs = [
        ...document.querySelectorAll<HTMLImageElement>(
          '[data-reader-page] img',
        ),
      ].sort(
        (a, b) =>
          a.getBoundingClientRect().left - b.getBoundingClientRect().left,
      )
      expect(imgs).toHaveLength(2)
      const [leftImg, rightImg] = imgs
      await until(
        () =>
          rightImg.complete &&
          rightImg.naturalWidth > 0 &&
          /page%202%3C%2Ftitle/.test(rightImg.currentSrc),
      )
      const leftCell = leftImg.closest(
        '[aria-hidden="true"]',
      ) as HTMLElement | null
      expect(leftCell).not.toBeNull()
      expect(getComputedStyle(leftCell!).visibility).toBe('hidden')
      expect(rightImg.closest('[aria-hidden="true"]')).toBeNull()
      expect(getComputedStyle(rightImg).visibility).toBe('visible')
      expect(rightImg.getBoundingClientRect().left).toBeGreaterThanOrEqual(700)
      expect(leftImg.hasAttribute('data-comic-end-cell')).toBe(false)
      expect(rightImg.hasAttribute('data-comic-end-cell')).toBe(true)
      await saves(0, { edition: 'raw', slot: 2 }, 'completes slot 2')
      expect(ports.putProgress.mock.calls[0]?.[1]).toMatchObject({
        edition: 'raw',
        slot: 2,
        end: { kind: 'comic', at: { sha256: 'raw', nth: 0, page: 2 } },
      })
    })
  })

  it('draws the annotation region and margin tab inside the right half on an RTL solo page (O893)', async () => {
    ports.pageArtwork = true
    useEdition(whole(3))
    ports.getNotes.mockResolvedValue({
      doc: {
        work: WORK,
        notes: [
          {
            id: 'note-rtl-solo',
            edition: 'raw',
            slot: 2,
            region: { x: 0.1, y: 0.2, w: 0.4, h: 0.3 },
            body: 'rtl solo note',
            created: '2026-01-01T00:00:00.000Z',
            updated: '2026-01-01T00:00:00.000Z',
          },
        ],
      },
      etag: 'n1',
    })
    await reader('rtl', 0)
    await outsideAct(async () => {
      await reads('page 2 | page 1', 'start')
      await userEvent.keyboard('{ArrowLeft}')
      await reads('(page 3) | page 3', 'solo final page')
      await userEvent.keyboard('r')
      await until(
        () =>
          document.querySelector('button[aria-label="Note: rtl solo note"]') !==
            null &&
          [...document.querySelectorAll('[data-reader-page] p')].some(
            (p) => p.textContent === 'rtl solo note',
          ),
      )
      const tab = document.querySelector<HTMLButtonElement>(
        'button[aria-label="Note: rtl solo note"]',
      )!
      const tabRect = tab.getBoundingClientRect()
      const regionRect = [...document.querySelectorAll('[data-reader-page] p')]
        .find((p) => p.textContent === 'rtl solo note')!
        .parentElement!.getBoundingClientRect()
      expect(tabRect.left).toBeGreaterThanOrEqual(700)
      expect(tabRect.right).toBeLessThanOrEqual(1440)
      expect(regionRect.left).toBeGreaterThanOrEqual(700)
      expect(regionRect.right).toBeLessThanOrEqual(1440)
    })
  })

  it('opened cold on a pair, draws neither page until both have decoded, then both in one frame, with the second cell’s note over its own page', async () => {
    ports.pageArtwork = true
    ports.getNotes.mockResolvedValue({
      doc: {
        work: WORK,
        notes: [
          {
            id: 'note-first-page',
            edition: 'raw',
            slot: 0,
            region: { x: 0.1, y: 0.2, w: 0.4, h: 0.3 },
            body: 'first page note',
            created: '2026-01-01T00:00:00.000Z',
            updated: '2026-01-01T00:00:00.000Z',
          },
        ],
      },
      etag: 'n1',
    })
    // Page 2, the left cell's, decodes only once the test lets it.
    let release!: () => void
    const held = new Promise<void>((resolve) => {
      release = resolve
    })
    const decoded: string[] = []
    const decode = HTMLImageElement.prototype.decode
    const spy = vi
      .spyOn(HTMLImageElement.prototype, 'decode')
      .mockImplementation(async function (this: HTMLImageElement) {
        const title = decodeURIComponent(this.src).match(/page \d+/)?.[0] ?? ''
        if (title === 'page 1') await held
        await decode.call(this)
        decoded.push(title)
      })
    onTestFinished(() => spy.mockRestore())

    /** How many pages are painted: shown, with a source that has loaded. */
    const painted = () =>
      [
        ...document.querySelectorAll<HTMLImageElement>(
          '[data-reader-page] img',
        ),
      ].filter(
        (img) =>
          getComputedStyle(img).visibility === 'visible' &&
          img.complete &&
          img.naturalWidth > 0,
      ).length
    const noted = () =>
      document.querySelector<HTMLButtonElement>(
        'button[aria-label="Note: first page note"]',
      )
    const frame = () => new Promise((r) => requestAnimationFrame(r))

    await reader('rtl', 0)
    await outsideAct(async () => {
      await until(() => decoded.includes('page 0'))
      // Frames enough for the decoded half to have been drawn on its own.
      const waiting: number[] = []
      for (let i = 0; i < 10; i++) {
        await frame()
        waiting.push(painted())
      }
      expect(new Set(waiting)).toEqual(new Set([0]))
      expect(noted()).toBeNull()

      const after: number[] = []
      release()
      const deadline = performance.now() + 2000
      while (painted() < 2 && performance.now() < deadline) {
        await frame()
        after.push(painted())
      }
      expect(after.at(-1)).toBe(2)
      expect(after).not.toContain(1)

      await until(() => noted() !== null)
      const tab = noted()!.getBoundingClientRect()
      expect(tab.left).toBeGreaterThanOrEqual(700)
      expect(tab.right).toBeLessThanOrEqual(1440)
    })
  })

  // The pair comes back at the place it left, so the record of what is drawn
  // already names both its pages when its cells mount and hold.
  it.each(['One page', 'Scroll through the pages'])(
    'keeps a note over its own page through %s and back to two pages',
    async (away) => {
      ports.pageArtwork = true
      ports.getNotes.mockResolvedValue({
        doc: {
          work: WORK,
          notes: [
            {
              id: 'note-first-page',
              edition: 'raw',
              slot: 0,
              region: { x: 0.1, y: 0.2, w: 0.4, h: 0.3 },
              body: 'first page note',
              created: '2026-01-01T00:00:00.000Z',
              updated: '2026-01-01T00:00:00.000Z',
            },
          ],
        },
        etag: 'n1',
      })
      const tabLeft = () =>
        document
          .querySelector('button[aria-label="Note: first page note"]')
          ?.getBoundingClientRect().left
      await reader('rtl', 0)
      await outsideAct(async () => {
        await until(() => (tabLeft() ?? 0) >= 700)
        const at = tabLeft()
        await userEvent.keyboard('{Tab}')
        ;(await button(away)).click()
        await until(() => tabLeft() !== at)
        ;(await button('Two pages')).click()
        await reads('page 2 | page 1', 'back in two pages')
        await until(() => tabLeft() === at)
      })
    },
  )

  // Every state the page area is left in is read, commit by commit: a frame
  // between two commits is drawn, however soon the second one follows.
  it.each(['ltr', 'rtl'] as const)(
    'turns from one group to the next in one step, whatever their shapes, %s',
    async (reading) => {
      ports.pageArtwork = true
      useEdition(
        [
          { page: 0 },
          { page: 1 },
          { page: 2, half: 'L' },
          { page: 2, half: 'R' },
          { page: 3 },
          { page: 4 },
          { page: 5 },
          { page: 6 },
        ],
        7,
      )
      /** What is on screen: each shown cell's page, box and the edge its page is pulled to. */
      const state = () =>
        [
          ...document.querySelectorAll<HTMLImageElement>(
            '[data-reader-page] img',
          ),
        ]
          .map((img) => {
            const box = img.parentElement!.getBoundingClientRect()
            if (img.closest('[aria-hidden="true"]') || box.width === 0)
              return ''
            const title = decodeURIComponent(
              img.getAttribute('src') ?? '',
            ).match(/page \d+/)?.[0]
            return `${title} ${Math.round(box.left)}+${Math.round(box.width)} ${img.style.objectPosition}`
          })
          .filter((cell) => cell !== '')
          .join(' | ')

      // A break before the last slot leaves each of the last two pages alone.
      await reader(reading, 0, [7])
      const on = reading === 'ltr' ? '{ArrowRight}' : '{ArrowLeft}'
      const back = reading === 'ltr' ? '{ArrowLeft}' : '{ArrowRight}'
      const area = document.querySelector('[data-reader-page]') as HTMLElement
      await outsideAct(async () => {
        await until(
          () => state().includes('page 0') && state().includes('page 1'),
        )
        const turns: string[][] = []
        for (const key of [on, on, on, on, back, back, back, back]) {
          const before = state()
          const seen = [before]
          const observer = new MutationObserver(() => {
            const now = state()
            if (now !== seen.at(-1)) seen.push(now)
          })
          observer.observe(area, { subtree: true, attributes: true })
          await userEvent.keyboard(key)
          await until(() => state() !== before)
          await new Promise((r) => setTimeout(r, 150))
          observer.disconnect()
          turns.push(seen)
        }
        expect(turns.map((seen) => seen.length)).toEqual(Array(8).fill(2))
        // Pair, spread, pair, lone page, lone page, and the same way back.
        expect(turns.map((seen) => seen[1].split(' | ').length)).toEqual([
          1, 2, 1, 1, 1, 2, 1, 2,
        ])
      })
    },
  )

  it('fetches an ordinary pair at ?w=1024 and a joined spread at ?w=1536 spanning full width in two-page mode (O892)', async () => {
    useEdition(
      [
        { page: 0 },
        { page: 1 },
        { page: 2, half: 'L' },
        { page: 2, half: 'R' },
      ],
      3,
    )
    await reader('ltr', 0)
    await outsideAct(async () => {
      await reads('page 1 | page 2', 'ordinary pair')
      const pairImgs = [
        ...document.querySelectorAll<HTMLImageElement>(
          '[data-reader-page] img',
        ),
      ]
      expect(pairImgs).toHaveLength(2)
      // The words come at once; the pair's sources once both have decoded.
      await until(() => pairImgs.every((img) => img.hasAttribute('src')))
      for (const img of pairImgs) {
        expect(img.getAttribute('src')).toContain('?w=1024')
      }
      await userEvent.keyboard('{ArrowRight}')
      await reads('page 3 L | (page 3 R)', 'joined spread')
      const spreadImg = [
        ...document.querySelectorAll<HTMLImageElement>(
          '[data-reader-page] img',
        ),
      ].find((img) => img.closest('[aria-hidden="true"]') === null)!
      expect(spreadImg.getAttribute('src')).toContain('?w=1536')
      expect(spreadImg.getBoundingClientRect().width).toBeGreaterThanOrEqual(
        1400,
      )
    })
  })
})
