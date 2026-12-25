import { act } from 'react'
import { afterAll, describe, expect, it, onTestFinished, vi } from 'vitest'
import { userEvent } from 'vitest/browser'
import type { Block, Book } from '../src/book'
import { resumeBlock } from '../src/bookPages'
import '../src/index.css'
import { settleUntil } from './support/async'
import { botchan, pageImages } from './support/botchan'
import { typeInto } from './support/input'
import { numberBox } from './support/lineNumber'
import { speaksNothing } from './support/speech'
import {
  clickedForReal,
  DESKTOP,
  ENDS,
  endsRight,
  expectSpread,
  focusFrame,
  forReal,
  imagesDecoded,
  layoutClicked,
  LANDSCAPE,
  opened,
  PORTRAIT,
  pagesRead,
  png,
  pressed,
  resized,
  SPREAD,
  settled,
  switchedOffAndOn,
  typed,
  VIEWS,
} from './support/spreadReader'
import {
  at,
  boxAt,
  everyLine,
  everySpread,
  facing,
  firstShown,
  inside,
  itemsOf,
  linesShown,
  meets,
  on,
  pageBoxes,
  showing,
  snap,
} from './support/spreads'

vi.mock('../src/Account', () => ({ Account: () => null }))

// A figure's image from nowhere unless a test draws one, which fails at once:
// the dev server's proxy has no server behind it to ask.
const figureImage = vi.hoisted(() => ({ url: 'data:,' }))
vi.mock('../src/book', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/book')>()),
  bookImageUrl: () => figureImage.url,
}))

// This file runs in WebKit and Firefox as well as Chromium (`TWO_PAGES` in
// `vite.config.ts`), so nothing here may drive CDP, which only Chromium has.
// `support/touch.ts`'s taps do, so two pages' taps belong in
// `bookTaps.browser.test.tsx`.

// After every mount is torn down, since a reader saves its place as it goes,
// to the stubbed server rather than the real one.
afterAll(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
  localStorage.removeItem('taiyaku.prefs.book-text')
  vi.unstubAllGlobals()
})

const WORDS =
  'It was a bright cold day in April, and the clocks were striking thirteen. '

/** A block of `text` as one sentence. */
const sentence = (text: string, heading = false): Block => ({
  text,
  heading,
  sentences: [[0, text.length]],
})

/**
 * An English book of four headed chapters, its paragraphs of differing
 * lengths so that pages start and end inside them.
 */
function english(): Book {
  const blocks = Array.from({ length: 48 }, (_, i) =>
    i % 12 === 0
      ? sentence(`Chapter ${i / 12 + 1}`, true)
      : sentence(`Block ${i}. ${WORDS.repeat(3 + ((i * 7) % 11))}`),
  )
  return {
    title: 'April',
    hub: 'en',
    editions: { en: { label: 'English', language: 'en', blocks } },
    alignments: [],
  }
}

const SAID =
  '吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。何でも薄暗いじめじめした所でニャーニャー泣いていた事だけは記憶している。'

/**
 * `bookPlace.browser.test.tsx`'s two editions, aligned block by block, with
 * no figures: read in English, interlinear sets the Japanese under each
 * block's one sentence.
 */
function translated(): Book {
  return {
    title: '猫',
    hub: 'ja',
    editions: {
      ja: {
        label: 'Japanese',
        language: 'ja',
        blocks: Array.from({ length: 30 }, () => sentence(SAID.repeat(3))),
      },
      en: {
        label: 'English',
        language: 'en',
        blocks: Array.from({ length: 30 }, (_, i) =>
          sentence(`Block ${i}. ${WORDS.repeat(9 + (i % 5))}`),
        ),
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
}

/**
 * The lines of `shown`, or else of those the text shows now, that lie inside
 * neither page of the spread showing, each written out. Across the lines, a
 * page reaches the text's own top and bottom edges, where it clips: a column
 * breaks between lines, so none is cut there, and a heading's letters can
 * rise past its line box into the padding above a page it opens.
 */
function linesAstray(text: HTMLElement, shown = linesShown(text)): string[] {
  const box = text.getBoundingClientRect()
  const reach = (page: DOMRect) =>
    new DOMRect(page.x, box.top, page.width, box.height)
  const pages = pageBoxes(text)
  const first = reach(pages.first)
  const second = reach(pages.second)
  const hair = 0.5 + snap(text)
  return shown
    .filter(
      (line) =>
        !inside(line.rect, first, hair) && !inside(line.rect, second, hair),
    )
    .map(
      (line) =>
        `${line.id} at ${at(line.rect)}, pages ${at(first)} and ${at(second)}, scrolled ${text.scrollLeft}`,
    )
}

/**
 * `text` turned on until a turn moves nothing, where it shows a whole
 * spread holding the book's last line, and words on its first page: a book
 * of text, whose count of pages a resize or a size step changes.
 */
async function endsOnLastLine(text: HTMLElement) {
  for (let i = 0; i < 1000; i++) {
    const there = text.scrollLeft
    await pressed('PageDown')
    if (text.scrollLeft === there) break
  }
  expectSpread(
    text,
    Math.round(text.scrollLeft / text.clientWidth),
    'a whole spread',
  )
  const shown = linesShown(text)
  expect(
    shown.map((line) => line.id),
    'the last line',
  ).toContain(everyLine(text).at(-1))
  const { first } = pageBoxes(text)
  expect(
    shown.some((line) => meets(line.rect, first)),
    'words on the first page',
  ).toBe(true)
}

describe('horizontal spreads', () => {
  const cases = [
    ...VIEWS.map((view) => ({
      name: view.name,
      view,
      sent: english,
      layout: SPREAD,
      typeset: {},
      edition: undefined as string | undefined,
      search: false,
    })),
    {
      name: `${DESKTOP.name}, the search docked beside it`,
      view: DESKTOP,
      sent: english,
      layout: SPREAD,
      typeset: {},
      edition: undefined,
      search: true,
    },
    {
      name: `${LANDSCAPE.name}, interlinear`,
      view: LANDSCAPE,
      sent: translated,
      layout: { ...SPREAD, mode: 'interlinear' },
      typeset: {},
      edition: 'en',
      search: false,
    },
    {
      name: `${LANDSCAPE.name}, at 40 px text, where the side padding is 1em`,
      view: LANDSCAPE,
      sent: english,
      layout: SPREAD,
      typeset: { textSize: 40 },
      edition: undefined,
      search: false,
    },
    {
      name: `${LANDSCAPE.name}, at wide margins`,
      view: LANDSCAPE,
      sent: english,
      layout: SPREAD,
      typeset: { margins: 'wide' },
      edition: undefined,
      search: false,
    },
  ]
  for (const { name, view, sent, layout, typeset, edition, search } of cases) {
    it(`lays every line of every spread inside one of its pages, and each line on one spread only, ${name}`, async () => {
      const text = await opened(view, sent(), layout, typeset, { edition })
      expect(text.matches('[data-spread]')).toBe(true)
      if ('textSize' in typeset) {
        // At the default size the padding is `--space-6`, and a gutter that
        // forgot the `1em` would still match it. A page's padding is its
        // flow's.
        const style = getComputedStyle(
          text.querySelector('.book-flow') as HTMLElement,
        )
        expect(
          Number.parseFloat(style.paddingLeft),
          'the side padding 1em',
        ).toBe(Number.parseFloat(style.fontSize))
      }
      if ('margins' in typeset) {
        const style = getComputedStyle(
          text.querySelector('.book-flow') as HTMLElement,
        )
        expect(style.paddingLeft, 'the side padding wide').toBe('64px')
      }
      if (search) {
        const wide = text.clientWidth
        await pressed('/')
        expect(
          document.querySelector('[data-panel="search"]'),
          'the search docked',
        ).not.toBeNull()
        expect(text.clientWidth, 'both pages narrowed').toBeLessThan(wide)
      }
      if (edition === 'en') {
        expect(
          text.querySelector('.book-interlinear'),
          'a translation set under a sentence',
        ).not.toBeNull()
      }
      const all = everyLine(text)
      const astray: string[] = []
      const spreads = await everySpread(text, async (shown) => {
        astray.push(...linesAstray(text, shown))
        await pressed('PageDown')
      })
      expect(spreads.length, 'more than one spread').toBeGreaterThan(1)
      expect(astray, 'lines not inside a page').toEqual([])
      const seen = spreads.flat()
      expect(
        seen.filter((id, i) => seen.indexOf(id) !== i),
        'lines on two spreads',
      ).toEqual([])
      expect(
        all.filter((id) => !seen.includes(id)),
        'lines on no spread',
      ).toEqual([])
    })
  }

  for (const view of VIEWS) {
    it(`turns two pages on and back, ${view.name}`, async () => {
      const text = await opened(view, pageImages(8), SPREAD, {})
      focusFrame()
      expect(facing(text, 1)).toEqual(['page 1', 'page 2'])
      for (const [on, back] of [
        ['PageDown', 'PageUp'],
        ['ArrowRight', 'ArrowLeft'],
      ]) {
        await typed(on)
        expect(facing(text, 1), on).toEqual(['page 3', 'page 4'])
        expectSpread(text, 1, on)
        await typed(back)
        expect(facing(text, 1), back).toEqual(['page 1', 'page 2'])
        expectSpread(text, 0, back)
      }
    })

    it(`sets the cover alone on the right page, the left one empty, and pairs the pages after it from the next spread, ${view.name}`, async () => {
      const text = await opened(
        view,
        pageImages(5, { cover: true }),
        SPREAD,
        {},
        { fresh: true },
      )
      expect(text.matches('[data-cover]')).toBe(true)
      const { first, second } = pageBoxes(text)
      const cover = text.querySelector('[data-page-image]') as HTMLElement
      expect(cover.querySelector('img')?.alt).toBe('page 1')
      expect(
        inside(cover.getBoundingClientRect(), second),
        `the cover at ${at(cover.getBoundingClientRect())}, the right page ${at(second)}`,
      ).toBe(true)
      expect(
        itemsOf(text)
          .filter((child) => meets(child.getBoundingClientRect(), first))
          .map((child) => child.outerHTML.slice(0, 80)),
        'on the left page',
      ).toEqual([])
      expect(
        linesShown(text)
          .filter((line) => meets(line.rect, first))
          .map((line) => line.id),
        'lines on the left page',
      ).toEqual([])
      await pressed('PageDown')
      expect(facing(text, 2)).toEqual(['page 2', 'page 3'])
      await pressed('PageDown')
      expect(facing(text, 2)).toEqual(['page 4', 'page 5'])
    })

    for (const end of ENDS) {
      it(`ends an odd count on a spread with its second page empty and an even count on its last two, and never shows a page twice, ${end.name}, ${view.name}`, async () => {
        const text = await opened(view, end.sent(), SPREAD, {})
        await endsRight(text, end)
      })
    }
  }

  for (const end of ENDS) {
    it(`holds the end as page images load, after a resize, a size step, and a switch from one page to two, ${end.name}`, async () => {
      figureImage.url = png(300, 400)
      onTestFinished(() => {
        figureImage.url = 'data:,'
      })
      const text = await opened(LANDSCAPE, end.sent(), SPREAD, {})
      const last = end.spreads.length - 1
      for (let i = 0; i < last; i++) await pressed('PageDown')
      await imagesDecoded(text)
      expectSpread(text, last, 'the last spread, its images loaded')
      await endsRight(text, end)
      await resized(PORTRAIT)
      await endsRight(text, end)
      await pressed('=')
      await endsRight(text, end)
      await switchedOffAndOn(text, async (spread) => {
        if (spread) await endsRight(text, end)
      })
    })
  }

  it('holds the end of a book of text after a resize, a size step, and a switch from one page to two', async () => {
    const text = await opened(LANDSCAPE, english(), SPREAD, {})
    await endsOnLastLine(text)
    await resized(PORTRAIT)
    await endsOnLastLine(text)
    await pressed('=')
    await endsOnLastLine(text)
    await switchedOffAndOn(text, async (spread) => {
      if (spread) await endsOnLastLine(text)
    })
  })
})

/**
 * A short paragraph, `WORDS` `opening` times, and two page images, then
 * numbered verse lines, so the first line opens the second spread's second
 * page: block 1, with a note.
 */
function verse(opening = 4): Book {
  const lines = [
    'Of Man’s first disobedience, and the fruit',
    'Of that forbidden tree whose mortal taste',
    'Brought death into the World, and all our woe,',
  ]
  return {
    title: 'Verse',
    hub: 'en',
    editions: {
      en: {
        label: 'English',
        language: 'en',
        blocks: [
          sentence(WORDS.repeat(opening)),
          ...lines.map((line, i) => ({ ...sentence(line), line: LINE + i })),
        ],
        figures: [2, 3].map((p) => ({
          before: 1,
          image: p,
          alt: `page ${p}`,
          page: true,
        })),
      },
    },
    alignments: [],
  }
}

/** The number the book prints beside block 1, a verse line, and on from it beside each line after. */
const LINE = 10

/** A note on block 1, which its block marks in the margin. */
const NOTE = {
  id: 'n',
  edition: 'en',
  slot: 1,
  body: 'a note',
  created: '2026-11-28T00:00:00Z',
  updated: '2026-11-28T00:00:00Z',
}

describe('a spread’s margins, spine and pictures', () => {
  const margins = [
    ...VIEWS.map((view) => ({
      name: view.name,
      view,
      typeset: {},
      opening: 4,
      dotOnly: false,
    })),
    // The dot alone: a two-digit number crosses the spine at this size
    // (O645). An opening this short keeps to the first page at this size.
    {
      name: `${LANDSCAPE.name}, at 40 px text`,
      view: LANDSCAPE,
      typeset: { textSize: 40 },
      opening: 1,
      dotOnly: true,
    },
  ]
  for (const { name, view, typeset, opening, dotOnly } of margins) {
    const kept = dotOnly
      ? 'a note’s mark'
      : 'a note’s mark and a verse line’s number'
    it(`keeps ${kept} beside the second page on its own side of the spine, ${name}`, async () => {
      const text = await opened(view, verse(opening), SPREAD, typeset, {
        notes: [NOTE],
      })
      await pressed('PageDown')
      const block = text.querySelector('[data-block="1"]') as HTMLElement
      const { second, spine } = pageBoxes(text)
      const box = block.getBoundingClientRect()
      expect(inside(box, second), `block 1 at ${at(box)}`).toBe(true)
      const mark = block.querySelector('.book-note-mark') as HTMLElement
      const dot = mark.getBoundingClientRect()
      expect(
        dot.left,
        `the mark at ${at(dot)}, the spine at ${spine}`,
      ).toBeGreaterThan(spine)
      expect(dot.right, 'the mark in the margin').toBeLessThan(second.left)
      // Out by the text's size and down by its own block's, from its block.
      const size = Number.parseFloat(getComputedStyle(text).fontSize)
      const own = Number.parseFloat(getComputedStyle(block).fontSize)
      expect(
        dot.left,
        `the mark at ${at(dot)}, block 1 at ${at(box)}, the text ${size}px`,
      ).toBeCloseTo(box.left - 0.9 * size, 0)
      expect(
        dot.top,
        `the mark at ${at(dot)}, block 1 at ${at(box)}`,
      ).toBeCloseTo(box.top + 0.55 * own, 0)
      if (dotOnly) return
      // The number's glyphs, `near` to `near + width` out from its block,
      // ending 0.8 of their own size out.
      const { near, width } = numberBox(block)
      expect(width, 'the number drawn').toBeGreaterThan(0)
      const digits = Number.parseFloat(
        getComputedStyle(block, '::before').fontSize,
      )
      expect(
        Math.abs(near - 0.8 * digits),
        `the number ${near} out, set at ${digits}px`,
      ).toBeLessThanOrEqual(0.75)
      const left = box.left - near - width
      const right = box.left - near
      expect(
        left,
        `the number at ${left}–${right}, the spine at ${spine}`,
      ).toBeGreaterThan(spine)
      expect(right, 'the number in the margin').toBeLessThan(second.left)
    })
  }

  for (const view of VIEWS) {
    it(`draws the spine across the gutter, on the dark ground and on paper, ${view.name}`, async () => {
      for (const ground of ['dark', 'paper']) {
        const text = await opened(view, english(), SPREAD, { page: ground })
        const style = getComputedStyle(text)
        expect(style.backgroundImage, ground).toContain('linear-gradient')
        expect(style.backgroundAttachment, ground).not.toContain('local')
        if (ground === 'paper') {
          expect(style.backgroundColor, 'the paper still drawn').not.toBe(
            'rgba(0, 0, 0, 0)',
          )
        }
        // Where the spine is drawn: a background's percentage position is a
        // share of the room its image leaves across the padding box.
        const room = text.clientWidth
        const across = (value: string, of: number) =>
          value.endsWith('%')
            ? (Number.parseFloat(value) / 100) * of
            : Number.parseFloat(value)
        const width = across(style.backgroundSize.split(' ')[0], room)
        const left =
          text.getBoundingClientRect().left +
          text.clientLeft +
          across(style.backgroundPositionX, room - width)
        const { first, second } = pageBoxes(text)
        expect(width, `${ground}: the spine as wide as the gutter`).toBeCloseTo(
          second.left - first.right,
          0,
        )
        expect(
          left,
          `${ground}: the spine from the first page’s edge, the spine at ${left}–${left + width}, the pages ${at(first)} and ${at(second)}`,
        ).toBeCloseTo(first.right, 0)
      }
    })

    for (const upscale of [false, true]) {
      it(`fits a wide picture within its page, not across the spine, upscale-to-fit ${upscale ? 'on' : 'off'}, ${view.name}`, async () => {
        figureImage.url = png(1600, 400)
        localStorage.setItem(
          'taiyaku.prefs.fit',
          JSON.stringify({ upscaleToFit: upscale }),
        )
        onTestFinished(() => {
          figureImage.url = 'data:,'
          localStorage.removeItem('taiyaku.prefs.fit')
        })
        const text = await opened(view, pageImages(3), SPREAD, {})
        await imagesDecoded(text)
        const image = text.querySelector(
          'img[alt="page 2"]',
        ) as HTMLImageElement
        expect(image.naturalWidth).toBe(1600)
        const { second } = pageBoxes(text)
        const box = image.getBoundingClientRect()
        expect(
          inside(box, second),
          `the picture at ${at(box)}, the second page ${at(second)}`,
        ).toBe(true)
      })
    }
  }
})

/**
 * Each page `pageImages` makes that the spread or the page showing holds,
 * by its name, with the number and the count the readout gives it.
 */
async function numbered(text: HTMLElement, shown: string[]) {
  const [read] = await pagesRead(text)
  const [, from, to, of] = read?.match(/(\d+)(?:–(\d+))? of (\d+)/) ?? []
  return shown
    .filter(Boolean)
    .map((name, i) => [name, Number(i === 0 ? from : to), Number(of)])
}

/**
 * Three chapters, 一 to 三, each a heading and a short paragraph, with a
 * page image before 二's heading and another before 三's: five pages, the
 * images the second and the fourth. By O558 an image before a heading is
 * that heading's chapter's.
 */
function chapters(): Book {
  return {
    title: '章',
    hub: 'ja',
    editions: {
      ja: {
        label: 'Japanese',
        language: 'ja',
        blocks: ['一', '二', '三'].flatMap((name) => [
          sentence(name, true),
          sentence('短い章です。'),
        ]),
        figures: [2, 4].map((p) => ({
          before: p,
          image: p,
          alt: `page ${p}`,
          page: true,
        })),
      },
    },
    alignments: [],
  }
}

/**
 * Two chapters, the first a paragraph that runs on onto the first spread's
 * second page, where the second chapter's heading follows it: with the
 * search docked beside it at 1180 by 820, in each engine.
 */
function secondPageChapter(): Book {
  return {
    title: 'Two chapters',
    hub: 'en',
    editions: {
      en: {
        label: 'English',
        language: 'en',
        blocks: [
          sentence('Chapter 1', true),
          sentence(WORDS.repeat(18)),
          sentence('Chapter 2: the albatross', true),
          ...Array.from({ length: 4 }, (_, i) =>
            sentence(`Block ${i + 3}. ${WORDS.repeat(8)}`),
          ),
        ],
      },
    },
    alignments: [],
  }
}

/**
 * English paragraphs from under a page long to several pages, so that a
 * spread's first page can lie inside one while its second page opens the
 * next.
 */
function longParagraphs(): Book {
  const blocks = Array.from({ length: 30 }, (_, i) =>
    sentence(`Block ${i}. ${WORDS.repeat(12 + ((i * 17) % 40))}`),
  )
  return {
    title: 'April at length',
    hub: 'en',
    editions: { en: { label: 'English', language: 'en', blocks } },
    alignments: [],
  }
}

/** The wheel turned a notch up over `text` with ctrl held, and what it set drawn. */
async function wheeled(text: HTMLElement) {
  await act(async () => {
    text.dispatchEvent(
      new WheelEvent('wheel', {
        deltaY: -100,
        ctrlKey: true,
        cancelable: true,
      }),
    )
  })
  await settled()
}

/** The search panel opened, and its box. */
async function searchBox(): Promise<HTMLInputElement> {
  await pressed('/')
  return document.querySelector(
    '[role="dialog"][aria-label="Search"] input[type="search"]',
  ) as HTMLInputElement
}

/** The search panel opened and `query` typed, then Enter pressed in its box, which goes to the first match. */
async function searchedFor(query: string) {
  await matchGoneTo(await searchBox(), query)
}

/**
 * `query` typed in the search's `box`, then, once the search has counted its
 * matches, Enter pressed there, which goes to the first match, and that match
 * drawn in the text.
 */
async function matchGoneTo(box: HTMLInputElement, query: string) {
  await typeInto(box, query)
  await settleUntil(
    'the matches counted',
    () => document.querySelector('.book-search-count') !== null,
    2000,
  )
  await act(async () => {
    box.dispatchEvent(
      new KeyboardEvent('keydown', {
        key: 'Enter',
        cancelable: true,
        bubbles: true,
      }),
    )
  })
  await settleUntil(
    'the match gone to',
    () => document.querySelector('.book-text .book-found') !== null,
    2000,
  )
  await settled()
}

describe('the readout and the place on a spread', () => {
  const READOUTS = [
    {
      name: 'four pages from a cover',
      sent: () => pageImages(4, { cover: true }),
      read: ['page 1 of 4', 'pages 2–3 of 4', 'page 4 of 4'],
    },
    {
      name: 'five pages',
      sent: () => pageImages(5),
      read: ['pages 1–2 of 5', 'pages 3–4 of 5', 'page 5 of 5'],
    },
  ]
  for (const view of VIEWS) {
    for (const { name, sent, read } of READOUTS) {
      it(`reads a spread as its real pages, and a spread with an empty page as its one page, ${name}, ${view.name}`, async () => {
        const text = await opened(view, sent(), SPREAD, {}, { fresh: true })
        const shown: string[] = []
        for (let spread = 0; spread < read.length; spread++) {
          shown.push((await pagesRead(text))[0])
          await pressed('PageDown')
        }
        expect(shown).toEqual(read)
      })
    }
  }

  it('gives a page the same number with one page and with two', async () => {
    const text = await opened(
      LANDSCAPE,
      pageImages(5, { cover: true }),
      SPREAD,
      {},
      { fresh: true },
    )
    const pages = [1, 2, 3, 4, 5].map((p) => [`page ${p}`, p, 5])
    const two = []
    for (let spread = 0; spread < 3; spread++) {
      two.push(...(await numbered(text, facing(text, 2))))
      await pressed('PageDown')
    }
    expect(two, 'two pages').toEqual(pages)
    await layoutClicked('Two pages')
    expect(text.matches('[data-spread]'), 'one page').toBe(false)
    for (let p = 0; p < pages.length; p++) await pressed('PageUp')
    const one = []
    for (let p = 0; p < pages.length; p++) {
      one.push(
        ...(await numbered(text, [on(text, 2, text.getBoundingClientRect())])),
      )
      await pressed('PageDown')
    }
    expect(one, 'one page').toEqual(pages)
  })

  it('reads the chapter in pages, the second page only where it is the chapter’s', async () => {
    const text = await opened(LANDSCAPE, chapters(), SPREAD, {})
    const image = text.querySelector('img[alt="page 2"]') as HTMLElement
    expect(
      inside(image.getBoundingClientRect(), pageBoxes(text).second),
      'chapter 二’s image on the first spread’s second page',
    ).toBe(true)
    const shown: string[][] = []
    for (let spread = 0; spread < 3; spread++) {
      shown.push(await pagesRead(text))
      await pressed('PageDown')
    }
    expect(shown).toEqual([
      ['pages 1–2 of 5', 'page 1 of 1'],
      ['pages 3–4 of 5', 'page 2 of 2'],
      ['page 5 of 5', 'page 2 of 2'],
    ])
  })

  it('reads a chapter that opens on the spread’s second page from that page, when a match there turns no page', async () => {
    const text = await opened(LANDSCAPE, secondPageChapter(), SPREAD, {})
    const box = await searchBox()
    expectSpread(text, 0, 'the first spread')
    const { second } = pageBoxes(text)
    const heading = text.querySelector('[data-block="2"]') as HTMLElement
    const runOn = [
      ...(text.querySelector('[data-block="1"]')?.getClientRects() ?? []),
    ]
    expect(
      inside(heading.getBoundingClientRect(), second),
      'chapter 2’s heading on the second page',
    ).toBe(true)
    expect(
      meets(runOn.at(-1) as DOMRect, second),
      'chapter 1 run on onto the second page',
    ).toBe(true)
    const [book, chapter] = await pagesRead(text)
    const of = Number(book.match(/of (\d+)/)?.[1])
    expect([book, chapter], 'chapter 1 on both pages').toEqual([
      `pages 1–2 of ${of}`,
      'pages 1–2 of 2',
    ])
    await matchGoneTo(box, 'albatross')
    expect(text.scrollLeft, 'no page turned').toBe(0)
    expect(await pagesRead(text), 'chapter 2 from the second page').toEqual([
      `pages 1–2 of ${of}`,
      `page 1 of ${of - 1}`,
    ])
  })

  for (const view of VIEWS) {
    it(`saves the block that opens on the spread’s first page, or the one carried onto it, never one opening on the second page, ${view.name}`, async () => {
      const text = await opened(view, longParagraphs(), SPREAD, {})
      // The line each block opens with: the first of its lines.
      const openers = new Set<string>()
      const blocks = new Set<string>()
      for (const id of everyLine(text)) {
        const block = id.split(':')[0]
        if (!blocks.has(block)) openers.add(id)
        blocks.add(block)
      }
      const wrong: string[] = []
      let firstOpens = 0
      let secondOnly = 0
      await everySpread(text, async (shown) => {
        const { first, second } = pageBoxes(text)
        const onFirst = shown.filter((line) => meets(line.rect, first))
        const opening = onFirst.find((line) => openers.has(line.id))
        if (opening) firstOpens++
        else if (
          shown.some((line) => meets(line.rect, second) && openers.has(line.id))
        ) {
          secondOnly++
        }
        const expected = Number((opening ?? onFirst[0])?.id.split(':')[0])
        const saved = resumeBlock(text)
        if (saved !== expected) {
          wrong.push(`scrolled ${text.scrollLeft}: ${saved}, not ${expected}`)
        }
        await pressed('PageDown')
      })
      expect(
        firstOpens,
        'a spread its first page opens a block on',
      ).toBeGreaterThan(0)
      expect(
        secondOnly,
        'a spread only its second page opens a block on',
      ).toBeGreaterThan(0)
      expect(wrong).toEqual([])
    })
  }

  it('lands on the spread holding the place as two pages is turned on, on the place as it is turned off, and on a spread’s first page as it is turned off after a turn', async () => {
    const text = await opened(PORTRAIT, english(), { paged: true }, {})
    focusFrame()
    for (let i = 0; i < 3; i++) await pressed('PageDown')
    expect(
      Math.abs(text.scrollLeft - 3 * text.clientWidth),
      'an odd page',
    ).toBeLessThan(1)
    const place = firstShown(text)
    // By a real click on the switch and by its key, each outside `act`, over
    // three rounds: the switch places the reader itself, and the key leaves it
    // to the text laid out again.
    const switches = [
      ['the switch', () => layoutClicked('Two pages')],
      ['F', () => forReal(() => userEvent.keyboard('F'))],
    ] as const
    for (let round = 1; round <= 3; round++) {
      for (const [by, switched] of switches) {
        const what = `by ${by}, round ${round}`
        await switched()
        expect(text.matches('[data-spread]'), `two pages ${what}`).toBe(true)
        expectSpread(
          text,
          Math.round(text.scrollLeft / text.clientWidth),
          `a whole spread ${what}`,
        )
        expect(showing(text, place), `the place, two pages ${what}`).toBe(true)
        await switched()
        expect(text.matches('[data-spread]'), `one page ${what}`).toBe(false)
        expect(showing(text, place), `the place, one page ${what}`).toBe(true)
      }
    }
    // A spread read on to: its place is its first page's first words.
    await layoutClicked('Two pages')
    await pressed('PageDown')
    const opening = firstShown(text)
    const box = boxAt(text, opening) as DOMRect
    expect(inside(box, pageBoxes(text).first), 'on the first page').toBe(true)
    await layoutClicked('Two pages')
    expect(showing(text, opening), 'the first page’s words, one page').toBe(
      true,
    )
  })

  it('keeps the place through a window resize, a size step by key, and a size step by ctrl and the wheel', async () => {
    const text = await opened(LANDSCAPE, english(), SPREAD, {})
    for (let i = 0; i < 3; i++) await pressed('PageDown')
    const place = firstShown(text)
    const second: string[] = []
    for (const [step, taken] of [
      ['a window resize', () => resized(PORTRAIT)],
      ['a size step by key', () => pressed('=')],
      ['a size step by ctrl and the wheel', () => wheeled(text)],
    ] as const) {
      await taken()
      expectSpread(text, Math.round(text.scrollLeft / text.clientWidth), step)
      expect(showing(text, place), step).toBe(true)
      const box = boxAt(text, place) as DOMRect
      if (meets(box, pageBoxes(text).second)) second.push(step)
    }
    // Kept on a second page at least once, where a place taken at the pitch
    // would turn to a spread that starts with that page.
    expect(second.length, 'the place on a second page').toBeGreaterThan(0)
  })

  for (const view of VIEWS) {
    it(`goes to a search match on the second page and stays on that spread, ${view.name}`, async () => {
      const text = await opened(view, verse(), SPREAD, {})
      await searchedFor('disobedience')
      const marks = [...text.querySelectorAll('.book-found')]
      expect(marks.map((mark) => mark.textContent)).toEqual(['disobedience'])
      expectSpread(text, 1, 'the second spread')
      const box = marks[0].getBoundingClientRect()
      expect(
        inside(box, pageBoxes(text).second),
        `the match at ${at(box)}, the second page ${at(pageBoxes(text).second)}`,
      ).toBe(true)
    })

    it(`follows the sentence read aloud onto the second page and stays on that spread, ${view.name}`, async () => {
      const spoken = speaksNothing()
      const text = await opened(view, verse(), SPREAD, {})
      await pressed('r')
      for (let i = 0; i < 4 && text.scrollLeft === 0; i++) {
        await act(async () =>
          spoken.at(-1)?.onend?.(new Event('end') as SpeechSynthesisEvent),
        )
        await act(async () =>
          spoken.at(-1)?.onstart?.(new Event('start') as SpeechSynthesisEvent),
        )
        await settled()
      }
      expect(spoken.at(-1)?.text).toBe(verse().editions.en.blocks[1].text)
      expectSpread(text, 1, 'the second spread')
      const block = text.querySelector('[data-block="1"]') as HTMLElement
      const box = block.getBoundingClientRect()
      expect(
        inside(box, pageBoxes(text).second),
        `block 1 at ${at(box)}, the second page ${at(pageBoxes(text).second)}`,
      ).toBe(true)
    })
  }

  it('holds the place on a spread past the first as the search docks beside it, and keeps every line whole', async () => {
    const text = await opened(DESKTOP, english(), SPREAD, {})
    for (let i = 0; i < 3; i++) await pressed('PageDown')
    const place = firstShown(text)
    const wide = text.clientWidth
    await pressed('/')
    expect(
      document.querySelector('[data-panel="search"]'),
      'the search docked',
    ).not.toBeNull()
    expect(text.clientWidth, 'both pages narrowed').toBeLessThan(wide)
    expectSpread(
      text,
      Math.round(text.scrollLeft / text.clientWidth),
      'a whole spread',
    )
    expect(showing(text, place), 'the place').toBe(true)
    expect(linesAstray(text), 'lines not inside a page').toEqual([])
  })
})

describe('the two-page test material', () => {
  it('draws the Botchan fixture vertical, its readings beside their bases, in this engine', async () => {
    const text = await opened(
      LANDSCAPE,
      botchan(),
      { paged: true },
      { writingDirection: 'vertical' },
    )
    expect(text.matches('[data-vertical]')).toBe(true)
    expect(getComputedStyle(text).writingMode).toBe('vertical-rl')
    expect(text.querySelector('rt'), 'a reading drawn').not.toBeNull()
    const shown = linesShown(text)
    expect(shown.length).toBeGreaterThan(0)
    const reading = shown.find((line) => line.reading)
    const base = shown.find((line) => !line.reading)
    expect(reading, 'a reading on the page').toBeDefined()
    expect(base, 'base text on the page').toBeDefined()
    // The book's first reading, over 親譲 on the first page: set on its
    // base's right, as vertical text sets a reading, and alongside it rather
    // than after it in the line. Its own box can meet the base's, whose width
    // is the font's and differs by engine, so it is held to the base's middle.
    const rt = text.querySelector('rt') as HTMLElement
    const over = document.createRange()
    over.setStartBefore(rt.parentElement?.firstChild as Node)
    over.setEndBefore(rt)
    expect(over.toString()).toBe('親譲')
    const [b, r] = [over.getBoundingClientRect(), rt.getBoundingClientRect()]
    expect(r.left, 'on its base’s right').toBeGreaterThan(b.left + b.width / 2)
    expect(r.top, 'alongside its base').toBeLessThan(b.bottom)
    expect(b.top, 'alongside its base').toBeLessThan(r.bottom)
  })
})

/**
 * The character of a block's own words, not a reading, inside `region` and
 * nearest its middle, that a press there reaches and a word can begin on:
 * the character and the middle of its box.
 */
function characterIn(text: HTMLElement, region: DOMRect) {
  const range = document.createRange()
  const [mx, my] = [
    region.left + region.width / 2,
    region.top + region.height / 2,
  ]
  let nearest: { character: string; x: number; y: number } | undefined
  const off = (x: number, y: number) => Math.hypot(x - mx, y - my)
  for (const words of text.querySelectorAll('[data-block] > [data-text]')) {
    const walker = document.createTreeWalker(words, NodeFilter.SHOW_TEXT)
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const own = node as Text
      if (own.parentElement?.closest('rt')) continue
      range.selectNodeContents(own)
      if (![...range.getClientRects()].some((rect) => meets(rect, region))) {
        continue
      }
      for (let i = 0; i < own.length; i++) {
        range.setStart(own, i)
        range.setEnd(own, i + 1)
        const box = range.getClientRects()[0]
        const character = own.data[i]
        if (
          !box ||
          !inside(box, region) ||
          !/^[\p{Alphabetic}\p{N}]/u.test(character)
        ) {
          continue
        }
        const x = box.left + box.width / 2
        const y = box.top + box.height / 2
        if (!text.contains(document.elementFromPoint(x, y))) continue
        if (!nearest || off(x, y) < off(nearest.x, nearest.y)) {
          nearest = { character, x, y }
        }
      }
    }
  }
  if (!nearest) throw new Error(`no character in ${at(region)}`)
  return nearest
}

/**
 * A tap on a word is read by the engine's own caret at the point, and
 * WebKit's is the iPad's. Made by events here, since a real touch needs the
 * CDP only Chromium has.
 */
describe('a tap on a word with the look-up mode on', () => {
  it('looks a word up from a tap in either outer third of a spread, turning no spread, in this engine', async () => {
    localStorage.setItem('taiyaku.prefs.lookup', JSON.stringify({ on: true }))
    onTestFinished(() => localStorage.removeItem('taiyaku.prefs.lookup'))
    const text = await opened(LANDSCAPE, botchan(), SPREAD, {})
    // A dictionary that takes each character asked from for a word of its
    // own, so a look-up is asked from the character tapped.
    const served = fetch
    vi.stubGlobal(
      'fetch',
      vi.fn((url: string, init?: RequestInit) =>
        url.startsWith('/api/dictionary/ja/at/')
          ? Promise.resolve(Response.json({ length: 1, entries: [] }))
          : served(url, init),
      ),
    )
    const asked = () =>
      vi
        .mocked(fetch)
        .mock.calls.map(([url]) => decodeURIComponent(String(url)))
        .filter((url) => url.startsWith('/api/dictionary/ja/at/'))
    // A spread on, so that a turn either way would move the text.
    await pressed('PageDown')
    const scrolledAtUp: number[] = []
    const heard = () => scrolledAtUp.push(Math.abs(text.scrollLeft))
    window.addEventListener('pointerup', heard)
    onTestFinished(() => window.removeEventListener('pointerup', heard))
    const area = (text.closest('.book-area') as Element).getBoundingClientRect()
    const third = area.width / 3
    for (const [side, left] of [
      ['left', area.left],
      ['right', area.right - third],
    ] as const) {
      const { first } = pageBoxes(text)
      const word = characterIn(
        text,
        new DOMRect(
          left,
          first.top + first.height / 4,
          third,
          first.height / 2,
        ),
      )
      const target = document.elementFromPoint(word.x, word.y) as Element
      const tap = {
        pointerType: 'touch',
        isPrimary: true,
        clientX: word.x,
        clientY: word.y,
        bubbles: true,
      }
      const before = asked().length
      const scrolled = Math.abs(text.scrollLeft)
      expect(scrolled, side).toBeGreaterThan(0)
      for (const type of ['pointerdown', 'pointerup']) {
        await act(async () => {
          target.dispatchEvent(new PointerEvent(type, tap))
        })
      }
      await settled()
      // THE STATE THIS TEST NAMES: looked up from the character tapped, and
      // no spread turned at the tap.
      expect(asked(), side).toHaveLength(before + 1)
      expect(asked()[before], side).toMatch(
        new RegExp(`^/api/dictionary/ja/at/${word.character}`),
      )
      expect(scrolledAtUp.at(-1), side).toBe(scrolled)
      await pressed('Escape')
      // Past the time the next tap would be this one's second.
      await act(() => new Promise((done) => setTimeout(done, 350)))
    }
  })
})

/**
 * Two editions of one paragraph of two sentences, on one page, so that a swap
 * scrolls nothing: with the look-up mode off, a scroll takes the bar away by
 * itself. With more `paragraphs` than one, each says the same.
 */
function twoSentences(paragraphs = 1): Book {
  const edition = (label: string, language: string, said: string[]) => {
    const [first, second] = said
    const text = first + second
    return {
      label,
      language,
      blocks: Array.from({ length: paragraphs }, () => ({
        text,
        heading: false,
        sentences: [
          [0, first.length],
          [first.length, text.length],
        ] as [number, number][],
      })),
    }
  }
  return {
    title: '猫',
    hub: 'ja',
    editions: {
      ja: edition('Japanese', 'ja', ['吾輩は猫である。', '名前はまだ無い。']),
      en: edition('English', 'en', ['I am a cat. ', 'No name yet.']),
    },
    alignments: [
      {
        to: 'en',
        links: Array.from({ length: paragraphs }, (_, i) => [
          i,
          i + 1,
          i,
          i + 1,
        ]),
        sentences: Array.from({ length: 2 * paragraphs }, (_, i) => [
          i,
          i + 1,
          i,
          i + 1,
        ]),
        pins: [],
      },
    ],
  }
}

/**
 * What a swap leaves of a selection, and what clearing one does to a box
 * being typed in, are each engine's own: WebKit stops typing in a focused
 * box when the page's selection is cleared.
 */
describe('a selection as the edition read changes', () => {
  const bar = () =>
    document.querySelector('[role="toolbar"][aria-label="Selection"]')

  /** A press on the text let go away from where it began, which reads the page's selection. */
  async function released(text: HTMLElement) {
    for (const [type, at] of [
      ['pointerdown', 0],
      ['pointerup', 200],
    ] as const) {
      await act(async () => {
        text.dispatchEvent(
          new PointerEvent(type, { clientX: at, clientY: at, bubbles: true }),
        )
      })
    }
    await settled()
  }

  /** `sent` read in Japanese, the bar up over a run across its first two sentences. */
  async function selecting(sent = twoSentences(), layout: object = SPREAD) {
    const text = await opened(LANDSCAPE, sent, layout, {})
    const words = text.querySelector('[data-block="0"] [data-text]') as Element
    const walker = document.createTreeWalker(words, NodeFilter.SHOW_TEXT)
    const nodes: Text[] = []
    while (walker.nextNode()) nodes.push(walker.currentNode as Text)
    const last = nodes[nodes.length - 1]
    window.getSelection()?.setBaseAndExtent(nodes[0], 3, last, 4)
    await released(text)
    // The fixture tells: a run of more than one text node, its bar up.
    expect(nodes.length).toBeGreaterThan(1)
    expect(window.getSelection()?.toString()).toBe('猫である。名前はま')
    expect(bar(), 'the bar').not.toBeNull()
    return text
  }

  it.each([false, true])(
    'goes from the page, its bar with it, at a swap at the start of a book, the look-up mode on: %s',
    async (on) => {
      localStorage.setItem('taiyaku.prefs.lookup', JSON.stringify({ on }))
      onTestFinished(() => localStorage.removeItem('taiyaku.prefs.lookup'))
      const text = await selecting()
      await pressed(' ')
      expect(text.textContent).toContain('I am a cat.')
      expect([text.scrollLeft, text.scrollTop], 'scrolled').toEqual([0, 0])
      expect(bar(), 'the bar').toBeNull()
      expect(window.getSelection()?.toString()).toBe('')
    },
  )

  it.each([false, true])(
    'goes from the page at a swap after a scroll has dropped its bar, the look-up mode on: %s',
    async (on) => {
      localStorage.setItem('taiyaku.prefs.lookup', JSON.stringify({ on }))
      onTestFinished(() => localStorage.removeItem('taiyaku.prefs.lookup'))
      const text = await selecting(twoSentences(60), { paged: false })
      text.scrollBy(0, 40)
      await settled()
      expect(text.scrollTop, 'scrolled').toBeGreaterThan(1)
      expect(bar(), 'the bar after the scroll').toBeNull()
      expect(window.getSelection()?.toString()).toBe('猫である。名前はま')
      await pressed(' ')
      expect(text.textContent).toContain('I am a cat.')
      expect(window.getSelection()?.toString()).toBe('')
      await released(text)
      expect(bar(), 'the bar after a press').toBeNull()
    },
  )

  it('goes when Enter in the search goes to the other edition, and leaves the box typing', async () => {
    const text = await selecting()
    const box = await searchBox()
    const all = document.querySelector('.book-search-all input') as Element
    await clickedForReal(all)
    await clickedForReal(box)
    await forReal(() => userEvent.keyboard('cat'))
    await settleUntil(
      'the match counted',
      () =>
        document.querySelector('.book-search-count')?.textContent === '1 match',
      2000,
    )
    expect(bar(), 'the bar as the search is typed').not.toBeNull()
    await forReal(() => userEvent.keyboard('{Enter}'))
    expect(text.textContent).toContain('I am a cat.')
    expect(bar(), 'the bar').toBeNull()
    await forReal(() => userEvent.keyboard('s'))
    expect(box.value).toBe('cats')
  })
})
