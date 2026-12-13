import type { CSSProperties, ReactNode } from 'react'
import { describe, expect, it } from 'vitest'
import { sizeFlows } from '../src/bookPages'
import '../src/index.css'
import { channels } from './support/colour'
import { numberBox } from './support/lineNumber'
import { mount } from './support/mount'

/**
 * A verse line's printed number (`[data-line]::before` in `book.css`) in
 * every engine (`IN_EVERY_ENGINE` in `vite.config.ts`): each places the
 * number's box, runs its digits back from the box's end and hit-tests them
 * by its own code, and a number is read off the screen (`numberBox`), so
 * only a run in each sees where its digits are drawn.
 */

/** Numbers of one to five digits: the longest overflow their box the most. */
const NUMBERS = [7, 120, 1189, 12345]

const WORDS = {
  across: {
    plain: 'Of Man’s first disobedience.',
    lines: ['Sing, Muse', 'Of that tree', 'And the fruit', 'Brought death'],
  },
  down: {
    plain: '吾輩は猫である。',
    lines: ['名前はまだ無い', 'どこで生れたか', 'とんと見当が', '何でも薄暗い'],
  },
}

type Case = {
  size: number
  indent: boolean
  vertical: boolean
  paged?: boolean
}

const named = (view: Case) => ({
  ...view,
  name: `${view.size} px, indent ${view.indent ? 'on' : 'off'}, ${view.vertical ? 'down' : 'across'}${view.paged ? ', paged' : ''}`,
})

/**
 * Scrolled at 18 and 40 px, and paged at 18 px alone: paged, a page's side
 * padding is all the room beside a block, which holds a five-digit number's
 * digits past their middle at 18 px but not at 40.
 */
const CASES = [
  ...[18, 40].flatMap((size) =>
    [false, true].flatMap((indent) =>
      [false, true].map((vertical) => named({ size, indent, vertical })),
    ),
  ),
  ...[false, true].flatMap((indent) =>
    [false, true].map((vertical) =>
      named({ size: 18, indent, vertical, paged: true }),
    ),
  ),
]

/**
 * `.book-text` in a 400 by 400 reader, its blocks a 240 px column, so
 * scrolled the 80 px beside a block, inside the text's own clip, reaches past
 * the middle of a five-digit number's digits at 40 px; paged, its flows sized
 * as `BookReader` sizes them.
 */
function book(
  children: ReactNode,
  {
    size,
    indent,
    vertical,
    paged = false,
    page = 'dark',
  }: Case & { page?: string },
): HTMLElement {
  const host = mount(
    <div
      className="reader"
      style={{
        display: 'flex',
        flexDirection: 'column',
        width: 400,
        height: 400,
      }}
    >
      <div
        className="book-text"
        data-page={page}
        data-indent={indent || undefined}
        data-vertical={vertical || undefined}
        data-paged={paged || undefined}
        lang={vertical ? 'ja' : 'en'}
        style={
          {
            '--book-text-size': `${size}px`,
            '--book-line-spacing': 1.6,
            '--book-column-width': '240px',
          } as CSSProperties
        }
      >
        <div className="book-flow" data-flow={0}>
          {children}
        </div>
      </div>
    </div>,
  )
  const text = host.querySelector('.book-text') as HTMLElement
  if (paged) sizeFlows(text)
  return text
}

/** A plain paragraph, so an indent reaches the verse lines after it, then a verse line to each of `NUMBERS`. */
const verses = (vertical: boolean) => {
  const { plain, lines } = vertical ? WORDS.down : WORDS.across
  return [
    <p key={0} data-block={0}>
      <span data-text>{plain}</span>
    </p>,
    ...NUMBERS.map((number, i) => (
      <p key={number} data-block={i + 1} data-line={number}>
        <span data-text>{lines[i]}</span>
      </p>
    )),
  ]
}

/** `text`'s verse lines, checked to be one to each of `NUMBERS`, in order. */
const numbered = (text: HTMLElement) => {
  const blocks = [...text.querySelectorAll<HTMLElement>('[data-line]')]
  expect(blocks.map((block) => Number(block.dataset.line))).toEqual(NUMBERS)
  return blocks
}

const isVertical = (block: Element) =>
  getComputedStyle(block).writingMode.startsWith('vertical')

/** The first box of `block`'s text, a line's worth. */
function firstLine(block: Element): DOMRect {
  const range = document.createRange()
  range.selectNodeContents(block.querySelector('[data-text]') ?? block)
  const [first] = [...range.getClientRects()].filter(
    (rect) => rect.width > 0 && rect.height > 0,
  )
  return first
}

/**
 * `block`'s number with its digits run back from 0.8 of its own size out
 * from the block, as `book.css` sets it: so the line's indent, which the box
 * carries at its far end, moves no digit, and the last digit is where it was.
 */
function expectWhereItStood(block: HTMLElement) {
  const { near, width, line } = numberBox(block)
  const size = Number.parseFloat(getComputedStyle(block, '::before').fontSize)
  const said = `number ${block.dataset.line}: ${near} out, ${width} wide, set at ${size}px`
  expect(Math.abs(near - 0.8 * size), said).toBeLessThanOrEqual(0.75)
  expect(width, said).toBeGreaterThan(0)
  const box = block.getBoundingClientRect()
  const middle = near + width / 2
  const hit = isVertical(block)
    ? document.elementFromPoint(line.left + line.width / 2, box.top - middle)
    : document.elementFromPoint(box.left - middle, line.top + line.height / 2)
  expect(
    hit === block,
    `${said}: ${hit?.outerHTML.slice(0, 80)} at the digits' middle`,
  ).toBe(true)
}

/** `block` brought on screen, scrolled: paged, every block here is on the first page. */
const shown = (block: Element, view: Case) => {
  if (!view.paged) block.scrollIntoView({ block: 'center', inline: 'center' })
}

/**
 * A verse line with a translation set under it, as interlinear sets one: the
 * line passes the translation's end margin on to the line after it, as any
 * block passes its last child's. Interlinear text is never vertical
 * (`BookReader`'s `vertical`), so only text across carries one.
 */
const INTERLINEAR = (
  <p key="interlinear" data-block={5} data-line={8}>
    <span data-text>
      <span>Sing, heavenly Muse</span>
      <span className="book-interlinear" data-aside data-interlinear={0}>
        Chante, Muse céleste
      </span>
    </span>
  </p>
)

describe.each(CASES)('a verse line’s number, $name', (view) => {
  it('sets each number where it stood, its digits ending 0.8 of its own size out from the line', () => {
    const text = book(verses(view.vertical), view)
    for (const block of numbered(text)) {
      shown(block, view)
      expectWhereItStood(block)
    }
  })

  it('keeps every number where it stood as a line is laid out again', () => {
    const text = book(verses(view.vertical), view)
    const blocks = numbered(text)
    // New words in the second line, laid out again as a note's dot or a
    // marked match lays it out.
    const words = blocks[1].querySelector('[data-text]') as HTMLElement
    words.append(view.vertical ? 'と' : ' and')
    text.getBoundingClientRect()
    for (const block of blocks) {
      shown(block, view)
      expectWhereItStood(block)
    }
  })

  it('leaves the line’s words and the block’s size as they were', () => {
    const text = book(
      [...verses(view.vertical), ...(view.vertical ? [] : [INTERLINEAR])],
      view,
    )
    const extent = (rect: DOMRect) => (view.vertical ? rect.width : rect.height)
    const lines = [...text.querySelectorAll<HTMLElement>('[data-line]')]
    expect(lines).toHaveLength(NUMBERS.length + (view.vertical ? 0 : 1))
    for (const block of lines) {
      shown(block, view)
      const box = block.getBoundingClientRect()
      const first = firstLine(block)
      const start = view.vertical ? first.top - box.top : first.left - box.left
      expect(start, `line ${block.dataset.line}'s words`).toBeCloseTo(
        view.indent ? 1.5 * view.size : 0,
        0,
      )
      const number = block.dataset.line ?? ''
      block.removeAttribute('data-line')
      const bare = extent(block.getBoundingClientRect())
      block.dataset.line = number
      expect(extent(box), `line ${number}'s block`).toBeCloseTo(bare, 0)
    }
  })
})

/** A picture with a height of its own, which a line sets as an inline image. */
const PICTURE = (() => {
  const canvas = document.createElement('canvas')
  canvas.width = 10
  canvas.height = 20
  return canvas.toDataURL()
})()

describe.each(CASES.filter(({ indent }) => !indent))(
  'a verse line opening on a picture, $name',
  (view) => {
    it('sets the number beside a first line taller than the text', async () => {
      const text = book(
        <p data-block={0} data-line={7}>
          <span data-text>
            <img
              className="book-inline-image"
              src={PICTURE}
              alt=""
              style={{ blockSize: '2em', inlineSize: '1em' }}
            />
            {view.vertical ? '名前' : 'Sing'}
          </span>
        </p>,
        view,
      )
      const block = text.querySelector('p') as HTMLElement
      await (block.querySelector('img') as HTMLImageElement).decode()
      const box = block.getBoundingClientRect()
      // One line, the picture making it taller than a line of text.
      expect(view.vertical ? box.width : box.height).toBeGreaterThan(
        1.6 * view.size + 1,
      )
      expect(view.vertical ? box.width : box.height).toBeLessThan(
        3.2 * view.size,
      )
      expectWhereItStood(block)
    })
  },
)

describe('a verse line’s number, dimmed', () => {
  it('dims a number by its colour, not by opacity, on the dark page and on paper', () => {
    for (const page of ['dark', 'paper']) {
      const text = book(verses(false), {
        size: 18,
        indent: false,
        vertical: false,
        page,
      })
      for (const block of numbered(text)) {
        const number = getComputedStyle(block, '::before')
        const said = `number ${block.dataset.line} on ${page}: ${number.color}`
        expect(number.opacity, said).toBe('1')
        const ink = channels(getComputedStyle(block).color)
        const drawn = channels(number.color)
        expect(drawn.r, said).toBeCloseTo(ink.r, 0)
        expect(drawn.g, said).toBeCloseTo(ink.g, 0)
        expect(drawn.b, said).toBeCloseTo(ink.b, 0)
        expect(Math.abs(drawn.a - 0.55), said).toBeLessThanOrEqual(0.01)
      }
    }
  })
})

/**
 * A paged compared row as the reader draws one in a 400 px window, where
 * every edition after the first is stacked under it, set in from the side:
 * a plain paragraph in the first cell, a verse line to each of `NUMBERS` in
 * the second. A cell's paragraphs carry `data-pick`, not `data-block`.
 */
function compared(size: number): HTMLElement {
  const { plain, lines } = WORDS.across
  const host = mount(
    <div
      style={{
        display: 'flex',
        flexDirection: 'column',
        width: 400,
        height: 600,
      }}
    >
      <div className="book-area">
        <div
          className="book-text"
          lang="en"
          data-page="dark"
          data-paged
          data-compared
          style={
            {
              '--book-text-size': `${size}px`,
              '--book-line-spacing': 1.6,
              '--book-column-width': '544px',
              '--columns': 2,
            } as CSSProperties
          }
        >
          <div className="book-flow" data-flow={0}>
            <div className="book-row" data-block={0}>
              <div className="book-cell" data-column="en">
                <p data-pick="left:0">
                  <span data-text>{plain}</span>
                </p>
              </div>
              <div className="book-cell" data-column="fr">
                {NUMBERS.map((number, i) => (
                  <p key={number} data-pick={`right:${i}`} data-line={number}>
                    <span data-text>{lines[i]}</span>
                  </p>
                ))}
              </div>
            </div>
          </div>
        </div>
      </div>
    </div>,
  )
  const text = host.querySelector('.book-text') as HTMLElement
  sizeFlows(text)
  return text
}

describe.each([18, 40])('a compared row, paged, at %i px', (size) => {
  it('sets a compared cell’s number in the cell’s margin', () => {
    for (const block of numbered(compared(size))) expectWhereItStood(block)
  })
})
