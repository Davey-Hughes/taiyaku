import { act } from 'react'
import { afterAll, describe, expect, it, onTestFinished, vi } from 'vitest'
import { page, server } from 'vitest/browser'
import type { Book, Link } from '../src/book'
import { BookReader } from '../src/BookReader'
import {
  type Anchor,
  matchShows,
  resumeBlock,
  shows,
  topOf,
} from '../src/bookPages'
import '../src/index.css'
import { mount } from './support/mount'
import { servedImages } from './support/servedImages'

vi.mock('../src/Account', () => ({ Account: () => null }))

// Each test's figures at addresses of their own, so none is drawn from the
// image cache an earlier test filled, fetched from `servedImages`, which sees
// every request the browser makes and can hold one's bytes back.
const addresses = vi.hoisted(() => ({
  run: '',
  /** A served image's picture, width by height, where not 400 by 300. */
  sizes: {} as Record<number, [number, number]>,
}))
vi.mock('../src/book', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/book')>()),
  bookImageUrl: (_work: string, _edition: string, image: number) => {
    const [width, height] = addresses.sizes[image] ?? [400, 300]
    return `/served-image.svg?run=${addresses.run}&image=${image}&width=${width}&height=${height}`
  },
}))

/**
 * Which of a paged book's figures are fetched as the book opens, and which
 * as the reader nears them (O332); `figureLoading` says why. Each engine's
 * own `loading="lazy"` decides how near is near, so `vite.config.ts` runs
 * this file in WebKit and Firefox as well as Chromium, and nothing here
 * drives a DevTools session.
 */

const WORDS =
  'It was a bright cold day in April, and the clocks were striking thirteen. '

/** Eighty blocks, block 70 a heading. */
const eighty = Array.from({ length: 80 }, (_, i) => {
  const text =
    i === 70 ? 'Chapter Two' : `Block ${i}. ${WORDS.repeat(9 + (i % 5))}`
  return {
    text,
    heading: i === 70,
    sentences: [[0, text.length]] as [number, number][],
  }
})

const edition = {
  label: 'English',
  language: 'en',
  blocks: eighty,
}

/**
 * `eighty`, a figure `/book` sizes, 400 by 300, before every fifth block
 * from block 3 and before blocks 71, 73 and 78. A full-page plate before
 * the heading starts its page, so the figure just after the heading is on
 * the page the contents go to in every engine.
 */
const plates = {
  title: 'Figured',
  hub: 'en',
  editions: {
    en: {
      ...edition,
      figures: [
        ...[...Array.from({ length: 14 }, (_, k) => 3 + 5 * k), 71, 73, 78].map(
          (before, image) => ({
            before,
            image,
            alt: `figure ${image}`,
            width: 400,
            height: 300,
          }),
        ),
        { before: 70, image: 17, alt: 'figure 17', page: true },
      ].sort((a, b) => a.before - b.before),
    },
  },
  alignments: [],
} satisfies Book

/** `plates`' figures `/book` sizes, which are the ones fetched lazily. */
const sized = new Set(
  plates.editions.en.figures.flatMap((figure) =>
    'width' in figure ? [figure.image] : [],
  ),
)

/**
 * `eighty`, saved at block 40: a cover; a figure `/book` sizes before each
 * block from 37 to 45, about the place; and far from it a full-page plate and
 * a figure `/book` has no size for.
 */
const opening = {
  title: 'Figured',
  hub: 'en',
  editions: {
    en: {
      ...edition,
      figures: [
        {
          before: 0,
          image: 0,
          alt: 'figure 0',
          width: 600,
          height: 800,
          page: true,
        },
        {
          before: 5,
          image: 1,
          alt: 'figure 1',
          width: 600,
          height: 800,
          page: true,
        },
        ...Array.from({ length: 9 }, (_, k) => ({
          before: 37 + k,
          image: 2 + k,
          alt: `figure ${2 + k}`,
          width: 400,
          height: 300,
        })),
        { before: 78, image: 11, alt: 'figure 11' },
      ],
    },
  },
  alignments: [],
} satisfies Book

/**
 * The paged layouts: one page, two side by side, set vertically, and
 * compared beside a second edition.
 */
type Layout = 'one page' | 'two pages' | 'vertical' | 'compared'
const LAYOUTS: Layout[] = ['one page', 'two pages', 'vertical', 'compared']

const JAPANESE =
  '吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。'

/**
 * `payload` as `layout` lays it out: set vertically, its words Japanese, or
 * compared beside a French edition of the same words, aligned block by block.
 */
function laidOut(payload: Book, layout: Layout): Book {
  const en = payload.editions.en
  if (layout === 'vertical') {
    return {
      ...payload,
      editions: {
        en: {
          ...en,
          language: 'ja',
          blocks: en.blocks.map((block, i) => {
            const text = block.heading
              ? '第二章'
              : `第${i}節。${JAPANESE.repeat(8 + (i % 5))}`
            return { ...block, text, sentences: [[0, text.length]] }
          }),
        },
      },
    }
  }
  if (layout === 'compared') {
    const links = en.blocks.map((_, i): Link => [i, i + 1, i, i + 1])
    return {
      ...payload,
      editions: {
        ...payload.editions,
        fr: { label: 'French', language: 'fr', blocks: en.blocks },
      },
      alignments: [{ to: 'fr', links, sentences: links, pins: [] }],
    }
  }
  return payload
}

afterAll(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
  localStorage.removeItem('taiyaku.prefs.book-text')
  vi.unstubAllGlobals()
})

/** Three frames inside `act`, for what a placing sent to be drawn and the scroll it sent to be heard. */
async function settled() {
  for (let i = 0; i < 3; i++) {
    await act(() => new Promise((done) => requestAnimationFrame(done)))
  }
}

/** `key` pressed on the window, and what it drew settled. */
async function pressed(key: string) {
  await act(async () => {
    window.dispatchEvent(
      new KeyboardEvent('keydown', { key, cancelable: true, bubbles: true }),
    )
  })
  await settled()
}

/** Whether `check` holds within `ms`, asked once a frame. */
async function until(check: () => boolean, ms = 3000): Promise<boolean> {
  const deadline = performance.now() + ms
  while (performance.now() < deadline) {
    if (check()) return true
    await settled()
  }
  return check()
}

/** Time for a request the browser was going to make to be made and heard. */
async function waited(ms: number) {
  await act(() => new Promise((done) => setTimeout(done, ms)))
  await settled()
}

/**
 * The reader, paged as `layout` says, open on block `slot` of `payload`,
 * its images served with the bytes of `held` kept back from page load; its
 * text.
 */
async function opened(
  slot: number,
  payload: Book,
  {
    held = [],
    sizes = {},
    layout = 'one page',
  }: {
    held?: number[]
    sizes?: Record<number, [number, number]>
    /**
     * How the book is paged (`laidOut` gives its words): two pages side by
     * side open in an iPad's window held landscape, every other layout in a
     * 1000 by 700 window.
     */
    layout?: Layout
  } = {},
): Promise<HTMLElement> {
  const twoPages = layout === 'two pages'
  const run = crypto.randomUUID()
  addresses.run = run
  addresses.sizes = sizes
  await servedImages.serve(run, held)
  onTestFinished(() => servedImages.stop(run))
  await page.viewport(twoPages ? 1180 : 1000, twoPages ? 820 : 700)
  // Heard before the reader mounts: a resize heard once a compared book is open
  // goes back to its row's start, which can be a page before the block saved.
  await settled()
  localStorage.setItem(
    'taiyaku.prefs.book-layout',
    JSON.stringify(
      twoPages
        ? { paged: true, twoPages }
        : layout === 'compared'
          ? { paged: true, mode: 'compare' }
          : { paged: true },
    ),
  )
  if (layout === 'vertical') {
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ writingDirection: 'vertical' }),
    )
  } else {
    localStorage.removeItem('taiyaku.prefs.book-text')
  }
  const sent = laidOut(payload, layout)
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string, init?: RequestInit) => {
      if (url === '/api/works/w/book') return Response.json(sent)
      if (url === '/api/works/w/notes') {
        return Response.json(
          { work: 'w', notes: [] },
          { headers: { etag: '"n"' } },
        )
      }
      if (init?.method === 'PUT') return new Response(null, { status: 204 })
      return Response.json({
        positions: [{ edition: 'en', slot, updated: 'now' }],
      })
    }),
  )
  const host = mount(
    <div style={{ position: 'fixed', inset: 0 }}>
      <BookReader work="w" onLeave={() => {}} />
    </div>,
  )
  for (
    let i = 0;
    i < 100 && !host.querySelector(`[data-block="${slot}"]`);
    i++
  ) {
    await act(() => new Promise((done) => setTimeout(done, 10)))
  }
  await act(() => document.fonts.ready)
  await settled()
  return host.querySelector('.book-text') as HTMLElement
}

const figures = (text: HTMLElement) => [...text.querySelectorAll('img')]

/**
 * Whether the reader opens `layout` away from the saved block in this
 * engine, whatever its figures' loading: WebKit does so for a vertical single
 * page (O830), so a case about the place opened cannot run there.
 */
const opensElsewhere = (layout: Layout) =>
  layout === 'vertical' && server.browser === 'webkit'
const OPENS_ELSEWHERE =
  'O830: WebKit does not open a vertical single page at the saved block'

/**
 * Whether block `block`'s first character is on the screen shown: compared,
 * in the column read, since a row's blocks are not drawn on their own there.
 */
const startShown = (text: HTMLElement, block: number) =>
  matchShows(text, { block, start: 0 })

/** The figure drawing image `image`, found by its alt. */
function figureOf(text: HTMLElement, image: number): HTMLImageElement {
  const found = text.querySelector<HTMLImageElement>(
    `img[alt="figure ${image}"]`,
  )
  if (!found) throw new Error(`no figure ${image}`)
  return found
}

/** The image a figure draws, read back from its alt. */
const imageOf = (element: HTMLImageElement) =>
  Number(element.alt.replace('figure ', ''))

/** Whether `image` is drawn inside the text's box, on the page or screen shown. */
function onScreen(text: HTMLElement, image: HTMLElement): boolean {
  const box = image.getBoundingClientRect()
  const screen = text.getBoundingClientRect()
  return (
    box.right > screen.left &&
    box.left < screen.right &&
    box.bottom > screen.top &&
    box.top < screen.bottom
  )
}

/** How far `image` lies off the text's screen, in pixels; 0 where it is on it. */
function offScreenBy(text: HTMLElement, image: HTMLElement): number {
  const box = image.getBoundingClientRect()
  const screen = text.getBoundingClientRect()
  return Math.max(
    0,
    screen.left - box.right,
    box.left - screen.right,
    screen.top - box.bottom,
    box.top - screen.bottom,
  )
}

/**
 * Further off the screen than any of the three engines asks for a lazy image
 * ahead of need, so a figure this far that was asked for at the open was
 * asked for eagerly.
 */
const FAR = 5000

/** The progress line's readout, its page and page count; the bars must be shown. */
const readout = (text: HTMLElement) =>
  text
    .closest('.book-reader')
    ?.querySelector('[aria-valuetext]')
    ?.getAttribute('aria-valuetext')

/** Whether the browser asks for `image` of `run` within `ms`. */
async function askedFor(run: string, image: number, ms = 3000) {
  const deadline = performance.now() + ms
  while (performance.now() < deadline) {
    if ((await servedImages.asked(run)).includes(image)) return true
    await settled()
  }
  return (await servedImages.asked(run)).includes(image)
}

/** The place the reader last saved, as it sent it. */
const lastSaved = () =>
  vi
    .mocked(fetch)
    .mock.calls.flatMap(([url, init]) =>
      url === '/api/works/w/progress' && init?.method === 'PUT'
        ? [JSON.parse(String(init.body))]
        : [],
    )
    .at(-1)

/**
 * The place read, the block a save names that page by, the page and page
 * count, and where `plate` is drawn or kept.
 */
function viewOf(text: HTMLElement, plate: HTMLImageElement) {
  const { x, y, width, height } = plate.getBoundingClientRect()
  return {
    place: topOf(text),
    saves: resumeBlock(text),
    readout: readout(text),
    box: { x, y, width, height },
  }
}

/**
 * The reader open on `plates` at block `slot`, the bars shown, with the bytes
 * of figure `image`, many pages off, held back from page load: the text, the
 * plate, and the run serving it.
 */
async function heldPlate(slot: number, image: number) {
  const text = await opened(slot, plates, { held: [image] })
  const run = addresses.run
  await pressed('Tab')
  const plate = figureOf(text, image)
  await waited(300)
  expect(offScreenBy(text, plate), 'the plate, at the open').toBeGreaterThan(
    FAR,
  )
  // Fetched lazily, so nothing may ask for it before the reader moves
  // towards it.
  expect(plate.loading, 'the plate').toBe('lazy')
  expect(await servedImages.asked(run), 'asked for at the open').not.toContain(
    image,
  )
  return { text, plate, run }
}

/**
 * `plate`, on screen with its bytes held back since the book opened: the
 * place, the place saved, the page count and its kept box stay put while it
 * waits and once its bytes come and it is drawn. The view it was held in.
 */
async function heldThenDrawn(
  text: HTMLElement,
  run: string,
  plate: HTMLImageElement,
) {
  expect(onScreen(text, plate), 'the plate on screen').toBe(true)
  expect(await askedFor(run, imageOf(plate)), 'the plate asked for').toBe(true)
  expect(plate.naturalWidth, 'its bytes held back').toBe(0)
  const held = viewOf(text, plate)
  expect(held.readout).toMatch(/^pages? [\d–]+ of \d+$/)
  expect(held.box.width * held.box.height, 'a box kept for it').toBeGreaterThan(
    0,
  )
  // Long enough for the place moved to to be saved.
  await waited(1150)
  expect(viewOf(text, plate), 'while its bytes are held').toEqual(held)
  const saved = lastSaved()
  expect(saved, 'the place moved to, saved').toEqual(
    expect.objectContaining({
      edition: 'en',
      slot: held.saves,
    }),
  )
  await act(() => servedImages.release(run, imageOf(plate)))
  expect(await until(() => plate.naturalWidth > 0), 'its bytes come').toBe(true)
  await act(() => plate.decode())
  await settled()
  expect([plate.naturalWidth, plate.naturalHeight]).toEqual([400, 300])
  expect(viewOf(text, plate), 'once it is drawn').toEqual(held)
  await waited(1150)
  expect(lastSaved(), 'the place saved, once it is drawn').toEqual(saved)
  return held
}

/**
 * Pages back with PageUp at a quick reader's pace until the text stops
 * moving: each turn's place as it was made and whether it is still the place
 * once the figures the turn brought near have had time to load, the presses
 * made, and the figures fetched lazily that loaded on the way.
 */
async function pagedBack(text: HTMLElement) {
  const turns: { turned: Anchor; now: Anchor; held: boolean }[] = []
  const lazy: string[] = []
  const heard = (event: Event) => {
    const image = event.target as HTMLImageElement
    if (image.loading === 'lazy') lazy.push(image.alt)
  }
  text.addEventListener('load', heard, true)
  let presses = 0
  for (let i = 0; i < 120; i++) {
    const from = `${text.scrollLeft},${text.scrollTop}`
    await act(async () => {
      window.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'PageUp',
          cancelable: true,
          bubbles: true,
        }),
      )
    })
    presses++
    // Read before a frame passes, so before anything the turn brought near
    // can have loaded.
    const turned = topOf(text)
    await settled()
    if (`${text.scrollLeft},${text.scrollTop}` === from) break
    await new Promise((done) => setTimeout(done, 200))
    await settled()
    const now = topOf(text)
    turns.push({
      turned,
      now,
      held: now.block === turned.block && now.at === turned.at,
    })
  }
  text.removeEventListener('load', heard, true)
  return { turns, presses, lazy }
}

describe('a paged book’s sized figures', () => {
  it.for(LAYOUTS)(
    'several pages from the place are not asked for as the book opens, %s',
    async (layout, { skip }) => {
      skip(opensElsewhere(layout), OPENS_ELSEWHERE)
      const text = await opened(40, plates, { layout })
      expect(startShown(text, 40), 'opened at block 40').toBe(true)
      await waited(300)
      const far = figures(text).filter(
        (image) => sized.has(imageOf(image)) && offScreenBy(text, image) > FAR,
      )
      // Behind and ahead in reading order, which runs a different way on the
      // screen in each layout.
      const place = text.querySelector('[data-block="40"]') as HTMLElement
      const behind = (image: HTMLElement) =>
        (image.compareDocumentPosition(place) &
          Node.DOCUMENT_POSITION_FOLLOWING) !==
        0
      expect(far.some(behind), 'one far behind the place').toBe(true)
      expect(
        far.some((image) => !behind(image)),
        'one far ahead of it',
      ).toBe(true)
      const asked = await servedImages.asked(addresses.run)
      expect(
        far.map(imageOf).filter((image) => asked.includes(image)),
        'far figures asked for as the book opened',
      ).toEqual([])
    },
  )

  it.for(LAYOUTS)(
    'leave the cover, the opening page’s, a full-page plate and one without a size eager, %s',
    async (layout, { skip }) => {
      skip(opensElsewhere(layout), OPENS_ELSEWHERE)
      const text = await opened(40, opening, {
        sizes: { 0: [600, 800], 1: [600, 800] },
        layout,
      })
      const screen = text.getBoundingClientRect()
      const shown = figures(text).filter((image) => onScreen(text, image))
      expect(shown.length, 'figures on the opening page').toBeGreaterThan(0)
      if (layout === 'two pages') {
        const middle = (screen.left + screen.right) / 2
        expect(
          shown.some((image) => image.getBoundingClientRect().right <= middle),
          'one on the left page',
        ).toBe(true)
        expect(
          shown.some((image) => image.getBoundingClientRect().left >= middle),
          'one on the right page',
        ).toBe(true)
      }
      const far = [0, 1, 11].map((image) => figureOf(text, image))
      for (const image of far) {
        expect(offScreenBy(text, image), image.alt).toBeGreaterThan(FAR)
      }
      for (const image of [...far, ...shown]) {
        expect(image.loading, image.alt).toBe('eager')
        expect(
          await askedFor(addresses.run, imageOf(image)),
          `${image.alt} asked for`,
        ).toBe(true)
      }
    },
  )

  it('turned onto with its bytes held back keep the place, page count and box, and draw once they come', async () => {
    const { text, plate, run } = await heldPlate(40, 11)
    let before = { place: topOf(text), readout: readout(text) }
    for (let turns = 0; turns < 30 && !onScreen(text, plate); turns++) {
      before = { place: topOf(text), readout: readout(text) }
      await pressed('PageDown')
    }
    await heldThenDrawn(text, run, plate)

    await pressed('PageUp')
    expect(
      { place: topOf(text), readout: readout(text) },
      'turned back',
    ).toEqual(before)
  })

  it('jumped to with its bytes held back keep the place, page count and box, and draw once they come', async () => {
    const { text, plate, run } = await heldPlate(10, 14)
    await pressed('t')
    await act(async () => {
      document
        .querySelector<HTMLButtonElement>(
          '[role="dialog"][aria-label="Contents"] ol button',
        )
        ?.click()
    })
    await settled()
    await pressed('Escape')
    expect(shows(text, { block: 70, at: 0 }), 'the heading gone to').toBe(true)
    const held = await heldThenDrawn(text, run, plate)

    await pressed('PageUp')
    const count = (shown: string | null | undefined) => shown?.split(' of ')[1]
    expect(count(readout(text)), 'pages, turned back').toBe(count(held.readout))
    await pressed('PageDown')
    expect(
      { place: topOf(text), readout: readout(text) },
      'turned forward again',
    ).toEqual({ place: held.place, readout: held.readout })
  })

  it.for(LAYOUTS)(
    'place the reader nowhere as they load while the reader pages back, %s',
    { timeout: 60_000 },
    async (layout, { skip }) => {
      // Paged forward instead, each figure would load while still ahead of
      // the place, which places no one, so only a walk back asks this.
      skip(opensElsewhere(layout), OPENS_ELSEWHERE)
      const text = await opened(40, plates, { layout })
      expect(startShown(text, 40), 'opened at block 40').toBe(true)
      await waited(500)
      const placed = vi.spyOn(text, 'scrollTo')
      const { turns, presses, lazy } = await pagedBack(text)
      expect(startShown(text, 0), 'paged back to the start').toBe(true)
      expect(turns.length, 'pages turned back').toBeGreaterThan(5)
      expect(
        lazy,
        'figures fetched lazily, loaded while paging back',
      ).not.toEqual([])
      // A paged turn is one scroll of the text; the reader placed again after
      // a figure behind it loads would be a second.
      expect(placed, 'scrolls of the text').toHaveBeenCalledTimes(presses)
      expect(
        turns.filter(({ held }) => !held),
        'turns undone',
      ).toEqual([])
    },
  )
})
