import { afterAll, describe, expect, it, vi } from 'vitest'
import type { Book } from '../src/book'
import { canSpreadVertically, topBlock } from '../src/bookPages'
import '../src/index.css'
import { botchan } from './support/botchan'
import { long } from './support/chapters'
import {
  forReal,
  opened,
  pressed,
  SPREAD,
  type View,
} from './support/spreadReader'

/**
 * A page's height in the open reader, and its turn counted as reading, in
 * every engine (`IN_EVERY_ENGINE` in `vite.config.ts`): a horizontal page
 * fills the window, a vertical one, whose height is its line's length, does
 * not, and neither the bars nor the settings move the text they are drawn
 * over.
 */

vi.mock('../src/Account', () => ({ Account: () => null }))

/** Where the reader keeps the editions compared with work `w` (`columnsKey` in `BookReader.tsx`). */
const COLUMNS = 'taiyaku.book-columns.w'

// After every mount is torn down, since a reader saves its place as it goes,
// to the stubbed server rather than the real one.
afterAll(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
  localStorage.removeItem('taiyaku.prefs.book-text')
  localStorage.removeItem(COLUMNS)
  vi.unstubAllGlobals()
})

/** A desktop window well over a vertical page's height. */
const TALL: View = { name: '1440 by 1200', width: 1440, height: 1200 }

/** The text's size in px, its column's width in ems, and a page's margin on each side in px (`--space-6`). */
const SIZE = 18
const COLUMN = 34
const MARGIN = 32

const TYPESET = { textSize: SIZE, columnWidth: COLUMN, margins: 'normal' }
const ONE_PAGE = { paged: true, twoPages: false }

const english = (): Book => long({ length: 20_000 })

interface Page {
  name: string
  layout: object
  sent: () => Book
  /** What the text carries only in this layout, so a case cannot pass in another. */
  drawn: string
}

const HORIZONTAL: Page[] = [
  {
    name: 'one page',
    layout: ONE_PAGE,
    sent: english,
    drawn: ':not([data-spread], [data-compared])',
  },
  {
    name: 'two pages',
    layout: SPREAD,
    sent: english,
    drawn: '[data-spread]:not([data-compared])',
  },
  {
    name: 'compared',
    layout: { mode: 'compare', paged: true },
    sent: () => long({ length: 2_000, paired: true, short: true }),
    drawn: '[data-compared]',
  },
]

describe('a page of the book reader', () => {
  it.each(HORIZONTAL)(
    'draws a page as tall as the window: $name',
    async ({ layout, sent, drawn }) => {
      localStorage.removeItem(COLUMNS)
      const text = await opened(TALL, sent(), layout, TYPESET)
      expect(
        text.matches(`[data-paged]:not([data-vertical])${drawn}`),
        'the layout asked for',
      ).toBe(true)
      const { height } = text.getBoundingClientRect()
      expect(Math.abs(height - TALL.height), `${height} px high`).toBeLessThan(
        1,
      )
    },
  )

  it('leaves a vertical page at its line’s length', async () => {
    const text = await opened(TALL, botchan(), ONE_PAGE, {
      ...TYPESET,
      writingDirection: 'vertical',
    })
    expect(
      text.matches('[data-paged][data-vertical]:not([data-spread])'),
      'one vertical page',
    ).toBe(true)
    const { top, height } = text.getBoundingClientRect()
    const line = COLUMN * SIZE + 2 * MARGIN
    expect(Math.abs(height - line), `${height} px high`).toBeLessThan(1)
    const middle = top + height / 2
    expect(
      Math.abs(middle - TALL.height / 2),
      `its middle at ${middle}`,
    ).toBeLessThan(1)
  })

  it('keeps the text where it is as the bars and the settings open', async () => {
    const text = await opened(TALL, english(), ONE_PAGE, TYPESET)
    const reader = text.closest('.book-reader') as HTMLElement
    const first = text.querySelector('[data-block="0"]') as HTMLElement
    const place = () => ({
      text: text.getBoundingClientRect().toJSON(),
      first: first.getBoundingClientRect().toJSON(),
      scrollLeft: text.scrollLeft,
    })
    // A page on, so that a text sent back to its start is seen too.
    await pressed('PageDown')
    expect(reader.querySelector('.reader-readout'), 'the bars').toBeNull()
    const before = place()
    expect(before.scrollLeft).toBeGreaterThan(0)

    await pressed('Tab')
    expect(reader.querySelector('.reader-readout'), 'the bars').not.toBeNull()
    expect(place(), 'under the bars').toEqual(before)

    await pressed('s')
    expect(
      reader.querySelector('.book-settings'),
      'the settings',
    ).not.toBeNull()
    expect(place(), 'under the settings').toEqual(before)
  })
})

/** When the clock stands as a book opens. */
const START = Date.parse('2026-12-29T10:00:00Z')

/** The text `move`d, outside `act` as a reader does, and settled once it is `there`. */
const moved = (there: () => boolean, move: () => unknown) =>
  forReal(async () => {
    move()
    await vi.waitFor(() => expect(there()).toBe(true))
  })

/** The minutes left that the readout names after two minutes' reading. */
function minutesLeft(text: HTMLElement): number | undefined {
  const words = text.closest('.book-reader')?.querySelector('.reader-readout')
  const left = /2m read · ~(\d+)m left/.exec(words?.textContent ?? '')
  return left ? Number(left[1]) : undefined
}

interface Turned {
  name: string
  layout: object
  sent: () => Book
  typeset?: object
  /** Presses until a block opens on the page: a paragraph can run over one. */
  presses: number
  /** That the turns carried more than scroll's limit on one move. */
  past?: number
  drawn: () => string
}

/** A window and a text size at which a page holds over 3,000 characters. */
const LARGE: View = { name: '1440 by 1440', width: 1440, height: 1440 }
const SMALL = { ...TYPESET, textSize: 12 }
const VERTICAL = { ...TYPESET, writingDirection: 'vertical' }

const TURNED: Turned[] = [
  {
    name: 'one page',
    layout: ONE_PAGE,
    sent: english,
    presses: 1,
    past: 3000,
    drawn: () => ':not([data-spread], [data-compared])',
  },
  {
    name: 'two pages',
    layout: SPREAD,
    sent: english,
    presses: 1,
    past: 3000,
    drawn: () => '[data-spread]:not([data-compared])',
  },
  {
    name: 'compared',
    layout: { mode: 'compare', paged: true },
    sent: () => long({ length: 6_000, paired: true, short: true }),
    presses: 1,
    drawn: () => '[data-compared]',
  },
  {
    name: 'vertical',
    layout: ONE_PAGE,
    sent: botchan,
    typeset: VERTICAL,
    presses: 3,
    drawn: () => '[data-vertical]:not([data-spread])',
  },
  {
    name: 'vertical, two pages where the browser can',
    layout: SPREAD,
    sent: botchan,
    typeset: VERTICAL,
    presses: 2,
    drawn: () =>
      canSpreadVertically()
        ? '[data-vertical][data-spread]'
        : '[data-vertical]:not([data-spread])',
  },
]

describe('a turn of the page, counted as reading', () => {
  /** The characters before the top block, and from it to its chapter's end. */
  const measured = (text: HTMLElement, { hub, editions }: Book) => {
    const { blocks } = editions[hub]
    const now = topBlock(text)
    const next = blocks.findIndex((block, i) => i > now && block.heading)
    const length = (from: number, to?: number) =>
      blocks.slice(from, to).reduce((sum, { text }) => sum + text.length, 0)
    return {
      read: length(0, now),
      ahead: length(now, next < 0 ? undefined : next),
    }
  }

  it.each(
    TURNED.flatMap((shape) =>
      (['instant', 'slide'] as const).map((transition) => ({
        ...shape,
        transition,
      })),
    ),
  )(
    'counts all a turn carries: $name, $transition',
    async ({ layout, sent, typeset, presses, past, drawn, transition }) => {
      localStorage.removeItem(COLUMNS)
      vi.useFakeTimers({ toFake: ['Date'], now: START })
      try {
        const book = sent()
        const text = await opened(
          LARGE,
          book,
          { ...layout, pageTransition: transition },
          typeset ?? SMALL,
        )
        expect(
          text.matches(`[data-paged]${drawn()}`),
          'the layout asked for',
        ).toBe(true)
        await pressed('Tab')
        vi.setSystemTime(START + 120_000)
        let scrolls = 0
        text.addEventListener('scroll', () => {
          scrolls++
        })
        const down =
          text.matches('[data-vertical]') && !text.matches('[data-spread]')
        const size = down ? text.clientHeight : text.clientWidth
        const at = () => Math.abs(down ? text.scrollTop : text.scrollLeft)
        for (let page = 1; page <= presses; page++) {
          await moved(
            () => Math.abs(at() - page * size) < 1,
            () =>
              window.dispatchEvent(
                new KeyboardEvent('keydown', {
                  key: 'PageDown',
                  cancelable: true,
                }),
              ),
          )
        }
        if (transition === 'slide') {
          expect(scrolls, 'scrolls of a slide').toBeGreaterThan(presses)
        }
        const { read, ahead } = measured(text, book)
        expect(read, 'carried').toBeGreaterThan(past ?? 0)
        expect(minutesLeft(text)).toBe(Math.round(ahead / (read / 2)))
      } finally {
        vi.useRealTimers()
      }
    },
  )

  it('counts no jump in pages, before a turn or after one', async () => {
    vi.useFakeTimers({ toFake: ['Date'], now: START })
    try {
      const book = english()
      const text = await opened(TALL, book, ONE_PAGE, TYPESET)
      await pressed('Tab')
      vi.setSystemTime(START + 120_000)
      const jump = (page: number) => {
        const left = page * text.clientWidth
        // As the browser moves the text to a word it finds.
        return moved(
          () => Math.abs(text.scrollLeft - left) < 1,
          () => text.scrollTo({ left }),
        )
      }
      await jump(4)
      expect(minutesLeft(text), 'a jump alone').toBeUndefined()

      const from = measured(text, book).read
      await pressed('PageDown')
      const read = measured(text, book).read - from
      expect(read).toBeGreaterThan(0)
      await jump(7)
      const { ahead } = measured(text, book)
      expect(minutesLeft(text), 'a jump after a turn').toBe(
        Math.round(ahead / (read / 2)),
      )
    } finally {
      vi.useRealTimers()
    }
  })
})
