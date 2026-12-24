import { act, type CSSProperties, Fragment, type ReactNode } from 'react'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import type { Book, Entry } from '../src/book'
import {
  canSpreadVertically,
  pagesOf,
  resumeBlock,
  sizeFlows,
  topBlock,
} from '../src/bookPages'
import '../src/index.css'
import { LARGEST } from '../src/modules/bookText'
import {
  CLOSING,
  CLOSING_SIZE,
  COVER,
  chapters,
  headingsOf,
  long,
} from './support/chapters'
import { apart, drawn, pixelAt } from './support/drawn'
import { mount, rerender } from './support/mount'
import {
  LANDSCAPE,
  opened,
  pagesRead,
  png,
  pressed,
  SPREAD,
  settled,
  type View,
} from './support/spreadReader'
import { at, inside, itemsOf, pageBoxes, rectPage } from './support/spreads'

/**
 * A paged book's flows as `book.css` lays them out and `sizeFlows` sizes
 * them, in every engine (`IN_EVERY_ENGINE` in `vite.config.ts`): each a box
 * of whole pages, so the next flow starts on the page after the last one's
 * last line. Pages are counted off the screen (`rectPage`), never from
 * `bookPages.ts`.
 */

vi.mock('../src/Account', () => ({ Account: () => null }))

// An image from nowhere unless a test draws one, which fails at once: the dev
// server's proxy has no server behind it to ask.
const images = vi.hoisted(() => new Map<number, string>())
vi.mock('../src/book', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/book')>()),
  bookImageUrl: (_work: string, _edition: string, image: number) =>
    images.get(image) ?? 'data:,',
}))

beforeAll(() => {
  images.set(COVER, png(600, 900))
  images.set(CLOSING, png(CLOSING_SIZE.width, CLOSING_SIZE.height))
})

// After every mount is torn down, since a reader saves its place as it goes,
// to the stubbed server rather than the real one.
afterAll(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
  localStorage.removeItem('taiyaku.prefs.book-text')
  vi.unstubAllGlobals()
})

/**
 * Compared, a row's cells are stacked, one edition over the other: the
 * browser project's frame is 414 px wide, under `book.css`'s
 * `max-width: 40rem`. `laid` counts a flow's furthest line, which side by
 * side need not be its last. Two vertical pages run only where the engine
 * can set them (`canSpreadVertically`), as the reader asks it.
 */
const LAYOUTS = [
  'one page',
  'two pages',
  'one vertical page',
  'two vertical pages',
  'compared one page',
] as const
type Layout = (typeof LAYOUTS)[number]

/**
 * An item's block size: a fifth of a page less the end margin every item
 * takes (`.book-flow > *`), so a page holds five whatever the engine's
 * fonts. `100cqb` is the page's, its flow being a size container.
 */
const ITEM = 'calc(100cqb / 5 - 0.9em)'

/** The flows' items: 2.4, 1.2 and 3.4 pages, so on two pages the first ends on a spread's first page. */
const SIZES = [12, 6, 17]

/** A paragraph running on over two pages and more in every layout. */
const LONG = Array.from(
  { length: 40 },
  (_, i) => `word${i} of a paragraph that runs on.`,
).join(' ')

/** Block `n`: a paragraph, or compared a row of two editions' paragraphs. */
function item(layout: Layout, n: number, words: string, size?: string) {
  const style = size === undefined ? undefined : { blockSize: size }
  if (layout !== 'compared one page') {
    return (
      <p key={n} data-block={n} style={style}>
        <span data-text>{words}</span>
      </p>
    )
  }
  return (
    <div key={n} className="book-row" data-block={n} style={style}>
      <div className="book-cell" data-column="en">
        <p>
          <span data-text>{words}</span>
        </p>
      </div>
      <div className="book-cell" data-column="fr">
        <p>
          <span data-text>{`Ligne ${n}.`}</span>
        </p>
      </div>
    </div>
  )
}

/**
 * `.book-area > .book-text` as the reader draws it in a 400 by 300 window,
 * 640 wide for two pages so a line fits a page, its items in flows of
 * `SIZES`, and with `grown` a paragraph of `LONG` after the second flow's.
 */
function book(layout: Layout, grown = false): ReactNode {
  const vertical =
    layout === 'one vertical page' || layout === 'two vertical pages'
  const compared = layout === 'compared one page'
  const spread = layout === 'two pages' || layout === 'two vertical pages'
  let n = 0
  const drawn = SIZES.map((size, k) => (
    <div key={k} className="book-flow" data-flow={k}>
      {Array.from({ length: size }, () => {
        const block = n++
        return item(layout, block, `Block ${block}, a line.`, ITEM)
      })}
      {grown && k === 1 && item(layout, 99, LONG)}
    </div>
  ))
  return (
    <div
      style={{
        display: 'flex',
        flexDirection: 'column',
        width: spread ? 640 : 400,
        height: 300,
      }}
    >
      <div className="book-area">
        <div
          className="book-text"
          lang={vertical ? 'ja' : 'en'}
          data-paged
          data-spread={spread || undefined}
          data-vertical={vertical || undefined}
          data-compared={compared || undefined}
          style={
            {
              '--book-text-size': '16px',
              '--book-line-spacing': 1.6,
              '--book-column-width': '544px',
              ...(compared && { '--columns': 2 }),
            } as CSSProperties
          }
        >
          {drawn}
        </div>
      </div>
    </div>
  )
}

/** `book` mounted, its flows sized by `sizeFlows`. */
function flows(layout: Layout): HTMLElement {
  const text = mount(book(layout)).querySelector('.book-text') as HTMLElement
  sizeFlows(text)
  return text
}

/** The line boxes of `flow`'s words, in order. */
function linesOf(flow: Element): DOMRect[] {
  const range = document.createRange()
  return [...flow.querySelectorAll('[data-text]')].flatMap((words) => {
    range.selectNodeContents(words)
    return [...range.getClientRects()].filter(
      (rect) => rect.width > 0 && rect.height > 0,
    )
  })
}

/**
 * Flow by flow, the page its first line is on, the furthest page its lines
 * reach, and its `data-pages`.
 */
function laid(text: HTMLElement) {
  return [...text.querySelectorAll<HTMLElement>('.book-flow')].map((flow) => {
    const lines = linesOf(flow)
    return {
      first: rectPage(text, lines[0]),
      last: Math.max(...lines.map((line) => rectPage(text, line))),
      pages: Number(flow.dataset.pages),
    }
  })
}

/**
 * Each flow starts on the page after the last one's last line, the first on
 * the first page, and names as `data-pages` the pages its lines cover; the
 * text runs on to the end of the last one's last page, so a turn there shows
 * that page whole, and on two pages a page of room past it (`::after`), so
 * the last spread is whole whichever page the last line is on.
 */
function expectEachAfterTheLast(text: HTMLElement, why?: string) {
  const flows = laid(text)
  expect(
    flows.map(({ first }) => first),
    why,
  ).toEqual([0, ...flows.slice(0, -1).map(({ last }) => last + 1)])
  expect(
    flows.map(({ pages }) => pages),
    why,
  ).toEqual(flows.map(({ first, last }) => last - first + 1))
  const vertical = getComputedStyle(text).writingMode.startsWith('vertical')
  const spread = text.dataset.spread !== undefined
  const down = vertical && !spread
  const pitch = down ? text.clientHeight : text.clientWidth / (spread ? 2 : 1)
  const pages = (flows.at(-1)?.last ?? 0) + 1 + (spread ? 1 : 0)
  expect(down ? text.scrollHeight : text.scrollWidth, why).toBe(pages * pitch)
}

/** The flows' boxes in `text`, in order. */
const boxesIn = (text: HTMLElement) => [
  ...text.querySelectorAll<HTMLElement>('.book-flow'),
]

describe.each(LAYOUTS)('flows as boxes of whole pages, %s', (layout) => {
  const runs = layout !== 'two vertical pages' || canSpreadVertically()
  const spread = layout === 'two pages' || layout === 'two vertical pages'

  it.runIf(runs)(
    'each flow starts on the page after the last one’s last line',
    () => {
      const text = flows(layout)
      // The fixture tells: three flows, each running on past its first page.
      expect(laid(text).map(({ first, last }) => last > first)).toEqual([
        true,
        true,
        true,
      ])
      expectEachAfterTheLast(text)
    },
  )

  it.runIf(runs)('a flow that grows is sized again', () => {
    const text = flows(layout)
    const before = laid(text)[1]
    rerender(book(layout, true))
    expect(sizeFlows(text)).toBe(true)
    expect(sizeFlows(text)).toBe(false)
    // The fixture tells: the flow now runs on over more pages.
    const after = laid(text)[1]
    expect(after.last - after.first).toBeGreaterThan(before.last - before.first)
    expectEachAfterTheLast(text)
  })

  it.runIf(runs && spread)(
    'a flow that ends on a spread’s first page is followed on its second page',
    () => {
      const text = flows(layout)
      // The second spread, scrolled to leftward where the pages are vertical.
      text.scrollLeft =
        layout === 'two vertical pages' ? -text.clientWidth : text.clientWidth
      const { first, second } = pageBoxes(text)
      const [opening, next] = boxesIn(text).map(linesOf)
      const ends = opening[opening.length - 1]
      // The fixture tells: the first flow's last line is on the first page of
      // the second spread, its third page.
      expect(
        inside(ends, first),
        `its last line at ${at(ends)}, the first page ${at(first)}`,
      ).toBe(true)
      expect(
        inside(next[0], second),
        `the next one's first line at ${at(next[0])}, the second page ${at(second)}`,
      ).toBe(true)
    },
  )
})

describe.runIf(canSpreadVertically())(
  'flows as boxes of whole pages, one vertical page and two',
  () => {
    it('a switch between them leaves no margin on the end it left', () => {
      const text = flows('one vertical page')
      // The fixture tells: one vertical page, the flows' end margins are
      // below them, the inline end.
      expect(
        boxesIn(text).map((box) => getComputedStyle(box).marginBottom),
      ).not.toEqual(['0px', '0px', '0px'])
      rerender(book('two vertical pages'))
      sizeFlows(text)
      expectEachAfterTheLast(text)
      expect(
        boxesIn(text).map((box) => getComputedStyle(box).marginBottom),
        'below, on two pages',
      ).toEqual(['0px', '0px', '0px'])
      rerender(book('one vertical page'))
      sizeFlows(text)
      expectEachAfterTheLast(text)
      expect(
        boxesIn(text).map((box) => getComputedStyle(box).marginLeft),
        'leftward, on one page',
      ).toEqual(['0px', '0px', '0px'])
    })
  },
)

/** The sentences, each with its translation, of `interlinear`'s paragraph. */
const PAIRS = 7

/**
 * The height of `interlinear`'s window: with a line of the paragraph carried
 * over the first page's end, the second page's end then falls in its last
 * translation's second line.
 */
const UNDER_HEIGHT = 290

/**
 * `last` closing the first of two flows, after a block `before` px long, laid
 * out as `book` lays out one page, in a window `UNDER_HEIGHT` tall.
 */
function closedBy(last: ReactNode, before = 0): ReactNode {
  return (
    <div
      style={{
        display: 'flex',
        flexDirection: 'column',
        width: 400,
        height: UNDER_HEIGHT,
      }}
    >
      <div className="book-area">
        <div
          className="book-text"
          lang="en"
          data-paged
          style={
            {
              '--book-text-size': '16px',
              '--book-line-spacing': 1.6,
              '--book-column-width': '544px',
            } as CSSProperties
          }
        >
          <div className="book-flow" data-flow={0}>
            <p data-block={0} style={{ blockSize: before }}>
              <span data-text>Before.</span>
            </p>
            {last}
          </div>
          <div className="book-flow" data-flow={1}>
            <p data-block={2}>
              <span data-text>After.</span>
            </p>
          </div>
        </div>
      </div>
    </div>
  )
}

/**
 * Interlinear as the reader sets it (`Interlinear` in `BookReader.tsx`): a
 * paragraph whose sentences each have their translation set after them among
 * its words, a block, every one a line long but the last translation, two.
 * It closes the first flow (`closedBy`), running on over a page's end and,
 * where the `before` px ahead of it move the first page's end to the right
 * place among its lines, over the next page's end too.
 */
function interlinear(before: number): ReactNode {
  return closedBy(
    <p data-block={1}>
      <span data-text>
        {Array.from({ length: PAIRS }, (_, n) => (
          <Fragment key={n}>
            {' '}
            <span data-sentence={n}>{`Sentence ${n}.`}</span>
            <span className="book-interlinear" data-aside data-interlinear={n}>
              {n < PAIRS - 1
                ? `Phrase ${n}.`
                : `Phrase ${n}, the last, runs on past a line of its own and onto a second.`}
            </span>
          </Fragment>
        ))}
      </span>
    </p>,
    before,
  )
}

describe('interlinear, a paragraph that closes its flow', () => {
  /** From none to a page's length, in 2 px steps. */
  const BEFORE = Array.from({ length: 114 }, (_, i) => 2 * i)
  /** A chapter to each flow. */
  const CHAPTERS: Entry[] = [
    { block: 0, lines: ['One'] },
    { block: 2, lines: ['Two'] },
  ]

  it('runs on to no page it leaves empty', () => {
    const text = mount(interlinear(BEFORE[0])).querySelector(
      '.book-text',
    ) as HTMLElement
    const paragraph = text.querySelector('[data-block="1"]') as HTMLElement
    const third: number[] = []
    for (const before of BEFORE) {
      rerender(interlinear(before))
      sizeFlows(text)
      const why = `${before} px before it`
      expectEachAfterTheLast(text, why)
      expect(
        pagesOf(text, CHAPTERS, 0)?.chapter?.of,
        `the first chapter's pages, ${why}`,
      ).toBe(laid(text)[0].pages)
      const boxes = [...paragraph.getClientRects()]
      if (
        rectPage(text, boxes[boxes.length - 1]) ===
        rectPage(text, boxes[0]) + 2
      ) {
        third.push(before)
      }
    }
    // The fixture tells: somewhere the paragraph's box runs on over two pages'
    // ends, onto a third page.
    expect(third).not.toEqual([])
  })

  it('names the next flow’s first block on that flow’s first page', () => {
    const text = mount(interlinear(BEFORE[0])).querySelector(
      '.book-text',
    ) as HTMLElement
    const paragraph = text.querySelector('[data-block="1"]') as HTMLElement
    const third: number[] = []
    for (const before of BEFORE) {
      text.scrollLeft = 0
      rerender(interlinear(before))
      sizeFlows(text)
      const pages = laid(text)[0].pages
      const boxes = [...paragraph.getClientRects()]
      if (
        rectPage(text, boxes[boxes.length - 1]) ===
        rectPage(text, boxes[0]) + 2
      ) {
        third.push(before)
      }
      text.scrollLeft = pages * text.clientWidth
      const why = `on page ${pages}, ${before} px before the paragraph`
      expect(topBlock(text), `the top block, ${why}`).toBe(2)
      expect(resumeBlock(text), `the block saved, ${why}`).toBe(2)
    }
    // The fixture tells: somewhere the paragraph's box runs on over two pages'
    // ends, onto a third page.
    expect(third).not.toEqual([])
  })
})

describe('a flow closed by a word that runs on past its page’s side', () => {
  it('takes no page for the word’s end', () => {
    const text = mount(
      closedBy(
        <p data-block={1}>
          <span data-text>{`See ${'0123456789'.repeat(8)}`}</span>
        </p>,
      ),
    ).querySelector('.book-text') as HTMLElement
    sizeFlows(text)
    expectEachAfterTheLast(text)
    // The fixture tells: the word, its line's own, ends on the next page.
    const word = wordsOf(text.querySelector('[data-block="1"]') as Element).at(
      -1,
    ) as DOMRect
    const end = new DOMRect(word.right - 1, word.top, 1, word.height)
    expect(rectPage(text, end), `the word at ${at(word)}`).toBe(
      rectPage(text, word) + 1,
    )
  })
})

/** The line boxes of `item`'s words, or a figure's own box. */
function wordsOf(item: Element): DOMRect[] {
  if (item.matches('[data-figure]')) return [item.getBoundingClientRect()]
  const range = document.createRange()
  range.selectNodeContents(item.querySelector('[data-text]') ?? item)
  return [...range.getClientRects()].filter(
    (rect) => rect.width > 0 && rect.height > 0,
  )
}

describe('a paged book in chapter flows, two pages', () => {
  it('a spread whose chapter ends on its left page', async () => {
    const book = chapters()
    const headings = headingsOf(book)
    const text = await opened(LANDSCAPE, book, SPREAD, {}, { fresh: true })
    const items = itemsOf(text)
    const heading = (n: number) => {
      const found = text.querySelector(`[data-block="${n}"]`)
      if (!found) throw new Error(`no item names block ${n}`)
      return found
    }
    const opening = (n: number) => wordsOf(heading(n))[0]
    const endBefore = (n: number) =>
      wordsOf(items[items.indexOf(heading(n) as HTMLElement) - 1]).at(
        -1,
      ) as DOMRect
    // Every chapter, the first after the cover, opens the page after the one
    // the item before it ends on, so no page is left blank between them.
    for (const n of headings) {
      expect(
        rectPage(text, opening(n)),
        `block ${n}'s heading, the end before it at ${at(endBefore(n))}`,
      ).toBe(rectPage(text, endBefore(n)) + 1)
    }
    // The fixture tells: a chapter ends on a spread's left page, an even page
    // from the blank one before the cover.
    const n = headings.find((h) => rectPage(text, endBefore(h)) % 2 === 0)
    if (n === undefined) throw new Error('no chapter ends on a left page')
    const left = rectPage(text, endBefore(n))
    for (
      let i = 0;
      i < 40 && !inside(opening(n), text.getBoundingClientRect());
      i++
    ) {
      await pressed('ArrowRight')
    }
    const { first, second } = pageBoxes(text)
    expect(
      inside(endBefore(n), first),
      `the end before block ${n} at ${at(endBefore(n))}, the left page ${at(first)}`,
    ).toBe(true)
    expect(
      inside(opening(n), second),
      `block ${n}'s heading at ${at(opening(n))}, the right page ${at(second)}`,
    ).toBe(true)
    const [there] = await pagesRead(text)
    expect(there, 'the readout there').toMatch(
      new RegExp(`^pages ${left}–${left + 1} of`),
    )
    const scrolled = Math.abs(text.scrollLeft)
    await pressed('ArrowRight')
    expect(
      Math.abs(text.scrollLeft) - scrolled,
      'the next turn, a spread on',
    ).toBeCloseTo(text.clientWidth, 0)
    const [after] = await pagesRead(text)
    expect(after, 'the readout a turn on').toMatch(
      new RegExp(`^pages ${left + 2}–${left + 3} of`),
    )
  })
})

/**
 * The length past which WebKit stops painting a paged box, in px of flow
 * along its columns (pages × a column's block size), and the bound each
 * flow is held under here, half that.
 */
const PAINTED = 2 ** 20
const BOUND = 2 ** 19

/**
 * Characters enough that the long book (`long`) passes `PAINTED` as one
 * flow in every layout below, a wide one taking about twice a Latin one's
 * room.
 */
const LATIN = 300_000
const CJK = 150_000
/**
 * Compared, characters of the book of `short` rows: fewer, since a row's
 * two blocks each cost `BLOCK_UNITS` beside their words.
 */
const SHORT_ROWS = 60_000

/** The narrowest phone the reader supports, upright and on its side. */
const SMALL_PHONE: View = { name: '320 by 568', width: 320, height: 568 }
const SMALL_PHONE_SIDEWAYS: View = {
  name: '568 by 320',
  width: 568,
  height: 320,
}
/** A small tablet, upright. */
const TABLET: View = { name: '768 by 1024', width: 768, height: 1024 }
/**
 * A tablet on its side cut short, so that the long book in vertical text
 * on two pages passes `PAINTED`: a vertical line runs down the window, so
 * the flow a character takes follows the window's height, not its width.
 */
const SHORT_LANDSCAPE: View = { name: '1024 by 400', width: 1024, height: 400 }

const ONE_PAGE = { paged: true, twoPages: false }
const INTERLINEAR = { ...ONE_PAGE, mode: 'interlinear' }
const COMPARED = { ...ONE_PAGE, mode: 'compare' }

/** The largest text the reader draws, which takes the most flow a character. */
const LARGEST_TEXT = { textSize: LARGEST }
const LARGEST_VERTICAL = { ...LARGEST_TEXT, writingDirection: 'vertical' }

/**
 * The line boxes of `item`'s text, every text node's in order, or where it
 * holds none (a figure) its own box.
 */
function rectsOf(item: Element): DOMRect[] {
  const range = document.createRange()
  const walker = document.createTreeWalker(item, NodeFilter.SHOW_TEXT)
  const found: DOMRect[] = []
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    range.selectNodeContents(node)
    for (const rect of range.getClientRects()) {
      if (rect.width > 0 && rect.height > 0) found.push(rect)
    }
  }
  return found.length > 0 ? found : [item.getBoundingClientRect()]
}

/** The block size of `box`'s content: a column's, where `box` is one of columns. */
function columnBlock(box: HTMLElement): number {
  const style = getComputedStyle(box)
  return style.writingMode.startsWith('vertical')
    ? box.clientWidth -
        Number.parseFloat(style.paddingLeft) -
        Number.parseFloat(style.paddingRight)
    : box.clientHeight -
        Number.parseFloat(style.paddingTop) -
        Number.parseFloat(style.paddingBottom)
}

/**
 * Each flow's extent along its columns, as WebKit's limit counts it: the
 * pages from its first item's first line to its last item's last line
 * (`rectPage`), times its column's block size. A text drawn as one box of
 * columns, with no `.book-flow`, is one flow.
 */
function extents(text: HTMLElement): number[] {
  const flows = [...text.querySelectorAll<HTMLElement>(':scope > .book-flow')]
  return (flows.length > 0 ? flows : [text]).map((flow) => {
    const items = [...flow.children].filter((child) =>
      child.matches('[data-block], [data-figure]'),
    )
    const first = rectsOf(items[0])[0]
    const last = rectsOf(items[items.length - 1]).at(-1) as DOMRect
    const pages = rectPage(text, last) - rectPage(text, first) + 1
    return pages * columnBlock(flow)
  })
}

/**
 * That every flow of `text` stays under `BOUND`; and only then, so that a
 * budget too large fails on the bound rather than on the count, that the
 * fixture tells: three flows or more, together past `PAINTED`, so that
 * one flow would fail.
 */
function expectEachUnderTheBound(text: HTMLElement) {
  const each = extents(text)
  const named = each.map((px) => Math.round(px)).join(', ')
  expect(Math.max(...each), `the flows' extents: ${named}`).toBeLessThan(BOUND)
  expect(each.length, `the flows' extents: ${named}`).toBeGreaterThanOrEqual(3)
  expect(
    each.reduce((a, b) => a + b, 0),
    `the flows' extents: ${named}`,
  ).toBeGreaterThan(PAINTED)
}

/** A long layout case: the book, the window, the layout and the text. */
interface Held {
  name: string
  view: View
  book: () => Book
  layout: object
  typeset: object
  runs?: boolean
}

/** Long enough for the slowest engine to lay a long book out at the largest text. */
const LONG_ENOUGH = 60_000

describe('every flow stays under 2^19 px of flow at 40 px', () => {
  const cases: Held[] = [
    {
      name: 'one page, Latin',
      view: SMALL_PHONE,
      book: () => long({ length: LATIN }),
      layout: ONE_PAGE,
      typeset: LARGEST_TEXT,
    },
    {
      // A width stored narrower than any the text is drawn at, in a window
      // wide enough that the column, not the window, narrows the page.
      name: 'one page, Latin, a stored column of 2 em',
      view: TABLET,
      book: () => long({ length: LATIN }),
      layout: ONE_PAGE,
      typeset: { ...LARGEST_TEXT, margins: 'narrow', columnWidth: 2 },
    },
    {
      name: 'interlinear, one page',
      view: SMALL_PHONE,
      book: () => long({ length: LATIN, paired: true }),
      layout: INTERLINEAR,
      typeset: LARGEST_TEXT,
    },
    {
      name: 'compared, one page',
      view: SMALL_PHONE,
      book: () => long({ length: SHORT_ROWS, paired: true, short: true }),
      layout: COMPARED,
      typeset: LARGEST_TEXT,
    },
    {
      name: 'two pages, Latin',
      view: TABLET,
      book: () => long({ length: LATIN }),
      layout: SPREAD,
      typeset: LARGEST_TEXT,
    },
    {
      name: 'two pages, CJK',
      view: TABLET,
      book: () => long({ language: 'ja', length: CJK }),
      layout: SPREAD,
      typeset: LARGEST_TEXT,
    },
    {
      name: 'one vertical page, CJK',
      view: SMALL_PHONE_SIDEWAYS,
      book: () => long({ language: 'ja', length: CJK }),
      layout: ONE_PAGE,
      typeset: LARGEST_VERTICAL,
    },
    {
      name: 'two vertical pages, CJK',
      view: SHORT_LANDSCAPE,
      book: () => long({ language: 'ja', length: CJK }),
      layout: SPREAD,
      typeset: LARGEST_VERTICAL,
      runs: canSpreadVertically(),
    },
  ]
  for (const { name, view, book, layout, typeset, runs = true } of cases) {
    it.runIf(runs)(
      `${name}, ${view.name}`,
      async () => {
        const text = await opened(view, book(), layout, typeset, {
          fresh: true,
        })
        expectEachUnderTheBound(text)
      },
      LONG_ENOUGH,
    )
  }
})

describe('two pages on a 320 px phone stays under 2^19', () => {
  for (const language of ['en', 'ja'] as const) {
    it(
      language === 'en' ? 'Latin' : 'CJK',
      async () => {
        const book = long({ language, length: language === 'en' ? LATIN : CJK })
        const text = await opened(SMALL_PHONE, book, SPREAD, LARGEST_TEXT, {
          fresh: true,
        })
        expectEachUnderTheBound(text)
      },
      LONG_ENOUGH,
    )
  }

  it(
    'dense Han in a short window with wide margins and spacing',
    async () => {
      const paragraph = '自然天地日月山川花鳥風雲東西南北春夏秋冬'
        .repeat(15)
        .slice(0, 296)
      const book: Book = {
        title: 'Dense Han',
        hub: 'ja',
        editions: {
          ja: {
            label: 'ja',
            language: 'ja',
            // Twelve 606-unit paragraphs fill a flow at the widest spacing.
            blocks: Array.from({ length: 58 }, () => ({
              text: paragraph,
              heading: false,
              sentences: [[0, paragraph.length]],
            })),
            document_starts: [0],
          },
        },
        alignments: [],
      }
      const text = await opened(
        { name: '320 by 327', width: 320, height: 327 },
        book,
        SPREAD,
        {
          ...LARGEST_TEXT,
          margins: 'wide',
          lineSpacing: 2.2,
          writingDirection: 'horizontal',
        },
        { fresh: true },
      )
      expect(
        text.matches('[data-paged][data-spread]:not([data-vertical])'),
      ).toBe(true)
      expectEachUnderTheBound(text)
    },
    LONG_ENOUGH,
  )
})

/**
 * How many pixels of `rect`, inside `box`, `image` (`box` as drawn)
 * draws in anything but the colour of its corner, the page's.
 */
function inkIn(image: ImageData, box: DOMRect, rect: DOMRect): number {
  const scale = image.width / box.width
  const ground = pixelAt(image, 0, 0)
  const span = (from: number, to: number, most: number) => [
    Math.max(0, Math.floor(from * scale)),
    Math.min(most, Math.ceil(to * scale)),
  ]
  const [left, right] = span(
    rect.left - box.left,
    rect.right - box.left,
    image.width,
  )
  const [top, bottom] = span(
    rect.top - box.top,
    rect.bottom - box.top,
    image.height,
  )
  let ink = 0
  for (let y = top; y < bottom; y++) {
    for (let x = left; x < right; x++) {
      if (apart(pixelAt(image, x, y), ground) > 100) ink++
    }
  }
  return ink
}

/** `key` pressed on the progress line, as the reader's keys reach it there. */
async function stepped(key: string) {
  if (!document.querySelector('.reader-readout')) await pressed('Tab')
  const line = document.querySelector(
    '[role="slider"][aria-label="Place in the book"]',
  )
  if (!line) throw new Error('no progress line')
  await act(async () => {
    line.dispatchEvent(
      new KeyboardEvent('keydown', { key, bubbles: true, cancelable: true }),
    )
  })
  await settled()
}

describe('the last block of a book past 2^20 px is laid out', () => {
  it(
    'one page, Latin, 320 by 568',
    async () => {
      const book = long({ length: LATIN })
      const last = book.editions.en.blocks.length - 1
      const text = await opened(SMALL_PHONE, book, ONE_PAGE, LARGEST_TEXT, {
        fresh: true,
      })
      const block = text.querySelector(`[data-block="${last}"]`)
      if (!block) throw new Error(`no item names block ${last}`)
      const ends = () => {
        const range = document.createRange()
        range.selectNodeContents(block)
        return [...range.getClientRects()].at(-1) ?? new DOMRect()
      }
      const opening = ends()
      expect(opening.width, 'its last line, as opened').toBeGreaterThan(0)
      expect(opening.height, 'its last line, as opened').toBeGreaterThan(0)
      await stepped('End')
      // The line's end is the last block's first page: turned on from there
      // until the turns stop.
      for (let i = 0; i < 40; i++) {
        const from = text.scrollLeft
        await pressed('ArrowRight')
        if (text.scrollLeft === from) break
      }
      const end = ends()
      const page = text.getBoundingClientRect()
      expect(
        inside(end, page),
        `its last line at ${at(end)}, the page ${at(page)}`,
      ).toBe(true)
      // Drawn too, the bars put away first so that only the page is: WebKit
      // lays a line past the length it paints out where it belongs, and
      // draws nothing there.
      if (document.querySelector('.reader-readout')) await pressed('Escape')
      expect(
        inkIn(await drawn(text), page, end),
        'the pixels its last line draws',
      ).toBeGreaterThan(0)
      // The fixture tells: the book passes the length WebKit paints.
      expect(extents(text).reduce((a, b) => a + b, 0)).toBeGreaterThan(PAINTED)
    },
    LONG_ENOUGH,
  )
})
