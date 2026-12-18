import { afterAll, describe, expect, it, vi } from 'vitest'
import { server } from 'vitest/browser'
import type { Book } from '../src/book'
import '../src/index.css'
import { long } from './support/chapters'
import {
  firstLine,
  lineRects,
  onPage,
  type Page,
  pageOf,
  still,
} from './support/pageBreaks'
import {
  DESKTOP,
  opened,
  png,
  pressed,
  type View,
} from './support/spreadReader'

/**
 * A compared cell's opening line at a page break, in every engine
 * (`IN_EVERY_ENGINE` in `vite.config.ts`): each sets a row's cells across
 * pages by its own code, and WebKit moves a cell's opening past a break only
 * where the cell takes the move itself (notes: "Compared rows at a page
 * break"), so only a run in each sees where a line or a rule is drawn.
 */

vi.mock('../src/Account', () => ({ Account: () => null }))

// A picture `pair` did not draw is an image from nowhere, which fails at
// once: the dev server's proxy has no server behind it to ask.
const images = vi.hoisted(() => new Map<number, string>())
vi.mock('../src/book', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/book')>()),
  bookImageUrl: (_work: string, _edition: string, image: number) =>
    images.get(image) ?? 'data:,',
}))

/** Where the reader keeps the editions compared with work `w` (`columnsKey` in `BookReader.tsx`). */
const COLUMNS = 'taiyaku.book-columns.w'

// After every mount is torn down, since a reader saves its place as it goes,
// to the stubbed server rather than the real one.
afterAll(() => {
  images.clear()
  localStorage.removeItem('taiyaku.prefs.book-layout')
  localStorage.removeItem('taiyaku.prefs.book-text')
  localStorage.removeItem(COLUMNS)
  vi.unstubAllGlobals()
})

/** A phone held upright: compared, its rows stack, under `book.css`'s `max-width: 40rem`. */
const UPRIGHT: View = { name: '390 by 844', width: 390, height: 844 }

const TURNS = 12

interface Pairing {
  numbered: 'en' | 'fr' | 'none'
  columns?: 2 | 3
  /** One picture of `height` px opening every `every`th fr cell. */
  figures?: { every: number; height: number }
  /** Every row pinned, so that its first cell draws a rule too. */
  pinned?: boolean
}

// Clears `COLUMNS` for two editions so no case inherits another's selection.
function pair({
  numbered,
  columns = 2,
  figures,
  pinned = false,
}: Pairing): Book {
  images.clear()
  const book = long({ length: 1200, paired: true, short: true })
  const [toFr] = book.alignments
  // `de` is made from fr before fr is numbered or given pictures, and each
  // gives its edition new arrays rather than change those `de` shares, so
  // neither reaches `de`.
  if (columns === 3) {
    book.editions.de = { ...book.editions.fr, label: 'de', language: 'de' }
    book.alignments.push({ ...toFr, to: 'de', pins: [] })
    localStorage.setItem(COLUMNS, JSON.stringify(['fr', 'de']))
  } else {
    localStorage.removeItem(COLUMNS)
  }
  if (numbered !== 'none') {
    const edition = book.editions[numbered]
    edition.blocks = edition.blocks.map((block, i) => ({
      ...block,
      line: 1000 + i,
    }))
  }
  if (figures !== undefined) {
    const { every, height } = figures
    const fr = book.editions.fr
    const picture = png(300, height)
    fr.figures = Array.from(
      { length: Math.floor((fr.blocks.length - 1) / every) },
      (_, j) => {
        const k = j + 1
        images.set(k, picture)
        return {
          before: every * k,
          image: k,
          alt: `Picture ${k}`,
          width: 300,
          height,
          document: 0,
        }
      },
    )
  }
  if (pinned) {
    toFr.pins = book.editions[book.hub].blocks.map((_, i): [number, number] => [
      i,
      i,
    ])
  }
  return book
}

interface Case extends Pairing {
  size: number
  label: string
}

async function compared(
  view: View,
  c: Case,
  stacked: boolean,
): Promise<HTMLElement> {
  const text = await opened(
    view,
    pair(c),
    { mode: 'compare', paged: true },
    { textSize: c.size, page: 'dark' },
  )
  await document.fonts.ready
  await still(text)
  expect(
    matchMedia('(max-width: 40rem)').matches,
    `${server.browser}: rows stacked`,
  ).toBe(stacked)
  const columns = c.columns === 3 ? ['en', 'fr', 'de'] : ['en', 'fr']
  for (const row of text.querySelectorAll<HTMLElement>('.book-row')) {
    const said = `${server.browser}, row ${row.dataset.block}`
    expect(
      [...row.children].map((cell) => (cell as HTMLElement).dataset.column),
      `${said}: its cells`,
    ).toEqual(columns)
    expect(row.hasAttribute('data-pinned'), `${said}: pinned`).toBe(
      c.pinned === true,
    )
  }
  return text
}

async function walk(
  text: HTMLElement,
  look: (page: Page, turn: number) => void,
) {
  for (let turn = 0; turn < TURNS; turn++) {
    look(pageOf(text), turn)
    const left = text.scrollLeft
    await pressed('PageDown')
    await still(text)
    if (text.scrollLeft === left) break
  }
}

interface Opening {
  row: HTMLElement
  cell: HTMLElement
  line: DOMRect
}

/** First lines of text-opening cells on `page`; picture-opening cells have none. */
function openings(text: HTMLElement, page: Page): Opening[] {
  return [
    ...text.querySelectorAll<HTMLElement>('.book-row > .book-cell'),
  ].flatMap((cell) => {
    const block = cell.firstElementChild
    if (block === null || !block.matches('p, h2')) return []
    const line = firstLine(block)
    if (!onPage(line, page)) return []
    return [{ row: cell.parentElement as HTMLElement, cell, line }]
  })
}

function opensPage(line: DOMRect, page: Page): boolean {
  return line.top < page.top + line.height
}

function setAt(line: DOMRect, page: Page): string {
  return `from ${line.top.toFixed(2)} to ${line.bottom.toFixed(2)}, the page from ${page.top.toFixed(2)} to ${page.foot.toFixed(2)}`
}

async function wholeOnOnePage(view: View, c: Case, stacked: boolean) {
  const text = await compared(view, c, stacked)
  let opening = 0
  await walk(text, (page, turn) => {
    for (const { row, cell, line } of openings(text, page)) {
      const said = `${server.browser}, page ${turn + 1}, row ${row.dataset.block}, cell ${cell.dataset.column}: its opening line ${setAt(line, page)}`
      expect(line.top, said).toBeGreaterThanOrEqual(page.top - 0.5)
      expect(line.bottom, said).toBeLessThanOrEqual(page.foot + 0.5)
      // Page 1's top has no break above it, so only a later page's shows
      // where a line that met a break was set.
      if (turn > 0 && opensPage(line, page)) opening++
    }
  })
  expect(
    opening,
    `${server.browser}: opening lines opening a page after the first`,
  ).toBeGreaterThan(0)
}

/** Side by side on a desktop, at text sizes where a row's first line meets a page's foot. */
const SIDE: Case[] = [
  { size: 24, label: 'en numbered', numbered: 'en' },
  { size: 24, label: 'fr numbered', numbered: 'fr' },
  { size: 28, label: 'en numbered', numbered: 'en' },
  { size: 28, label: 'neither numbered', numbered: 'none' },
  {
    size: 28,
    label: 'en numbered, three editions',
    numbered: 'en',
    columns: 3,
  },
]

describe.each(SIDE)('side by side at 1440 by 900, $size px, $label', (c) => {
  it("sets every cell's opening line whole on one page", async () => {
    await wholeOnOnePage(DESKTOP, c, false)
  })

  it("starts a row's lines level", async () => {
    const text = await compared(DESKTOP, c, false)
    let opening = 0
    await walk(text, (page, turn) => {
      const rows = new Map<HTMLElement, Opening[]>()
      for (const open of openings(text, page)) {
        rows.set(open.row, [...(rows.get(open.row) ?? []), open])
      }
      for (const [row, open] of rows) {
        const said = `${server.browser}, page ${turn + 1}, row ${row.dataset.block}: opening lines from ${open.map(({ cell, line }) => `${cell.dataset.column} ${line.top.toFixed(2)}`).join(', ')}, the page from ${page.top.toFixed(2)}`
        expect(open.length, `${said}: cells opening on this page`).toBe(
          row.children.length,
        )
        const tops = open.map(({ line }) => line.top)
        expect(Math.max(...tops) - Math.min(...tops), said).toBeLessThanOrEqual(
          0.5,
        )
        if (turn > 0 && open.some(({ line }) => opensPage(line, page))) {
          opening++
        }
      }
    })
    expect(
      opening,
      `${server.browser}: rows opening a page after the first`,
    ).toBeGreaterThan(0)
  })
})

// Only the picture is checked, not its row: a cell that opens with a picture
// moves it alone, so the row's other cell can keep its first line before it.
const FIGURES: (Case & { figures: NonNullable<Pairing['figures']> })[] = [
  {
    size: 28,
    label: 'en numbered',
    numbered: 'en',
    figures: { every: 9, height: 200 },
  },
  {
    size: 18,
    label: 'en numbered',
    numbered: 'en',
    figures: { every: 9, height: 200 },
  },
]

describe.each(FIGURES)(
  'a picture opening a cell, side by side at 1440 by 900, $size px',
  (c) => {
    it('sets the picture whole on one page', async () => {
      const text = await compared(DESKTOP, c, false)
      let seen = 0
      await walk(text, (page, turn) => {
        for (const picture of text.querySelectorAll<HTMLElement>(
          '.book-cell > .book-figure:first-child img',
        )) {
          // Its own box on this page, not its bounding rect: WebKit gives a
          // picture split across a break a box on each page, and their
          // bounding rect runs from one page's top to the other's foot.
          const box = [...picture.getClientRects()].find((rect) =>
            onPage(rect, page),
          )
          if (box === undefined) continue
          const cell = picture.closest('.book-cell') as HTMLElement
          const row = cell.parentElement as HTMLElement
          const said = `${server.browser}, page ${turn + 1}, row ${row.dataset.block}, cell ${cell.dataset.column}: its picture ${setAt(box, page)}, ${box.height.toFixed(2)} px of its ${picture.offsetHeight}`
          expect(picture.offsetHeight, said).toBe(c.figures.height)
          expect(
            Math.abs(box.height - picture.offsetHeight),
            said,
          ).toBeLessThanOrEqual(0.5)
          expect(box.top, said).toBeGreaterThanOrEqual(page.top - 0.5)
          expect(box.bottom, said).toBeLessThanOrEqual(page.foot + 0.5)
          if (turn > 0) seen++
        }
      })
      expect(
        seen,
        `${server.browser}: pictures on a page after the first`,
      ).toBeGreaterThan(0)
    })
  },
)

/** On a phone, a later cell with something in it, which draws a rule down its start edge. */
const LATER = '.book-row > .book-cell:not(:first-child):not(:empty)'
/** A pinned row's first cell, which draws a rule down its start edge. */
const PINNED = '.book-row[data-pinned] > .book-cell:first-child'
const RULED = `${LATER}, ${PINNED}`

// Midpoint of `open`'s cell start border on `page`; callers verify a full-page
// scan at this x hits `cell` (a single point can hit an overhanging verse number).
function ruleX({ row, cell, line }: Opening, page: Page, turn: number): number {
  const said = `${server.browser}, page ${turn + 1}, row ${row.dataset.block}, cell ${cell.dataset.column}`
  const border = getComputedStyle(cell).borderLeftWidth
  expect(border, `${said}: its rule`).toBe('2px')
  const box = [...cell.getClientRects()].find(
    (rect) =>
      onPage(rect, page) &&
      rect.top <= line.top &&
      line.bottom <= rect.bottom + 0.5,
  )
  if (box === undefined) throw new Error(`${said}: no box holds its first line`)
  return box.left + Number.parseFloat(border) / 2
}

/** Longest vertical hit run (in px below `page.top`) for each ruled cell at `x`, sampled at 0.5 px. */
function ruleRuns(x: number, page: Page): Map<HTMLElement, [number, number]> {
  const runs = new Map<HTMLElement, [number, number]>()
  const longest = new Map<HTMLElement, [number, number]>()
  for (let k = 0; page.top + k / 2 <= page.foot; k++) {
    const hit = document.elementFromPoint(x, page.top + k / 2)
    if (!(hit instanceof HTMLElement) || !hit.matches(RULED)) continue
    const run = runs.get(hit)
    const now: [number, number] =
      run !== undefined && run[1] === k - 1 ? [run[0], k] : [k, k]
    runs.set(hit, now)
    const best = longest.get(hit)
    if (best === undefined || now[1] - now[0] > best[1] - best[0]) {
      longest.set(hit, now)
    }
  }
  return new Map(
    [...longest].map(([cell, [from, to]]) => [cell, [from / 2, to / 2]]),
  )
}

// Rule test runs only at 40 px: at 18 px no later cell meets a page break, so
// those cases keep the cut test alone.
const PHONE: (Case & { rule: boolean })[] = [
  { size: 18, label: 'en numbered', numbered: 'en', rule: false },
  { size: 18, label: 'fr numbered', numbered: 'fr', rule: false },
  { size: 40, label: 'en numbered', numbered: 'en', rule: true },
  { size: 40, label: 'fr numbered', numbered: 'fr', rule: true },
  {
    size: 40,
    label: 'fr numbered, pinned',
    numbered: 'fr',
    pinned: true,
    rule: true,
  },
]

describe.each(PHONE)('stacked at 390 by 844, $size px, $label', (c) => {
  it("sets every cell's opening line whole on one page", async () => {
    await wholeOnOnePage(UPRIGHT, c, true)
  })

  it.runIf(c.rule)(
    "draws a later cell's rule only beside its own lines",
    async () => {
      const text = await compared(UPRIGHT, c, true)
      const kinds = c.pinned ? [LATER, PINNED] : [LATER]
      const xs: number[] = []
      const opening = kinds.map(() => 0)
      await walk(text, (page, turn) => {
        const pageOpen = openings(text, page)
        kinds.forEach((kind, k) => {
          const ruled = pageOpen.find(({ cell }) => cell.matches(kind))
          if (ruled !== undefined) {
            xs[k] = ruleX(ruled, page, turn)
          } else if (xs[k] === undefined) {
            throw new Error(
              `${server.browser}: no ${kind} opens on page ${turn + 1}`,
            )
          }
          const x = xs[k]
          const hits = ruleRuns(x, page)
          if (ruled !== undefined) {
            expect(
              hits.has(ruled.cell),
              `${server.browser}, page ${turn + 1}, row ${ruled.row.dataset.block}, cell ${ruled.cell.dataset.column}: its rule's x ${x.toFixed(2)} hits it on the page`,
            ).toBe(true)
          }
          for (const [cell, [from, to]] of hits) {
            const lines = [...cell.children].flatMap((block) =>
              lineRects(block),
            )
            if (lines.some((line) => onPage(line, page))) continue
            const row = cell.parentElement as HTMLElement
            // A run under 1 px is the edge of a cell set whole on the next
            // page, where no rule is drawn.
            expect(
              to - from,
              `${server.browser}, page ${turn + 1}, row ${row.dataset.block}, cell ${cell.dataset.column}: its rule at x ${x.toFixed(2)} drawn from ${from.toFixed(1)} to ${to.toFixed(1)} px below the page's top, none of its lines on the page (a bare rule runs 1 px or more)`,
            ).toBeLessThan(1)
          }
        })
        if (turn === 0) return
        for (const { cell, line } of pageOpen) {
          kinds.forEach((kind, k) => {
            if (cell.matches(kind) && opensPage(line, page)) opening[k]++
          })
        }
      })
      kinds.forEach((kind, k) => {
        expect(
          opening[k],
          `${server.browser}: ${kind} opening a page after the first`,
        ).toBeGreaterThan(0)
      })
    },
  )
})
