import pendingFontUrl from '@fontsource/shippori-mincho-b1/files/shippori-mincho-b1-latin-600-normal.woff2?url'
import { act, type CSSProperties } from 'react'
import {
  afterAll,
  afterEach,
  beforeAll,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from 'vitest'
import { commands } from 'vitest/browser'
import { entryAt } from '../src/book'
import { BookReader } from '../src/BookReader'
import {
  type Anchor,
  addProgress,
  anchorOf,
  canSpreadVertically,
  kept,
  onPage,
  pagesOf,
  pageTurnedBy,
  placeBookEnd,
  readingArea,
  resumeBlock,
  show,
  shows,
  showsBookEnd,
  sizeFlows,
  topBlock,
  topOf,
  turn,
  wordNodes,
} from '../src/bookPages'
import { blocksNear } from '../src/bookMentions'
import '../src/index.css'
import { saveBookLayout } from './support/bookLayout'
import { fontsLanded } from './support/fonts'
import { typeInto } from './support/input'
import { mount } from './support/mount'
import { mouse } from './support/mouse'
import {
  boxAt,
  everyLine,
  everyPage,
  expectOnPage,
  rectPage,
} from './support/spreads'

vi.mock('../src/Account', () => ({ Account: () => null }))

declare module 'vitest/browser' {
  interface BrowserCommands {
    keepIntercepting: () => Promise<void>
    stopIntercepting: () => Promise<void>
    holdShippori: () => Promise<void>
    releaseShipporiText: () => Promise<void>
    releaseShipporiChrome: () => Promise<void>
    stopHoldingShippori: () => Promise<void>
  }
}

// The book's image is set by the test once the text is drawn, so it loads
// after the first paint; until then it is one the browser cannot draw.
vi.mock('../src/book', async (original) => ({
  ...(await original<typeof import('../src/book')>()),
  bookImageUrl: () => 'data:,',
}))

beforeAll(() => commands.keepIntercepting())
afterAll(() => commands.stopIntercepting())

// Start with the reading face cold, before mounting any other readers here.
it('keeps block 15 when a cold vertical font reflows scrolled text before loadingdone', async () => {
  onTestFinished(async () => {
    await commands.stopHoldingShippori()
    localStorage.removeItem('taiyaku.prefs.book-layout')
    localStorage.removeItem('taiyaku.prefs.book-text')
    vi.unstubAllGlobals()
  })
  await commands.holdShippori()
  // Give the real reading face different metrics even when the system
  // fallback has the same ones as unmodified Shippori.
  const readingFaces = [...document.styleSheets]
    .flatMap((sheet) => [...sheet.cssRules])
    .filter(
      (rule): rule is CSSFontFaceRule =>
        rule instanceof CSSFontFaceRule &&
        rule.style
          .getPropertyValue('font-family')
          .includes('Shippori Mincho B1') &&
        rule.style.getPropertyValue('font-weight') === '400',
    )
  expect(readingFaces.length).toBeGreaterThan(0)
  for (const face of readingFaces) face.style.setProperty('size-adjust', '150%')
  onTestFinished(() => {
    for (const face of readingFaces) face.style.removeProperty('size-adjust')
  })
  const host = await opening(
    pair,
    { edition: 'ja', slot: 15 },
    { mode: 'scroll' },
  )
  const text = textOf(host)
  expect(topBlock(text)).toBe(15)
  await flipVertical(host)
  expect(host.querySelector('.book-settings')).toBeNull()
  expect(text.dataset.vertical).toBe('true')
  expect(topBlock(text)).toBe(15)

  const oldWidth = text.scrollWidth
  const oldLeft = text.scrollLeft
  let reflow = false
  const scroll = (event: Event) => {
    reflow ||=
      event.isTrusted &&
      document.fonts.status === 'loading' &&
      text.scrollWidth !== oldWidth &&
      text.scrollLeft !== oldLeft
  }
  text.addEventListener('scroll', scroll)
  onTestFinished(() => text.removeEventListener('scroll', scroll))
  const readingFace = document.fonts.load(
    '400 18px "Shippori Mincho B1"',
    pair.editions.ja.blocks.map((block) => block.text).join(''),
  )
  await act(async () => {
    await commands.releaseShipporiText()
    expect(await readingFace).not.toHaveLength(0)
  })
  await settled()
  expect(reflow).toBe(true)
  expect(document.fonts.status).toBe('loading')
  await act(async () => {
    await commands.releaseShipporiChrome()
    await document.fonts.ready
  })
  await settled()
  const verticalTop = topBlock(text)
  await flipVertical(host)
  expect(text.dataset.vertical).toBeUndefined()
  await act(async () => window.dispatchEvent(new Event('pagehide')))
  expect(
    vi.mocked(fetch).mock.calls.filter(([, init]) => init?.method === 'PUT'),
  ).toEqual([])
  expect({ vertical: verticalTop, horizontal: topBlock(text) }).toEqual({
    vertical: 15,
    horizontal: 15,
  })
})

/**
 * `bookPages.ts` against a real layout, which jsdom has none of: where a
 * page starts inside a paragraph, and the page that holds it once the text
 * is laid out again at another size.
 */

const WORDS = Array.from(
  { length: 400 },
  (_, i) => `word${i} the quick brown fox jumps over the lazy dog.`,
).join(' ')

/**
 * A paged text, `book.css`'s columns at a fixed size, of one long paragraph
 * between two short ones. Paged, the columns and the page's padding are the
 * flow's, as `book.css` sets them one page at a time.
 */
function text(paged: boolean): HTMLElement {
  const page: CSSProperties = { padding: 24 }
  const host = mount(
    <div
      className="book-text"
      data-paged={paged || undefined}
      style={{
        boxSizing: 'border-box',
        width: 320,
        height: 240,
        fontSize: 16,
        lineHeight: 1.5,
        overflow: paged ? 'hidden' : 'auto',
        ...(paged ? {} : page),
      }}
    >
      <div
        className="book-flow"
        data-flow={0}
        style={
          paged
            ? { ...page, columnCount: 1, columnFill: 'auto', columnGap: 48 }
            : undefined
        }
      >
        <p data-block={0}>
          <span data-text>A short opening.</span>
        </p>
        <p data-block={1}>
          <span data-text>
            {WORDS.slice(0, 900)}
            <mark>{WORDS.slice(900, 1200)}</mark>
            {WORDS.slice(1200)}
          </span>
        </p>
        <p data-block={2}>
          <span data-text>A short close.</span>
        </p>
      </div>
    </div>,
  )
  return host.firstElementChild as HTMLElement
}

const pageOn = (el: HTMLElement) => Math.round(el.scrollLeft / el.clientWidth)

describe('bookPages, laid out', () => {
  it('finds the character a page starts on inside a paragraph', () => {
    const el = text(true)
    el.scrollTo({ left: 3 * el.clientWidth })
    const top = topOf(el)
    expect(top.block).toBe(1)
    expect(top.at).toBeGreaterThan(0)
    expect(shows(el, top)).toBe(true)
    expect(shows(el, { block: 1, at: Math.max(top.at - 1, 0) })).toBe(false)
  })

  it('keeps a page that starts inside a paragraph on screen as the text is sized up', () => {
    const el = text(true)
    el.scrollTo({ left: 4 * el.clientWidth })
    const top = topOf(el)
    el.style.fontSize = '22px'
    show(el, top.block, top.at)
    expect(shows(el, top)).toBe(true)
    // Placed by its block alone, the reader goes to the paragraph's first
    // line, pages earlier, and the page is lost.
    show(el, top.block)
    expect(shows(el, top)).toBe(false)
  })

  it('comes back to the same page on sizing the text up and down again', () => {
    const el = text(true)
    el.scrollTo({ left: 5 * el.clientWidth })
    const began = topOf(el)
    for (const size of ['20px', '24px', '18px', '16px']) {
      const anchor = kept(el, began)
      expect(anchor).toEqual(began)
      el.style.fontSize = size
      show(el, anchor.block, anchor.at)
    }
    expect(pageOn(el)).toBe(5)
    expect(topOf(el)).toEqual(began)
  })

  it('takes the top of the page once a turn has taken the anchor off it', () => {
    const el = text(true)
    el.scrollTo({ left: 2 * el.clientWidth })
    const before = topOf(el)
    el.scrollTo({ left: 6 * el.clientWidth })
    expect(kept(el, before)).toEqual(topOf(el))
    expect(kept(el, before)).not.toEqual(before)
  })

  it('keeps the line a scrolled text is at as it is sized up', () => {
    const el = text(false)
    el.scrollTo({ top: 1500 })
    const top = topOf(el)
    expect(top.at).toBeGreaterThan(0)
    el.style.fontSize = '22px'
    show(el, top.block, top.at)
    expect(shows(el, top)).toBe(true)
  })
})

const SAID =
  '吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。何でも薄暗いじめじめした所でニャーニャー泣いていた事だけは記憶している。'

const FLOWS = [
  { vertical: false, paged: false },
  { vertical: false, paged: true },
  { vertical: true, paged: false },
  { vertical: true, paged: true },
]

const named = ({ vertical, paged }: (typeof FLOWS)[number]) =>
  `${vertical ? 'vertical' : 'horizontal'}, ${paged ? 'paged' : 'scrolled'}`

/**
 * In `flowing`'s blocks, a figure in place of one: paged, a page of its own,
 * as a book's own page is (`data-page-image`), and scrolled, 200 px long.
 */
const FIGURE = Symbol('figure')

/**
 * `.book-text` as `book.css` sets it in a 400 by 300 reader, of `blocks`,
 * numbered past the figures among them. Paged, each block opens a page, so a
 * block shown alone tops its page, unless `breaks` is false. The blocks are
 * drawn in one `.book-flow`, or with `flows` in that many of those sizes,
 * sized as the reader sizes them (`sizeFlows`), and `margins` sets the
 * text's margins as the reader's settings do.
 */
function flowing(
  { vertical, paged }: (typeof FLOWS)[number],
  blocks: (string | typeof FIGURE)[],
  {
    breaks = true,
    flows,
    margins,
  }: { breaks?: boolean; flows?: number[]; margins?: string } = {},
): HTMLElement {
  let block = 0
  const items = blocks.map((words, i) =>
    words === FIGURE ? (
      <figure key={i} className="book-figure" data-figure data-page-image>
        <div style={{ blockSize: 200, inlineSize: 100 }} />
      </figure>
    ) : (
      <p
        key={i}
        data-block={block++}
        style={
          breaks && paged && blocks.length > 1 ? { breakBefore: 'column' } : {}
        }
      >
        <span data-text>{words}</span>
      </p>
    ),
  )
  const sizes = flows ?? [items.length]
  const drawn = sizes.map((size, k) => {
    const from = sizes.slice(0, k).reduce((sum, n) => sum + n, 0)
    return (
      <div key={k} className="book-flow" data-flow={k}>
        {items.slice(from, from + size)}
      </div>
    )
  })
  const host = mount(
    <div
      className="reader"
      style={{
        display: 'flex',
        flexDirection: 'column',
        width: 400,
        height: 300,
      }}
    >
      <div
        className="book-text"
        data-vertical={vertical || undefined}
        data-paged={paged || undefined}
        data-margins={margins}
        lang="ja"
        style={
          {
            '--book-text-size': '16px',
            '--book-line-spacing': 1.6,
            '--book-column-width': '544px',
          } as CSSProperties
        }
      >
        {drawn}
      </div>
    </div>,
  )
  const text = host.querySelector('.book-text') as HTMLElement
  sizeFlows(text)
  return text
}

const forty = Array.from({ length: 40 }, () => SAID.repeat(2))

describe('the rendered book end', () => {
  for (const covered of [true, false]) {
    it(`${covered ? 'rejects an end covered by' : 'keeps an end clear of'} the real reader bars`, async () => {
      onTestFinished(() => {
        localStorage.removeItem('taiyaku.prefs.book-layout')
        localStorage.removeItem('taiyaku.prefs.book-text')
        vi.unstubAllGlobals()
      })
      const words = WORDS.slice(0, covered ? 2700 : 230).trimEnd()
      const host = await opening(
        {
          ...illustrated,
          editions: {
            en: {
              ...illustrated.editions.en,
              blocks: [
                { text: words, heading: false, sentences: [[0, words.length]] },
              ],
              figures: [],
            },
          },
        },
        { edition: 'en', slot: 0 },
        { mode: 'scroll', paged: false },
      )
      const root = textOf(host)
      await act(async () => {
        await document.fonts.ready
      })
      await settled()
      await act(async () => {
        expect(placeBookEnd(root, 'en')).toBe(true)
        await new Promise((done) => requestAnimationFrame(done))
      })
      expect(showsBookEnd(root, 'en')).toBe(true)
      const before = root.scrollTop
      const endpoint = () => charAt(root, { block: 0, at: words.length - 1 })
      await pressed('Tab')
      const bottomBar = host.querySelector('.reader-bottom-bar') as HTMLElement
      await vi.waitFor(() =>
        expect(Number(getComputedStyle(bottomBar).opacity)).toBe(1),
      )
      expect(root.scrollTop).toBe(before)
      const tail = endpoint()
      const screen = root.getBoundingClientRect()
      expect(tail.bottom).toBeLessThanOrEqual(screen.bottom + 1)
      const hit = document.elementFromPoint(
        (tail.left + tail.right) / 2,
        (tail.top + tail.bottom) / 2,
      )
      if (covered) {
        expect(tail.top).toBeGreaterThan(bottomBar.getBoundingClientRect().top)
        expect(hit?.closest('.reader-bottom-bar')).toBe(bottomBar)
      } else {
        expect(tail.bottom).toBeLessThan(bottomBar.getBoundingClientRect().top)
        expect(hit?.closest('.book-text')).toBe(root)
      }
      expect(showsBookEnd(root, 'en')).toBe(!covered)
      if (covered) {
        bottomBar.style.transition = 'none'
        bottomBar.style.opacity = '0'
        expect(getComputedStyle(bottomBar).opacity).toBe('0')
        expect(bottomBar.getBoundingClientRect().top).toBeLessThan(tail.top)
        expect(showsBookEnd(root, 'en')).toBe(true)
      }
      await pressed('Escape')
      expect(host.querySelector('.reader-bottom-bar')).toBeNull()
      expect(root.scrollTop).toBe(before)
      expect(showsBookEnd(root, 'en')).toBe(true)
    })
  }

  it.each([
    { name: 'zero-width space', glyph: '終', tail: '\u200b' },
    { name: 'invisible separator', glyph: '終', tail: '\u2063' },
    { name: 'combining grapheme joiner', glyph: 'e\u0301', tail: '\u034f' },
    { name: 'supplementary tag', glyph: '👩‍🔬', tail: '\u{e007f}' },
    { name: 'emoji presentation selector', glyph: '✈\ufe0f', tail: '\u2063' },
  ])(
    'observes and places the last shaped glyph before a trailing $name',
    ({ glyph, tail }) => {
      const before = `${WORDS.slice(0, 2700)} `
      const root = flowing({ vertical: false, paged: false }, [
        `${before}${glyph}${tail}`,
      ])
      const screen = root.getBoundingClientRect()
      const node = root.querySelector('[data-text]')?.firstChild as Text
      const range = document.createRange()
      range.setStart(node, before.length)
      range.setEnd(node, before.length + glyph.length)
      const drawn = () => range.getBoundingClientRect()
      expect(drawn().top).toBeGreaterThan(screen.bottom)
      root.scrollTop = root.scrollHeight
      expect(drawn().width).toBeGreaterThan(0)
      expect(drawn().bottom).toBeLessThan(screen.bottom)
      expect(showsBookEnd(root, 'en')).toBe(true)

      root.scrollTop = 0
      expect(placeBookEnd(root, 'en')).toBe(true)
      expect(drawn().top).toBeGreaterThan(screen.top)
      expect(drawn().bottom).toBeLessThanOrEqual(screen.bottom + 1)
      expect(showsBookEnd(root, 'en')).toBe(true)
    },
  )

  for (const flow of FLOWS) {
    it(`places the last fragment of a long terminal paragraph, ${named(flow)}`, () => {
      const words = SAID.repeat(25)
      const root = flowing(flow, [words])
      const tail = () => charAt(root, { block: 0, at: words.length - 1 })
      const screen = root.getBoundingClientRect()
      turn(root, 1)
      expect(shows(root, topOf(root))).toBe(true)
      if (!flow.vertical && flow.paged) {
        expect(tail().left).toBeGreaterThan(screen.right)
      } else if (flow.vertical && !flow.paged) {
        expect(tail().right).toBeLessThan(screen.left)
      } else {
        expect(tail().top).toBeGreaterThan(screen.bottom)
      }
      expect(showsBookEnd(root, 'ja')).toBe(false)

      expect(placeBookEnd(root, 'ja')).toBe(true)
      expect(tail().left).toBeGreaterThanOrEqual(screen.left - 1)
      expect(tail().right).toBeLessThanOrEqual(screen.right + 1)
      expect(tail().top).toBeGreaterThanOrEqual(screen.top - 1)
      expect(tail().bottom).toBeLessThanOrEqual(screen.bottom + 1)
      expect(showsBookEnd(root, 'ja')).toBe(true)
    })
  }

  it('stops at the selected column’s visible edge within a longer comparison', () => {
    const host = mount(
      <div
        className="book-text"
        data-compared
        style={{ width: 540, height: 180, fontSize: 16, lineHeight: 1.5 }}
      >
        <div className="book-flow" data-flow={0}>
          <div className="book-row" data-block={0}>
            <div className="book-cell" data-column="en">
              <p data-pick="left:0">{WORDS.slice(0, 1250)}</p>
            </div>
            <div className="book-cell" data-column="ja">
              <p data-pick="right:0">
                {SAID.repeat(10)}
                <strong>終</strong>
                <span data-aside>{SAID.repeat(3)}</span>
              </p>
            </div>
          </div>
          <div className="book-row" data-block={1}>
            <div className="book-cell" data-column="en">
              <p data-pick="left:1">{WORDS.slice(0, 1700)}</p>
            </div>
            <div className="book-cell" data-column="ja" />
          </div>
        </div>
      </div>,
    )
    const root = host.firstElementChild as HTMLElement
    const screen = root.getBoundingClientRect()
    const end = root.querySelector('strong') as HTMLElement
    expect(end.getBoundingClientRect().top).toBeGreaterThan(screen.bottom)
    expect(showsBookEnd(root, 'ja')).toBe(false)

    expect(placeBookEnd(root, 'ja')).toBe(true)
    expect(
      Math.abs(end.getBoundingClientRect().bottom - screen.bottom),
    ).toBeLessThanOrEqual(1)
    expect(showsBookEnd(root, 'ja')).toBe(true)
    expect(showsBookEnd(root, 'en')).toBe(false)
    expect(showsBookEnd(root, 'missing')).toBe(false)
    expect(placeBookEnd(root, 'missing')).toBe(false)

    root.scrollTop = root.scrollHeight
    expect(end.getBoundingClientRect().bottom).toBeLessThan(screen.top)
    expect(showsBookEnd(root, 'ja')).toBe(false)
    expect(showsBookEnd(root, 'en')).toBe(true)
  })

  for (const vertical of [false, true]) {
    for (const second of [false, true]) {
      it.runIf(!vertical || canSpreadVertically())(
        `places the ${second ? 'second' : 'first'} half of a ${vertical ? 'vertical' : 'horizontal'} spread after a cover`,
        () => {
          const host = mount(
            <div className="book-area" style={{ width: 600, height: 300 }}>
              <div
                className="book-text"
                data-vertical={vertical || undefined}
                data-paged
                data-spread
                data-cover
                style={
                  {
                    '--book-text-size': '16px',
                    '--book-line-spacing': 1.6,
                    '--book-column-width': '400px',
                  } as CSSProperties
                }
              >
                <div className="book-flow" data-flow={0}>
                  <p data-block={0}>
                    <span data-text>Cover</span>
                  </p>
                  {second && (
                    <p data-block={1} style={{ breakBefore: 'column' }}>
                      <span data-text>First half</span>
                    </p>
                  )}
                  <p
                    data-block={second ? 2 : 1}
                    style={{ breakBefore: 'column' }}
                  >
                    <span data-text>End</span>
                  </p>
                </div>
              </div>
            </div>,
          )
          const root = textOf(host)
          // Its flow sized as the reader sizes it, so the room after its last
          // page follows that page.
          sizeFlows(root)
          const tail = () => charAt(root, { block: second ? 2 : 1, at: 2 })
          const screen = root.getBoundingClientRect()
          const middle = (screen.left + screen.right) / 2
          if (vertical) expect(tail().right).toBeLessThan(screen.left)
          else expect(tail().left).toBeGreaterThan(screen.right)
          expect(showsBookEnd(root, 'ja')).toBe(false)

          expect(placeBookEnd(root, 'ja')).toBe(true)
          expect(Math.abs(root.scrollLeft)).toBe(root.clientWidth)
          const leftHalf = vertical === second
          expect(tail().left).toBeGreaterThan(leftHalf ? screen.left : middle)
          expect(tail().right).toBeLessThan(leftHalf ? middle : screen.right)
          expect(showsBookEnd(root, 'ja')).toBe(true)
        },
      )
    }
  }

  it('does not count the last words underneath the search panel', () => {
    const host = mount(
      <div
        className="book-reader"
        data-panel="search"
        style={{ position: 'relative' }}
      >
        <div className="book-text" style={{ width: 400, height: 220 }}>
          <div className="book-flow" data-flow={0}>
            <p data-block={0}>
              <span data-text>End.</span>
            </p>
          </div>
        </div>
        <div
          className="docked-panel"
          role="dialog"
          aria-label="Search"
          style={{
            position: 'absolute',
            inset: '0 auto auto 0',
            width: 200,
            height: 120,
          }}
        />
      </div>,
    )
    const root = textOf(host)
    const tail = charAt(root, { block: 0, at: 3 })
    const panel = host.querySelector<HTMLElement>(
      '.docked-panel',
    ) as HTMLElement
    expect(tail.right).toBeLessThan(panel.getBoundingClientRect().right)
    expect(tail.bottom).toBeLessThan(panel.getBoundingClientRect().bottom)
    expect(showsBookEnd(root, 'en')).toBe(false)

    panel.style.left = '220px'
    expect(tail.right).toBeLessThan(panel.getBoundingClientRect().left)
    expect(showsBookEnd(root, 'en')).toBe(true)
  })
})

/** `forty` in three flows, so block 20 is the second's and 39 the last's. */
const THREE = { flows: [13, 14, 13] }

describe('bookPages, in each of the four flows', () => {
  for (const flow of FLOWS) {
    for (const three of [false, true]) {
      describe(`${named(flow)}, ${three ? 'three flows' : 'one flow'}`, () => {
        const flowingForty = () => flowing(flow, forty, three ? THREE : {})

        it('shows a block at the top', () => {
          const el = flowingForty()
          show(el, 20)
          expect(topBlock(el)).toBe(20)
          expect(topOf(el)).toEqual({ block: 20, at: 0 })
        })

        it('shows a character inside a block', () => {
          const el = flowingForty()
          show(el, 20, 37)
          expect(shows(el, { block: 20, at: 37 })).toBe(true)
          expect(shows(el, { block: 19, at: 0 })).toBe(false)
        })

        it('turns on, and back', () => {
          const el = flowingForty()
          show(el, 20)
          const page = pagesOf(el, [], 20)?.at
          turn(el, 1)
          const on = topBlock(el)
          expect(on).toBeGreaterThan(20)
          if (flow.paged) expect(pagesOf(el, [], on)?.at).toBe((page ?? 0) + 1)
          turn(el, -1)
          expect(topBlock(el)).toBeLessThan(on)
          if (flow.paged) expect(pagesOf(el, [], 20)?.at).toBe(page)
        })

        it(`counts pages ${flow.paged ? 'paged' : 'not at all, scrolled'}`, () => {
          const pages = pagesOf(flowingForty(), [], 0)
          if (flow.paged) expect(pages?.of).toBeGreaterThanOrEqual(2)
          else expect(pages).toBeUndefined()
        })

        it('finds the character a screen starts on inside a paragraph', () => {
          // In three flows, the paragraph is the last's, after two of a block each.
          const opening = three ? [SAID, SAID] : []
          const el = flowing(
            flow,
            [...opening, SAID.repeat(60)],
            three ? { flows: [1, 1, 1] } : {},
          )
          show(el, opening.length)
          turn(el, 1)
          turn(el, 1)
          const top = topOf(el)
          expect(top.block).toBe(opening.length)
          expect(top.at).toBeGreaterThan(0)
          expect(shows(el, top)).toBe(true)
          expect(shows(el, { block: top.block, at: top.at - 1 })).toBe(false)
          show(el, 0)
          show(el, top.block, top.at)
          expect(topOf(el)).toEqual(top)
        })

        if (flow.paged) {
          it(`turns ${flow.vertical ? 'on at the left third and back at the right' : 'back at the left third and on at the right'}`, () => {
            const el = flowingForty()
            const box = el.getBoundingClientRect()
            const at = (part: number) => box.left + part * box.width
            const left = flow.vertical ? 1 : -1
            expect(pageTurnedBy(el, at(0.1))).toBe(left)
            expect(pageTurnedBy(el, at(0.5))).toBe(0)
            expect(pageTurnedBy(el, at(0.9))).toBe(-left)
          })
        }
      })
    }
  }
})

describe('bookPages, one page paged, at each margin', () => {
  for (const [margins, pad] of [
    ['narrow', 16],
    ['normal', 32],
    ['wide', 64],
  ] as const) {
    it(`turns on a page at a time, every line wholly inside its page, ${margins}`, async () => {
      const el = flowing({ vertical: false, paged: true }, forty, {
        breaks: false,
        margins,
      })
      const flow = getComputedStyle(el.querySelector('.book-flow') as Element)
      expect([flow.paddingLeft, flow.paddingRight]).toEqual([
        `${pad}px`,
        `${pad}px`,
      ])
      const all = everyLine(el)
      const { pages, astray, turns } = await everyPage(el, () => turn(el, 1))
      expect(pages.length, 'more than one page').toBeGreaterThan(2)
      expect(astray, 'lines not inside their page').toEqual([])
      expect(turns, 'turns of other than a page').toEqual([])
      expect(pages.flat(), 'every line once, in order').toEqual(all)
    })
  }
})

/**
 * Whether `el` overlaps the screen `text` shows, by more than a pixel along
 * either axis.
 */
function onTextScreen(text: HTMLElement, el: Element): boolean {
  const box = el.getBoundingClientRect()
  const screen = text.getBoundingClientRect()
  return (
    box.right > screen.left + 1 &&
    box.left < screen.right - 1 &&
    box.bottom > screen.top + 1 &&
    box.top < screen.bottom - 1
  )
}

describe('bookPages, across three flows', () => {
  for (const flow of FLOWS) {
    describe(named(flow), () => {
      it('finds the block at the top in a later flow', () => {
        const el = flowing(flow, forty, THREE)
        show(el, 14)
        expect(topBlock(el)).toBe(14)
        show(el, 27)
        expect(topBlock(el)).toBe(27)
      })

      it('shows a block of the last flow', () => {
        const el = flowing(flow, forty, THREE)
        show(el, 39, 5)
        expect(shows(el, { block: 39, at: 5 })).toBe(true)
      })

      it('names a page of a figure-only flow by that figure', () => {
        const twenty = forty.slice(0, 20)
        const el = flowing(
          flow,
          [...twenty.slice(0, 10), FIGURE, ...twenty.slice(10)],
          { flows: [10, 1, 10] },
        )
        const figure = el.querySelector('[data-figure]') as HTMLElement
        show(el, 10)
        if (flow.paged) {
          // A page tall, the figure has the page between block 9's and 10's.
          turn(el, -1)
        } else {
          // Scrolled, the screen starts halfway into it.
          const start = (rect: DOMRect) =>
            flow.vertical ? -rect.right : rect.top
          const box = figure.getBoundingClientRect()
          const length = flow.vertical ? box.width : box.height
          addProgress(
            el,
            start(box) - start(el.getBoundingClientRect()) + length / 2,
          )
        }
        const anchor = anchorOf(el)
        expect(anchor).toEqual({
          block: 10,
          at: 0,
          figure: -1,
          ...(!flow.paged && { into: expect.closeTo(0.5, 1) }),
        })
        turn(el, 2)
        expect(onTextScreen(el, figure)).toBe(false)
        show(el, anchor.block, anchor.at, anchor)
        expect(onTextScreen(el, figure)).toBe(true)
      })

      if (flow.paged) {
        it('reads a chapter’s closing figure, on a page of its own, as that chapter’s last page', () => {
          // Chapters at blocks 0, 10 and 20, a flow each, one block a page;
          // chapter one's flow ends with a figure a page tall.
          const thirty = forty.slice(0, 30)
          const el = flowing(
            flow,
            [...thirty.slice(0, 10), FIGURE, ...thirty.slice(10)],
            { flows: [11, 10, 10] },
          )
          const entries = [0, 10, 20].map((block) => ({
            block,
            lines: [String(block)],
          }))
          const figure = el.querySelector('[data-figure]') as HTMLElement
          const nine = el.querySelector('[data-block="9"]') as HTMLElement
          const ten = el.querySelector('[data-block="10"]') as HTMLElement
          // The chapter and its pages as the reader reads them off the top block.
          const readout = () => {
            const top = topBlock(el)
            return {
              chapter: entryAt(entries, top),
              pages: pagesOf(el, entries, top)?.chapter,
            }
          }
          show(el, 10)
          expect(readout()).toEqual({ chapter: 1, pages: { at: 1, of: 10 } })
          show(el, 9)
          expect(readout()).toEqual({ chapter: 0, pages: { at: 10, of: 11 } })
          turn(el, 1)
          expect(onTextScreen(el, figure)).toBe(true)
          expect(onTextScreen(el, nine)).toBe(false)
          expect(onTextScreen(el, ten)).toBe(false)
          expect(readout()).toEqual({ chapter: 0, pages: { at: 11, of: 11 } })
        })

        it('counts a figure the budget cut into a flow of its own toward the chapter after it', () => {
          // One file, one block a page: blocks 0 to 9, a figure a page tall,
          // blocks 10 to 19, chapters at 0 and 10, and the budget cutting
          // before the figure and after it.
          const twenty = forty.slice(0, 20)
          const el = flowing(
            flow,
            [...twenty.slice(0, 10), FIGURE, ...twenty.slice(10)],
            { flows: [10, 1, 10] },
          )
          const entries = [0, 10].map((block) => ({
            block,
            lines: [String(block)],
          }))
          show(el, 10)
          expect(pagesOf(el, entries, 10)?.chapter).toEqual({ at: 2, of: 11 })
        })
      }

      it('places the book’s end at the last flow’s last item, a figure', () => {
        const el = flowing(flow, [...forty.slice(0, 26), FIGURE], {
          flows: [13, 13, 1],
        })
        const figure = el.querySelector('[data-figure]') as HTMLElement
        expect(onTextScreen(el, figure)).toBe(false)
        expect(placeBookEnd(el, 'ja')).toBe(true)
        expect(onTextScreen(el, figure)).toBe(true)
      })

      it('looks for the mentions near the screen across a flow’s end', () => {
        const el = flowing(flow, forty, THREE)
        // Scrolled, a screen back from block 14 reaches 12, so the run back
        // crosses the flow's start at a step, past where it starts.
        for (const top of flow.paged ? [12, 13] : [12, 13, 14]) {
          show(el, top)
          const near = blocksNear(el).map((block) =>
            Number(block.dataset.block),
          )
          const twelve = near.indexOf(12)
          expect(twelve).toBeGreaterThanOrEqual(0)
          expect(near[twelve + 1]).toBe(13)
        }
      })
    })
  }
})

/**
 * A paged text 300 px wide in a reader 900 px wide, set in from the right by
 * `beside` px as `book.css` sets it beside a docked panel, and centred in
 * what is left, as a wide window draws it.
 */
function narrow(beside = 0): HTMLElement {
  const host = mount(
    <div
      className="reader"
      style={{
        display: 'flex',
        flexDirection: 'column',
        width: 900,
        height: 300,
      }}
    >
      <div
        className="book-text"
        data-paged
        style={{ width: 300, marginRight: beside }}
      >
        <div className="book-flow" data-flow={0}>
          <p data-block={0}>
            <span data-text>{WORDS.slice(0, 3000)}</span>
          </p>
        </div>
      </div>
    </div>,
  )
  return host.querySelector('.book-text') as HTMLElement
}

describe('the reading area a tap’s thirds are of', () => {
  it('is the reader’s box where the text is narrower, so the room beside the text is in an outer third and the text’s own left third in the middle', () => {
    const el = narrow()
    const reader = el.parentElement as HTMLElement
    expect(el.getBoundingClientRect().left).toBe(300)
    expect(readingArea(el)).toEqual({ left: 0, right: 900 })
    expect(pageTurnedBy(el, 100)).toBe(-1)
    expect(pageTurnedBy(el, 350)).toBe(0)
    expect(pageTurnedBy(el, 550)).toBe(0)
    expect(pageTurnedBy(el, 800)).toBe(1)
    expect(onPage(el, reader, 100)).toBe(true)
    expect(onPage(el, reader, 800)).toBe(true)
    expect(onPage(el, el.querySelector('[data-text]'), 350)).toBe(true)
    expect(onPage(el, document.body, 100)).toBe(false)
  })

  it('stops short of the room set beside the text for a docked panel, which is not the page’s', () => {
    const el = narrow(300)
    const reader = el.parentElement as HTMLElement
    expect(el.getBoundingClientRect().left).toBe(150)
    expect(readingArea(el)).toEqual({ left: 0, right: 600 })
    expect(pageTurnedBy(el, 180)).toBe(-1)
    expect(pageTurnedBy(el, 380)).toBe(0)
    expect(pageTurnedBy(el, 420)).toBe(1)
    expect(onPage(el, reader, 590)).toBe(true)
    expect(onPage(el, reader, 610)).toBe(false)
  })
})

/** Whether some line of block `block` of `el` lies inside its box, top to bottom. */
function drawnOnPage(el: HTMLElement, block: number): boolean {
  const box = el.getBoundingClientRect()
  const words = el.querySelector(`[data-block="${block}"] [data-text]`)
  const range = document.createRange()
  range.selectNodeContents(words as Node)
  return [...range.getClientRects()].some(
    (r) => r.height > 0 && r.top >= box.top - 1 && r.bottom <= box.bottom + 1,
  )
}

describe('bookPages, vertical paged, several short blocks a page', () => {
  it('shows a block on its page, the page’s blocks shown and the one before not', () => {
    const short = Array.from({ length: 40 }, (_, i) =>
      SAID.slice(0, 10 + (i % 4) * 7),
    )
    const el = flowing({ vertical: true, paged: true }, short, {
      breaks: false,
    })
    const between = [...Array(40).keys()].filter((b) => drawnOnPage(el, b))
    // A page holds several blocks, or this tests no more than one a page does.
    expect(between.length).toBeGreaterThan(3)
    for (const k of [9, 10, 11, 17, 23, 30]) {
      show(el, k)
      const on = [...Array(40).keys()].filter((b) => drawnOnPage(el, b))
      const top = topOf(el)
      expect(on).toContain(k)
      expect(topBlock(el)).toBe(on[0])
      expect(topBlock(el)).toBeLessThanOrEqual(k)
      for (const b of on) {
        expect(shows(el, { block: b, at: b === top.block ? top.at : 0 })).toBe(
          true,
        )
      }
      const before =
        top.at > 0
          ? { block: top.block, at: top.at - 1 }
          : { block: top.block - 1, at: short[top.block - 1].length - 1 }
      expect(shows(el, before)).toBe(false)
    }
  })
})

/** Twelve paragraphs of about a page each, and an image before the third. */
const illustrated = {
  title: 'Illustrated',
  hub: 'en',
  editions: {
    en: {
      label: 'English',
      language: 'en',
      blocks: Array.from({ length: 12 }, (_, i) => {
        const text = `Block ${i} opens here. ${WORDS.slice(0, 300)}`
        return {
          text,
          heading: false,
          sentences: [
            [0, 20],
            [20, text.length],
          ],
        }
      }),
      figures: [{ before: 2, image: 0, alt: 'a map' }],
    },
  },
  alignments: [],
}

/** The book reader, 400 by 300, opened at block 5, scrolled or paged. */
async function reader(paged: boolean): Promise<HTMLElement> {
  saveBookLayout({ mode: 'scroll', paged })
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string, init?: RequestInit) => {
      if (url === '/api/works/w/book') return Response.json(illustrated)
      if (url === '/api/works/w/notes') {
        return Response.json(
          { work: 'w', notes: [] },
          { headers: { etag: '"n"' } },
        )
      }
      if (init?.method === 'PUT') return new Response(null, { status: 204 })
      return Response.json({
        positions: [{ edition: 'en', slot: 5, updated: 'now' }],
      })
    }),
  )
  const host = mount(
    <div style={{ width: 400, height: 300 }}>
      <BookReader work="w" onLeave={() => {}} />
    </div>,
  )
  // Each wait its own `act`, which draws what an update set only as it ends.
  for (let i = 0; i < 100 && !host.querySelector('[data-block="5"]'); i++) {
    await act(() => new Promise((done) => setTimeout(done, 10)))
  }
  await fontsLanded()
  return host.querySelector('.book-text') as HTMLElement
}

/** Two frames inside `act`, for the scroll a placing sent to be seen and drawn. */
async function settled() {
  for (let i = 0; i < 2; i++) {
    await act(() => new Promise((done) => requestAnimationFrame(done)))
  }
}

/** A tall image, a blob URL drawn on a canvas, as a book's full-page plate is. */
async function plate(): Promise<string> {
  const canvas = document.createElement('canvas')
  canvas.width = 300
  canvas.height = 900
  const blob = await new Promise<Blob | null>((done) => canvas.toBlob(done))
  if (!blob) throw new Error('the canvas drew no image')
  return URL.createObjectURL(blob)
}

describe('vertical scrolled wheel input while a font is loading', () => {
  afterAll(() => {
    localStorage.removeItem('taiyaku.prefs.book-layout')
    localStorage.removeItem('taiyaku.prefs.book-text')
    vi.unstubAllGlobals()
  })

  it.each(['moves', 'prevented', 'at the boundary'] as const)(
    'keeps scrolled vertical progress when a sideways wheel %s during a font reflow',
    async (wheel) => {
      const host = await opening(
        pair,
        { edition: 'ja', slot: wheel === 'at the boundary' ? 0 : 15 },
        { mode: 'scroll' },
        { writingDirection: 'vertical' },
      )
      const text = textOf(host)
      const startingBlock = topBlock(text)
      // A new request holds loadingdone independently of any warmed faces.
      const face = new FontFace(
        'Shippori Mincho B1',
        `url("${pendingFontUrl}?wheel=${encodeURIComponent(wheel)}")`,
        { unicodeRange: 'U+0' },
      )
      let loaded: Promise<FontFace> | undefined
      onTestFinished(async () => {
        await commands.stopHoldingShippori()
        await loaded
        document.fonts.delete(face)
      })
      await commands.holdShippori()
      document.fonts.add(face)
      loaded = face.load()
      expect(document.fonts.status).toBe('loading')

      // Keep the offsets from layout and from wheel input independently
      // measurable. The passive switch above exercises browser anchoring.
      text.style.overflowAnchor = 'none'
      if (wheel === 'at the boundary') {
        await act(async () => {
          text.style.fontSize = '20px'
          text.scrollLeft = 0
        })
      }
      await settled()
      const before = { left: text.scrollLeft, width: text.scrollWidth }
      if (wheel === 'at the boundary') expect(before.left).toBe(0)
      const { left, top, width, height } = text.getBoundingClientRect()
      await mouse.moveTo(left + width / 2, top + height / 2)
      let layout = { ...before, block: topBlock(text) }
      let dispatched: WheelEvent | undefined
      text.addEventListener(
        'wheel',
        (event) => {
          dispatched = event
          if (wheel === 'prevented') event.preventDefault()
          text.style.fontSize = '24px'
          layout = {
            left: text.scrollLeft,
            width: text.scrollWidth,
            block: topBlock(text),
          }
        },
        { once: true },
      )
      const scrolls: { left: number; width: number }[] = []
      const scrolled = (event: Event) => {
        if (event.isTrusted) {
          scrolls.push({ left: text.scrollLeft, width: text.scrollWidth })
        }
      }
      text.addEventListener('scroll', scrolled)
      onTestFinished(() => text.removeEventListener('scroll', scrolled))
      await act(() =>
        mouse.wheel(0, wheel === 'at the boundary' ? 1000 : -1000),
      )
      await settled()
      expect(dispatched?.isTrusted).toBe(true)
      expect(dispatched?.cancelable).toBe(true)
      expect(dispatched?.defaultPrevented).toBe(wheel !== 'at the boundary')
      expect(layout.width).not.toBe(before.width)
      expect(layout.left).toBe(before.left)
      const moved = wheel === 'moves'
      const destination = topBlock(text)
      const slot = resumeBlock(text)
      if (moved) {
        expect(text.scrollLeft).toBeLessThan(layout.left)
        expect(destination).toBeGreaterThan(layout.block)
        expect(scrolls).toEqual([
          { left: text.scrollLeft, width: layout.width },
        ])
      } else {
        expect(text.scrollLeft).toBe(layout.left)
        expect(scrolls).toEqual([])
      }

      expect(document.fonts.status).toBe('loading')
      await act(async () => {
        await commands.releaseShipporiText()
        await loaded
        await document.fonts.ready
      })
      await settled()
      await act(async () => window.dispatchEvent(new Event('pagehide')))
      const saved = vi
        .mocked(fetch)
        .mock.calls.filter(([, init]) => init?.method === 'PUT')
        .map(([, init]) => JSON.parse(String(init?.body)))
      expect({ shown: topBlock(text), saved }).toEqual({
        shown: moved ? destination : startingBlock,
        saved: moved ? [{ edition: 'ja', slot, save: expect.any(String) }] : [],
      })
    },
  )
})

describe('an image loading after the page is drawn', () => {
  // After every mount is torn down, since a reader saves its place as it
  // goes, to the stubbed server rather than the real one.
  afterAll(() => {
    localStorage.removeItem('taiyaku.prefs.book-layout')
    vi.unstubAllGlobals()
  })
  // The size a wheel sets is stored, and the next test opens at it.
  afterEach(() => localStorage.removeItem('taiyaku.prefs.book-text'))

  it('leaves a scrolled reader where they scrolled to, not on the place they opened at', async () => {
    const text = await reader(false)
    await act(async () => {
      text.scrollBy({ top: -120 })
    })
    await settled()
    const scrolled = topOf(text)
    // Back into block 4, the opening line still in sight below, so the
    // reader's anchor is still that line.
    expect(scrolled.block).toBe(4)
    expect(shows(text, { block: 5, at: 0 })).toBe(true)
    const image = text.querySelector('.book-figure img') as HTMLImageElement
    const src = await plate()
    await act(async () => {
      const loaded = new Promise((done) =>
        image.addEventListener('load', done, { once: true }),
      )
      image.src = src
      await loaded
    })
    await settled()
    const now = topOf(text)
    expect(now.block).toBe(scrolled.block)
    // Within a line's worth of characters of where the reader was.
    expect(Math.abs(now.at - scrolled.at)).toBeLessThan(50)
    URL.revokeObjectURL(src)
  })

  it('keeps a page turned as the image lands, before the text laid out again is drawn', async () => {
    const text = await reader(true)
    const first = { block: 5, at: 0 }
    expect(shows(text, first)).toBe(true)
    const image = text.querySelector('.book-figure img') as HTMLImageElement
    const src = await plate()
    let turned = first
    await act(async () => {
      const loaded = new Promise<void>((done) =>
        image.addEventListener(
          'load',
          () => {
            // Heard after the reader's own listener and in the same task, so
            // before React would draw an update that listener left it.
            window.dispatchEvent(
              new KeyboardEvent('keydown', {
                key: 'PageDown',
                cancelable: true,
              }),
            )
            turned = topOf(text)
            done()
          },
          { once: true },
        ),
      )
      image.src = src
      await loaded
    })
    expect(turned).not.toEqual(first)
    await settled()
    expect(topOf(text)).toEqual(turned)
    expect(shows(text, first)).toBe(false)
    URL.revokeObjectURL(src)
  })

  it('keeps a page turned right after a wheel sets the text larger', async () => {
    const text = await reader(true)
    const first = { block: 5, at: 0 }
    expect(shows(text, first)).toBe(true)
    const size = () => Number.parseFloat(getComputedStyle(text).fontSize)
    const before = size()
    let turned = first
    // One `act`, which draws an update the wheel leaves waiting only as it
    // ends, after the turn.
    await act(async () => {
      text.dispatchEvent(
        new WheelEvent('wheel', {
          deltaY: -100,
          bubbles: true,
          cancelable: true,
        }),
      )
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'PageDown', cancelable: true }),
      )
      turned = topOf(text)
    })
    await settled()
    expect(size()).toBeGreaterThan(before)
    expect(turned).not.toEqual(first)
    expect(topOf(text)).toEqual(turned)
    expect(shows(text, first)).toBe(false)
  })

  for (const paged of [false, true]) {
    it(`leaves the reader on their sentence, ${paged ? 'paged' : 'scrolled'}`, async () => {
      const text = await reader(paged)
      const first = { block: 5, at: 0 }
      expect(shows(text, first)).toBe(true)
      if (!paged) expect(topOf(text)).toEqual(first)
      const image = text.querySelector('.book-figure img') as HTMLImageElement
      const src = await plate()
      await act(async () => {
        const loaded = new Promise((done) =>
          image.addEventListener('load', done, { once: true }),
        )
        image.src = src
        await loaded
      })
      await settled()
      const drawn = image.getBoundingClientRect().height
      expect(drawn).toBeGreaterThan(100)
      // Paged, a plate taller than the page is drawn no taller than it.
      if (paged) expect(drawn).toBeLessThanOrEqual(text.clientHeight)
      expect(shows(text, first)).toBe(true)
      if (!paged) expect(topOf(text)).toEqual(first)
      URL.revokeObjectURL(src)
    })
  }
})

/**
 * A Japanese hub and an English translation, thirty blocks each, block `i`
 * of one the translation of block `i` of the other. Block 17 of the Japanese
 * has `ねずみ` some way into it, past the page it opens.
 */
const pair = {
  title: '猫',
  hub: 'ja',
  editions: {
    ja: {
      label: 'Japanese',
      language: 'ja',
      blocks: Array.from({ length: 30 }, (_, i) => {
        const said = SAID.repeat(3)
        const text =
          i === 17 ? `${said.slice(0, 190)}ねずみ${said.slice(190)}` : said
        return { text, heading: false, sentences: [[0, text.length]] }
      }),
    },
    en: {
      label: 'English',
      language: 'en',
      blocks: Array.from({ length: 30 }, (_, i) => {
        const text = `Block ${i}. ${WORDS.slice(0, 400)}`
        return { text, heading: false, sentences: [[0, text.length]] }
      }),
    },
  },
  alignments: [
    {
      to: 'en',
      links: Array.from({ length: 30 }, (_, i) => [i, i + 1, i, i + 1]),
      sentences: Array.from({ length: 30 }, (_, i) => [i, i + 1, i, i + 1]),
      pins: [],
    },
  ],
}

/** The book reader, 400 by 300, opened on `sent` at `saved`, its layout and text prefs `layout` and `typeset`. */
async function opening(
  sent: unknown,
  saved: { edition: string; slot: number },
  layout: object,
  typeset: object = {},
): Promise<HTMLElement> {
  saveBookLayout(layout)
  localStorage.setItem('taiyaku.prefs.book-text', JSON.stringify(typeset))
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
      return Response.json({ positions: [{ ...saved, updated: 'now' }] })
    }),
  )
  const host = mount(
    <div style={{ width: 400, height: 300 }}>
      <BookReader work="w" onLeave={() => {}} />
    </div>,
  )
  const at = `[data-block="${saved.slot}"]`
  for (let i = 0; i < 100 && !host.querySelector(at); i++) {
    await act(() => new Promise((done) => setTimeout(done, 10)))
  }
  await settled()
  return host
}

/** `key` pressed on the window, and what it drew settled. */
async function pressed(key: string) {
  await act(async () => {
    window.dispatchEvent(
      new KeyboardEvent('keydown', { key, cancelable: true }),
    )
  })
  await settled()
}

/** A click on `el`, and what it drew settled. */
async function clicked(el: Element | null | undefined) {
  if (!el) throw new Error('nothing to click')
  await act(async () => {
    ;(el as HTMLElement).click()
  })
  await settled()
}

/** The settings' writing direction switched between vertical and horizontal, the settings closed again. */
async function flipVertical(host: HTMLElement) {
  await pressed('s')
  const radio = (value: string) =>
    host.querySelector<HTMLInputElement>(
      `.book-settings fieldset input[type="radio"][value="${value}"]`,
    )
  const next = radio('vertical')?.checked ? 'horizontal' : 'vertical'
  await clicked(radio(next))
  await pressed('Escape')
}

/** The settings reset to their defaults, the settings closed again. */
async function resetText(host: HTMLElement) {
  await pressed('s')
  await clicked(
    [...host.querySelectorAll('.book-settings button')].find(
      (b) => b.textContent === 'Reset to defaults',
    ),
  )
  await pressed('Escape')
}

/** The top bar's editions menu set to `name`, the bars hidden again. */
async function layoutTo(host: HTMLElement, name: string) {
  await pressed('Tab')
  await clicked(host.querySelector('.reader-top-bar [aria-haspopup="menu"]'))
  const item = [
    ...host.querySelectorAll('[role="menu"] [role^="menuitem"]'),
  ].find((i) => i.textContent === name)
  await clicked(item)
  await pressed('Escape')
}

const textOf = (host: HTMLElement) =>
  host.querySelector('.book-text') as HTMLElement

describe('the reader’s place, through a switch of how the text is set', () => {
  // Paged, each block opens a page, so the block placed is the page's top.
  const breaks = document.createElement('style')
  breaks.textContent =
    '.book-text[data-paged] > .book-flow > [data-block] { break-before: column }'
  beforeAll(() => {
    document.head.append(breaks)
  })
  afterAll(() => {
    breaks.remove()
    localStorage.removeItem('taiyaku.prefs.book-layout')
    localStorage.removeItem('taiyaku.prefs.book-text')
    vi.unstubAllGlobals()
  })

  for (const paged of [false, true]) {
    const how = paged ? 'paged' : 'scrolled'
    it(`holds the block at the top as vertical is turned on and off, ${how}`, async () => {
      const host = await opening(
        pair,
        { edition: 'ja', slot: 15 },
        { mode: 'scroll', paged },
      )
      expect(topBlock(textOf(host))).toBe(15)
      await flipVertical(host)
      expect(textOf(host).dataset.vertical).toBe('true')
      expect(topBlock(textOf(host))).toBe(15)
      await flipVertical(host)
      expect(textOf(host).dataset.vertical).toBeUndefined()
      expect(topBlock(textOf(host))).toBe(15)
    })

    it(`holds the block at the top through a swap to a horizontal edition and back, vertical and ${how}`, async () => {
      const host = await opening(
        pair,
        { edition: 'ja', slot: 15 },
        { mode: 'scroll', paged },
        { writingDirection: 'vertical' },
      )
      expect(textOf(host).dataset.vertical).toBe('true')
      expect(topBlock(textOf(host))).toBe(15)
      await pressed(' ')
      expect(textOf(host).lang).toBe('en')
      expect(textOf(host).dataset.vertical).toBeUndefined()
      expect(topBlock(textOf(host))).toBe(15)
      await pressed(' ')
      expect(textOf(host).dataset.vertical).toBe('true')
      expect(topBlock(textOf(host))).toBe(15)
    })
  }

  it('holds the block at the top as the text’s settings are reset, vertical with them', async () => {
    const host = await opening(
      pair,
      { edition: 'ja', slot: 15 },
      { mode: 'scroll' },
      { writingDirection: 'vertical' },
    )
    expect(topBlock(textOf(host))).toBe(15)
    await resetText(host)
    expect(textOf(host).dataset.vertical).toBeUndefined()
    expect(topBlock(textOf(host))).toBe(15)
  })

  /** Expect the reader's line after a switch to be `before`'s, within a line's worth of characters. */
  const near = (text: HTMLElement, before: Anchor) => {
    const after = topOf(text)
    expect(after.block).toBe(before.block)
    expect(Math.abs(after.at - before.at)).toBeLessThan(40)
  }

  it('holds the line a reader scrolled back to as vertical is turned on', async () => {
    const host = await opening(
      pair,
      { edition: 'ja', slot: 15 },
      { mode: 'scroll' },
    )
    await act(async () => {
      textOf(host).scrollBy({ top: -150 })
    })
    await settled()
    const before = topOf(textOf(host))
    // Back into block 14, its opening line still in sight below.
    expect(before.block).toBe(14)
    expect(shows(textOf(host), { block: 15, at: 0 })).toBe(true)
    await flipVertical(host)
    expect(textOf(host).dataset.vertical).toBe('true')
    near(textOf(host), before)
  })

  it('shows the page the line a reader scrolled back to is on as the text’s settings are reset', async () => {
    const host = await opening(
      pair,
      { edition: 'ja', slot: 15 },
      { mode: 'scroll' },
      { writingDirection: 'vertical' },
    )
    await act(async () => {
      textOf(host).scrollBy({ left: 60 })
    })
    await settled()
    const before = topOf(textOf(host))
    expect(before.block).toBe(14)
    expect(shows(textOf(host), { block: 15, at: 0 })).toBe(true)
    await resetText(host)
    const text = textOf(host)
    expect(text.dataset.vertical).toBeUndefined()
    expect(text.dataset.paged).toBeDefined()
    const block = String(before.block)
    const start = boxAt(text, { block, at: 0 }) as DOMRect
    const line = boxAt(text, { block, at: before.at }) as DOMRect
    // Its block starts a page earlier, so placed by the block alone the reader
    // would be on the wrong page.
    expect(rectPage(text, line)).toBe(rectPage(text, start) + 1)
    expectOnPage(text, line)
  })

  it('holds the block at the top from vertical to interlinear and back', async () => {
    const host = await opening(
      pair,
      { edition: 'ja', slot: 15 },
      { mode: 'scroll' },
      { writingDirection: 'vertical' },
    )
    expect(topBlock(textOf(host))).toBe(15)
    await layoutTo(host, 'Interlinear')
    expect(textOf(host).querySelector('.book-interlinear')).not.toBeNull()
    expect(textOf(host).dataset.vertical).toBeUndefined()
    expect(topBlock(textOf(host))).toBe(15)
    await layoutTo(host, 'One edition')
    expect(textOf(host).dataset.vertical).toBe('true')
    expect(topBlock(textOf(host))).toBe(15)
  })

  it('turns to the page a match picked is on, vertical and paged', async () => {
    const host = await opening(
      pair,
      { edition: 'ja', slot: 2 },
      { mode: 'scroll', paged: true },
      { writingDirection: 'vertical' },
    )
    await pressed('/')
    const search = host.querySelector('[role="dialog"][aria-label="Search"]')
    await typeInto(
      search?.querySelector('input[type="search"]') as HTMLInputElement,
      'ねずみ',
    )
    await act(() => new Promise((done) => setTimeout(done, 200)))
    await clicked(search?.querySelector('.book-contents button'))
    const found = textOf(host).querySelector('.book-found')
    expect(found?.closest('[data-block]')?.getAttribute('data-block')).toBe(
      '17',
    )
    const page = textOf(host).getBoundingClientRect()
    const lit = (found as Element).getBoundingClientRect()
    expect(lit.height).toBeGreaterThan(0)
    expect(lit.top).toBeGreaterThanOrEqual(page.top)
    expect(lit.bottom).toBeLessThanOrEqual(page.bottom)
    expect(lit.left).toBeGreaterThanOrEqual(page.left)
    expect(lit.right).toBeLessThanOrEqual(page.right)
    // Past the page the block opens, or the match's own page was not sought.
    expect(shows(textOf(host), { block: 17, at: 0 })).toBe(false)
  })
})

/** The box of the character `anchor` names. */
function charAt(text: HTMLElement, { block, at }: Anchor): DOMRect {
  const words = text.querySelector(`[data-block="${block}"] [data-text]`)
  let left = at
  for (const node of words ? wordNodes(words) : []) {
    if (left < node.length) {
      const range = document.createRange()
      range.setStart(node, left)
      range.setEnd(node, left + 1)
      return range.getBoundingClientRect()
    }
    left -= node.length
  }
  throw new Error(`block ${block} has no character ${at}`)
}

/** Twelve Japanese paragraphs of a page or so each, and an image before the third. */
const illustratedJa = {
  title: '挿絵',
  hub: 'ja',
  editions: {
    ja: {
      label: 'Japanese',
      language: 'ja',
      blocks: Array.from({ length: 12 }, () => {
        const text = SAID.repeat(3)
        return { text, heading: false, sentences: [[0, text.length]] }
      }),
      figures: [{ before: 2, image: 0, alt: '地図' }],
    },
  },
  alignments: [],
}

describe('an image loading after a vertical text is drawn, scrolled', () => {
  afterAll(() => {
    localStorage.removeItem('taiyaku.prefs.book-layout')
    localStorage.removeItem('taiyaku.prefs.book-text')
    vi.unstubAllGlobals()
  })

  it('leaves the reader where they scrolled to', async () => {
    const host = await opening(
      illustratedJa,
      { edition: 'ja', slot: 5 },
      { mode: 'scroll', paged: false },
      { writingDirection: 'vertical' },
    )
    const text = textOf(host)
    expect(text.dataset.vertical).toBe('true')
    // A face that lands later can set the text at another length, and the
    // reader then goes back to its place from before the scroll.
    await fontsLanded()
    await act(async () => {
      text.scrollBy({ left: -120 })
    })
    await settled()
    const scrolled = topOf(text)
    expect(scrolled.block).toBe(5)
    expect(scrolled.at).toBeGreaterThan(0)
    const before = charAt(text, scrolled).left
    const image = text.querySelector('.book-figure img') as HTMLImageElement
    const src = await plate()
    await act(async () => {
      const loaded = new Promise((done) =>
        image.addEventListener('load', done, { once: true }),
      )
      image.src = src
      await loaded
    })
    await settled()
    expect(image.getBoundingClientRect().width).toBeGreaterThan(50)
    expect(topOf(text).block).toBe(scrolled.block)
    // Where the reader's character is drawn, to the pixel, not a count of
    // characters: a vertical line holds few, so a count loose enough to
    // allow for a line's rounding passes the text moved on a line or more.
    expect(Math.abs(charAt(text, scrolled).left - before)).toBeLessThanOrEqual(
      1,
    )
    URL.revokeObjectURL(src)
  })
})
