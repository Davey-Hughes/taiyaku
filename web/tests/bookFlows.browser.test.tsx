import lateFont from '@fontsource/zen-kaku-gothic-new/files/zen-kaku-gothic-new-latin-400-normal.woff2?url'
import { act } from 'react'
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { userEvent } from 'vitest/browser'
import { type Book, starts, through } from '../src/book'
import { type Anchor, topOf, wordNodes } from '../src/bookPages'
import '../src/index.css'
import {
  CLOSING,
  CLOSING_SIZE,
  COVER,
  chapters,
  headingsOf,
} from './support/chapters'
import { typeInto } from './support/input'
import { unmount } from './support/mount'
import {
  clickedForReal,
  DESKTOP,
  forReal,
  LANDSCAPE,
  opened,
  pagesRead,
  png,
  pressed,
  SPREAD,
  settled,
  type View,
} from './support/spreadReader'
import {
  at,
  inside,
  linesShown,
  meets,
  pageBoxes,
  rectPage,
} from './support/spreads'

/**
 * A paged book cut into flows a file to a flow, read in the reader as it is
 * drawn (`support/chapters.ts`): where each chapter, the cover and the
 * figures fall, and how the pages are numbered. Pages are counted off the
 * screen (`rectPage`), never from `bookPages.ts`.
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

/** A phone held upright. */
const PHONE: View = { name: '390 by 844', width: 390, height: 844 }
/** A desktop window whose two pages end a chapter where a peek takes it on to another page. */
const SHORT_DESKTOP: View = { name: '1440 by 832', width: 1440, height: 832 }
/** Paged, a page at a time. */
const ONE_PAGE = { paged: true, twoPages: false }
/** Paged, the editions compared. */
const COMPARED = { mode: 'compare', paged: true, twoPages: false }
/** Paged, a page at a time, each chapter running on from the last. */
const RUN_ON = { ...ONE_PAGE, chapterBreaks: false }

/** The text's flows. */
const flowsOf = (text: HTMLElement) =>
  text.querySelectorAll(':scope > .book-flow')

/** The text's items in reading order: every flow's children, or the text's own where it draws none. */
function itemsIn(text: HTMLElement): Element[] {
  const flows = [...text.querySelectorAll(':scope > .book-flow')]
  return flows.length > 0
    ? flows.flatMap((flow) => [...flow.children])
    : [...text.children]
}

/** The item of `text` naming block `n`: its paragraph, or compared its row. */
function item(text: HTMLElement, n: number): Element {
  const found = text.querySelector(`[data-block="${n}"]`)
  if (!found) throw new Error(`no item names block ${n}`)
  return found
}

/** The figure of `text` whose image is `alt`. */
function figure(text: HTMLElement, alt: string): Element {
  const image = [...text.querySelectorAll('[data-figure] img')].find(
    (img) => img.getAttribute('alt') === alt,
  )
  const found = image?.closest('[data-figure]')
  if (!found) throw new Error(`no figure shows ${alt}`)
  return found
}

/**
 * The line boxes of `item`'s words in order, compared those of its first
 * column's; a figure's own box.
 */
function linesOf(item: Element): DOMRect[] {
  const words = item.matches('[data-figure]')
    ? null
    : (item.querySelector('[data-text]') ?? item.querySelector('h2, p'))
  if (!words) return [item.getBoundingClientRect()]
  const range = document.createRange()
  range.selectNodeContents(words)
  return [...range.getClientRects()].filter(
    (rect) => rect.width > 0 && rect.height > 0,
  )
}

/**
 * The page `item`'s first line is on, how far below that page's first line's
 * place it starts, and the line's height. Measured from the start of the
 * margin its heading opens with: a heading that opens a file keeps it, as
 * the book's first heading does.
 */
function startOf(text: HTMLElement, item: Element) {
  const [first] = linesOf(item)
  const page = item.closest('.book-flow') ?? text
  const top =
    text.getBoundingClientRect().top +
    Number.parseFloat(getComputedStyle(page).paddingTop)
  const heading = item.matches('h2') ? item : item.querySelector('h2')
  const margin = heading
    ? Number.parseFloat(getComputedStyle(heading).marginTop)
    : 0
  return {
    page: rectPage(text, first),
    below: first.top - margin - top,
    line: first.height,
  }
}

/**
 * Each of `headings` starts its page, to within a line, and the item before
 * it ends on the page before, its messages led by `what`.
 */
function expectEachOpensAPage(
  text: HTMLElement,
  headings: number[],
  what = '',
) {
  const items = itemsIn(text)
  for (const n of headings) {
    const heading = item(text, n)
    const start = startOf(text, heading)
    expect(
      start.below,
      `${what}block ${n}'s heading below its page's start`,
    ).toBeLessThan(start.line)
    const before = items[items.indexOf(heading) - 1]
    const ends = linesOf(before).at(-1) as DOMRect
    expect(
      rectPage(text, ends),
      `${what}the item before block ${n}, its last line at ${at(ends)}`,
    ).toBe(start.page - 1)
  }
}

/** The box of `anchor`'s character, counted as the reader counts its block's. */
function charBox(text: HTMLElement, anchor: Anchor): DOMRect {
  const block = item(text, anchor.block)
  let left = anchor.at
  for (const node of wordNodes(block.querySelector('[data-text]') ?? block)) {
    if (left < node.length) {
      const range = document.createRange()
      range.setStart(node, left)
      range.setEnd(node, left + 1)
      return range.getBoundingClientRect()
    }
    left -= node.length
  }
  throw new Error(`no character ${anchor.at} in block ${anchor.block}`)
}

/** The settings' Chapters start on a new page switch. */
function chaptersBox(): HTMLInputElement {
  const box = [
    ...document.querySelectorAll<HTMLInputElement>(
      '.book-settings input[type="checkbox"]',
    ),
  ].find(
    (b) => b.closest('label')?.textContent === 'Chapters start on a new page',
  )
  if (!box) throw new Error('no Chapters start on a new page switch')
  return box
}

/** Chapters start on a new page clicked in the settings, the settings closed again. */
async function chaptersClicked() {
  await pressed('s')
  await clickedForReal(chaptersBox())
  await pressed('Escape')
}

/** Whether `item`'s first line starts its page, to within a line. */
function opensPage(text: HTMLElement, item: Element): boolean {
  const { below, line } = startOf(text, item)
  return below < line
}

/** Whether `rect` is on the screen `text` shows. */
const shown = (text: HTMLElement, rect: DOMRect) =>
  meets(rect, text.getBoundingClientRect())

/** Whether the page showing holds a line of words or a figure. */
function holdsAnything(text: HTMLElement): boolean {
  return (
    linesShown(text).length > 0 ||
    [...text.querySelectorAll('[data-figure]')].some((f) =>
      shown(text, f.getBoundingClientRect()),
    )
  )
}

/** The readout's page in the book and in the chapter, as numbers. */
async function readout(text: HTMLElement) {
  const [book, chapter] = await pagesRead(text)
  const count = (words?: string) => {
    const [, at, of] = words?.match(/(\d+) of (\d+)/) ?? []
    return { at: Number(at), of: Number(of) }
  }
  return { book: count(book), chapter: count(chapter) }
}

/** The mount `text` was drawn in. */
function hostOf(text: HTMLElement): HTMLElement {
  let host = text
  while (host.parentElement && host.parentElement !== document.body) {
    host = host.parentElement
  }
  return host
}

/** `key` pressed on the progress line, as the reader's keys reach it there. */
async function stepped(key: string) {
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

/** The blocks the reader's progress `PUT`s have saved, in order. */
const savedSlots = () =>
  vi
    .mocked(fetch)
    .mock.calls.filter(
      ([url, init]) =>
        url === '/api/works/w/progress' && init?.method === 'PUT',
    )
    .map(([, init]) => JSON.parse(String(init?.body)).slot as number)

describe('a paged book in chapter flows', () => {
  for (const view of [PHONE, LANDSCAPE]) {
    it(`each chapter opens a page, ${view.name}`, async () => {
      const later = headingsOf(chapters()).slice(1)
      // The fixture tells: read as one flow, two of the headings and more
      // start below their page's first line.
      const whole = await opened(
        view,
        chapters({ documents: false }),
        ONE_PAGE,
        {},
      )
      const below = later.filter((n) => !opensPage(whole, item(whole, n)))
      expect(
        below.length,
        `below a page's first line: ${below}`,
      ).toBeGreaterThan(1)
      unmount(hostOf(whole))

      const text = await opened(view, chapters(), ONE_PAGE, {})
      expectEachOpensAPage(text, later)
    })
  }

  it('turns forward and back across a chapter’s start', async () => {
    const book = chapters()
    const [, two, three] = headingsOf(book)
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: two })
    for (const n of [two, three]) {
      for (let i = 0; i < 40 && !shown(text, linesOf(item(text, n))[0]); i++) {
        await pressed('ArrowRight')
      }
      const items = itemsIn(text)
      const heading = item(text, n)
      const before = items[items.indexOf(heading) - 1]
      const ends = () => linesOf(before).at(-1) as DOMRect
      await pressed('ArrowLeft')
      expect(shown(text, ends()), `the end before block ${n}`).toBe(true)
      const from = (await readout(text)).book.at
      await pressed('ArrowRight')
      expect(shown(text, linesOf(heading)[0]), `block ${n}'s heading`).toBe(
        true,
      )
      expect(opensPage(text, heading), `block ${n}'s heading at the top`).toBe(
        true,
      )
      expect((await readout(text)).book.at, 'a turn on').toBe(from + 1)
      await pressed('ArrowLeft')
      expect(shown(text, ends()), `the end before block ${n}, again`).toBe(true)
      expect((await readout(text)).book.at, 'a turn back').toBe(from)
      await pressed('ArrowRight')
    }
  })

  it('a chapter’s closing figure stays in its chapter', async () => {
    const book = chapters()
    const [, two] = headingsOf(book)
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: two })
    const closing = figure(text, 'Chapter one’s closing figure')
    const last = item(text, two - 1)
    const page = rectPage(text, closing.getBoundingClientRect())
    // The fixture tells: the figure starts a page clear of chapter one's
    // last line.
    expect(page).toBeGreaterThan(
      rectPage(text, linesOf(last).at(-1) as DOMRect),
    )
    expect(closing.closest('.book-flow'), 'its flow').toBe(
      last.closest('.book-flow'),
    )
    expect(page, 'its page').toBeLessThan(startOf(text, item(text, two)).page)
    expect(
      shown(text, linesOf(item(text, two))[0]),
      'chapter two’s heading shown',
    ).toBe(true)
    const heading = await readout(text)
    expect(heading.chapter.at, 'chapter two’s heading').toBe(1)
    await pressed('ArrowLeft')
    expect(shown(text, closing.getBoundingClientRect()), 'the figure').toBe(
      true,
    )
    const { chapter } = await readout(text)
    expect(chapter.at, 'the figure, chapter one’s last page').toBe(chapter.of)
  })

  it('a cover in its own file counts toward chapter one', async () => {
    const book = chapters()
    const text = await opened(PHONE, book, ONE_PAGE, {}, { fresh: true })
    const cover = figure(text, 'The cover')
    // The fixture tells: the cover is a flow of its own.
    expect([...(cover.parentElement?.children ?? [])]).toEqual([cover])
    expect(cover.parentElement?.matches('.book-flow')).toBe(true)
    expect(shown(text, cover.getBoundingClientRect()), 'the cover').toBe(true)
    const onCover = await readout(text)
    expect(onCover.chapter.at, 'the cover').toBe(1)
    await pressed('ArrowRight')
    expect(
      shown(text, linesOf(item(text, 0))[0]),
      'chapter one’s heading shown',
    ).toBe(true)
    expect(opensPage(text, item(text, 0)), 'chapter one’s heading').toBe(true)
    const onHeading = await readout(text)
    expect(onHeading.chapter, 'chapter one’s heading').toEqual({
      at: 2,
      of: onCover.chapter.of,
    })
  })

  it('a fresh open lands on the cover, alone on its page, one page', async () => {
    const text = await opened(PHONE, chapters(), ONE_PAGE, {}, { fresh: true })
    const cover = figure(text, 'The cover').getBoundingClientRect()
    expect(text.scrollLeft).toBe(0)
    expect(shown(text, cover), `the cover at ${at(cover)}`).toBe(true)
    expect(
      linesShown(text).map((line) => line.id),
      'lines beside it',
    ).toEqual([])
  })

  it('a fresh open lands on the cover, alone on its page, two pages', async () => {
    const text = await opened(
      LANDSCAPE,
      chapters(),
      SPREAD,
      {},
      { fresh: true },
    )
    const cover = figure(text, 'The cover').getBoundingClientRect()
    const { first, second } = pageBoxes(text)
    expect(text.scrollLeft).toBe(0)
    expect(
      inside(cover, second),
      `the cover at ${at(cover)}, the right page ${at(second)}`,
    ).toBe(true)
    expect(
      linesShown(text).map((line) => line.id),
      'lines beside it',
    ).toEqual([])
    const left = itemsIn(text).filter((i) =>
      meets(i.getBoundingClientRect(), first),
    )
    expect(left, 'the left page').toEqual([])
  })

  it('every page from the first to the last is numbered once', async () => {
    const text = await opened(PHONE, chapters(), ONE_PAGE, {}, { fresh: true })
    const { of } = (await readout(text)).book
    const read: number[] = []
    const blank: number[] = []
    for (let page = 1; page <= of; page++) {
      read.push((await readout(text)).book.at)
      if (!holdsAnything(text)) blank.push(page)
      if (page < of) await pressed('ArrowRight')
    }
    expect(read).toEqual(Array.from({ length: of }, (_, i) => i + 1))
    expect(blank, 'pages showing nothing').toEqual([])
  })

  it('a compared flow starts at a chapter’s row', async () => {
    const [, , three] = headingsOf(chapters())
    // Chapter three's second paragraph, which runs on over pages.
    const long = three + 2
    // The fixture tells: read as one flow, chapter three's row starts below
    // its page's first line.
    const whole = await opened(
      LANDSCAPE,
      chapters({ compared: true, documents: false }),
      COMPARED,
      {},
    )
    expect(opensPage(whole, item(whole, three)), 'as one flow').toBe(false)
    unmount(hostOf(whole))

    const text = await opened(
      LANDSCAPE,
      chapters({ compared: true }),
      COMPARED,
      {},
      { slot: three },
    )
    const row = item(text, three)
    expect(opensPage(text, row), 'chapter three’s row').toBe(true)
    // On a later page of the long row: a step forward that lands in it stays
    // there rather than going back to its start, and the steps after it go on.
    await pressed('ArrowRight')
    const lines = linesOf(item(text, long))
    // The fixture tells: the long row starts on an earlier page and runs on
    // over this one.
    expect(shown(text, lines[0]), 'its first line').toBe(false)
    expect(
      lines.some((line) => shown(text, line)),
      'its lines',
    ).toBe(true)
    const from = (await readout(text)).book.at
    await stepped('ArrowRight')
    expect(
      (await readout(text)).book.at,
      'a step forward',
    ).toBeGreaterThanOrEqual(from)
    for (let i = 0; i < 5 && (await readout(text)).book.at === from; i++) {
      await stepped('PageDown')
    }
    expect((await readout(text)).book.at, 'the steps after').toBeGreaterThan(
      from,
    )
  })

  it('a book sent without document starts reads as one flow', async () => {
    const book: Book = chapters({ documents: false })
    const text = await opened(PHONE, book, ONE_PAGE, {}, { fresh: true })
    const flows = text.querySelectorAll(':scope > .book-flow')
    expect(flows).toHaveLength(1)
    const { blocks, figures } = book.editions[book.hub]
    expect(flows[0].querySelectorAll(':scope > [data-block]')).toHaveLength(
      blocks.length,
    )
    expect(flows[0].querySelectorAll(':scope > [data-figure]')).toHaveLength(
      figures?.length ?? 0,
    )
    expect(
      shown(text, figure(text, 'The cover').getBoundingClientRect()),
      'the cover',
    ).toBe(true)
    expect((await readout(text)).book.at).toBe(1)
  })

  it('reopens at a saved place in a later chapter', async () => {
    const book = chapters()
    const [, , , four, five] = headingsOf(book)
    // Chapter four's second paragraph.
    const saved = four + 2
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: saved })
    const [first] = linesOf(item(text, saved))
    expect(
      shown(text, first),
      `block ${saved}'s first line at ${at(first)}`,
    ).toBe(true)
    expect((await readout(text)).book.at, 'the readout').toBe(
      rectPage(text, first) + 1,
    )
    await pressed('ArrowRight')
    // The reader's wait before saving.
    await act(() => new Promise((done) => setTimeout(done, 1200)))
    const slot = savedSlots().at(-1)
    expect(
      slot,
      'saved after a turn, not before chapter four',
    ).toBeGreaterThanOrEqual(four)
    expect(slot, 'saved after a turn, before chapter five').toBeLessThan(five)
  })

  it('the progress line lands in a later chapter', async () => {
    const book = chapters()
    const [, , , four] = headingsOf(book)
    // Chapter four's second paragraph, pressed halfway along its stretch of
    // the line, so a pixel either way still lands in it.
    const target = four + 2
    const chars = starts(book.editions[book.hub].blocks)
    const fraction = (through(chars, target) + through(chars, target + 1)) / 2
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: 1 })
    // The readout shows the bars, and the line with them.
    await readout(text)
    const line = document.querySelector('.book-scrubber .reader-progress')
    if (!line) throw new Error('no progress line')
    const box = line.getBoundingClientRect()
    await forReal(() =>
      userEvent.click(line, {
        position: { x: fraction * box.width, y: box.height / 2 },
      }),
    )
    const [first] = linesOf(item(text, target))
    expect(
      shown(text, first),
      `block ${target}'s first line at ${at(first)}`,
    ).toBe(true)
    expect((await readout(text)).book.at, 'the readout').toBe(
      rectPage(text, first) + 1,
    )
  })

  it('a Contents entry lands on its chapter’s first page', async () => {
    const book = chapters()
    const [, , , four] = headingsOf(book)
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: 1 })
    await pressed('t')
    const entry = [
      ...document.querySelectorAll<HTMLButtonElement>(
        '[role="dialog"][aria-label="Contents"] ol button',
      ),
    ].find((button) => button.textContent === 'Chapter 4')
    if (!entry) throw new Error('no Contents entry for chapter four')
    await act(async () => {
      entry.click()
    })
    await settled()
    await pressed('Escape')
    const heading = item(text, four)
    expect(shown(text, linesOf(heading)[0]), 'chapter four’s heading').toBe(
      true,
    )
    expect(opensPage(text, heading), 'chapter four’s heading at the top').toBe(
      true,
    )
  })

  it('a Search match in a later chapter turns to its page', async () => {
    const book = chapters()
    const [, , , , five] = headingsOf(book)
    // Chapter four's last paragraph, which alone the query's number and
    // first words match.
    const target = five - 1
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: 1 })
    await pressed('/')
    const box = document.querySelector<HTMLInputElement>(
      '[role="dialog"][aria-label="Search"] input[type="search"]',
    )
    if (!box) throw new Error('no search box')
    await typeInto(box, `${target}. I gave`)
    await act(() => new Promise((done) => setTimeout(done, 200)))
    await settled()
    await act(async () => {
      box.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'Enter',
          cancelable: true,
          bubbles: true,
        }),
      )
    })
    await settled()
    const marks = [...text.querySelectorAll('.book-found')]
    // The fixture tells: the one match is in that paragraph.
    expect(
      marks.map((mark) =>
        mark.closest('[data-block]')?.getAttribute('data-block'),
      ),
    ).toEqual([String(target)])
    const match = marks[0].getBoundingClientRect()
    expect(
      inside(match, text.getBoundingClientRect()),
      `the match at ${at(match)}`,
    ).toBe(true)
  })

  it('an image loading in a later chapter keeps every chapter on its own pages', async () => {
    const book = chapters()
    const headings = headingsOf(book)
    const [, , , , five] = headings
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: 1 })
    const image = figure(text, 'A figure sent with no size').querySelector(
      'img',
    )
    if (!image) throw new Error('no image in the figure sent with no size')
    const lastOfFour = () =>
      rectPage(text, linesOf(item(text, five - 1)).at(-1) as DOMRect)
    const before = lastOfFour()
    const reading = linesShown(text).map((line) => line.id)
    // The fixture tells: chapter one's page is showing.
    expect(reading.length, 'lines on chapter one’s page').toBeGreaterThan(0)
    await act(async () => {
      image.src = png(CLOSING_SIZE.width, CLOSING_SIZE.height)
      await image.decode()
    })
    await settled()
    // The fixture tells: the image takes room enough to carry chapter four's
    // last line on to a later page.
    expect(lastOfFour(), 'chapter four’s last line').toBeGreaterThan(before)
    expectEachOpensAPage(text, headings.slice(1))
    expect(
      linesShown(text).map((line) => line.id),
      'chapter one’s page',
    ).toEqual(reading)
  })

  it('an image loading in the chapter before the one read keeps the reader on their page', async () => {
    const book = chapters()
    const headings = headingsOf(book)
    const [, , , , five] = headings
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: five + 1 })
    const image = figure(text, 'A figure sent with no size').querySelector(
      'img',
    )
    if (!image) throw new Error('no image in the figure sent with no size')
    const firstOfFive = () => linesOf(item(text, five + 1))[0]
    const before = rectPage(text, firstOfFive())
    const reading = linesShown(text).map((line) => line.id)
    // The fixture tells: chapter five's first paragraph is on the page showing.
    expect(
      shown(text, firstOfFive()),
      'chapter five’s first paragraph shown',
    ).toBe(true)
    await act(async () => {
      image.src = png(CLOSING_SIZE.width, CLOSING_SIZE.height)
      await image.decode()
    })
    await settled()
    // The fixture tells: the image, in chapter four, carries chapter five on
    // to a later page.
    expect(
      rectPage(text, firstOfFive()),
      'chapter five’s first paragraph',
    ).toBeGreaterThan(before)
    expectEachOpensAPage(text, headings.slice(1))
    expect(
      linesShown(text).map((line) => line.id),
      'chapter five’s page',
    ).toEqual(reading)
  })

  it('a font that comes once the book is laid out keeps every chapter on its own pages', async () => {
    const book = chapters()
    const headings = headingsOf(book)
    const { blocks } = book.editions[book.hub]
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: 1 })
    const ends = () =>
      rectPage(text, linesOf(item(text, blocks.length - 1)).at(-1) as DOMRect)
    const before = ends()
    // Until the font comes the text is set in the family after it, as it was.
    const family = getComputedStyle(item(text, 1)).fontFamily
    const late = document.createElement('style')
    late.textContent = `@font-face { font-family: "late"; src: url("${lateFont}"); size-adjust: 150%; }
.book-text * { font-family: "late", ${family} !important; }`
    document.head.append(late)
    try {
      await act(async () => {
        await document.fonts.load('16px "late"')
      })
      await settled()
      // The fixture tells: the font sets the book on more pages.
      expect(ends(), 'the book’s last line').toBeGreaterThan(before)
      expectEachOpensAPage(text, headings.slice(1))
    } finally {
      late.remove()
    }
  })

  it('a peek opened in a chapter keeps the next on its own pages', async () => {
    const book = chapters({ compared: true })
    const headings = headingsOf(book)
    const [, , three, four] = headings
    // Chapter three's second paragraph, which runs on over more than a page.
    const long = three + 2
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: long })
    await pressed('ArrowRight')
    const lastOfThree = () =>
      rectPage(text, linesOf(item(text, four - 1)).at(-1) as DOMRect)
    const before = lastOfThree()
    await pressed('p')
    // The fixture tells: the peek is drawn, and it carries chapter three's
    // last line on to a later page.
    expect(text.querySelectorAll('.book-peek'), 'a peek drawn').toHaveLength(1)
    expect(lastOfThree(), 'chapter three’s last line').toBeGreaterThan(before)
    expectEachOpensAPage(text, headings.slice(1))
  })

  it('a peek shut once the reader has turned on past its chapter keeps their page', async () => {
    const book = chapters({ compared: true })
    const [, , three, four] = headingsOf(book)
    const long = three + 2
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: long })
    await pressed('ArrowRight')
    const heading = () => linesOf(item(text, four))[0]
    const before = rectPage(text, heading())
    await pressed('p')
    for (let i = 0; i < 20 && !shown(text, heading()); i++) {
      await pressed('ArrowRight')
    }
    // The fixture tells: the peek, still open, carried chapter four on to a
    // later page, and chapter four's first page is showing.
    expect(text.querySelectorAll('.book-peek'), 'the peek open').toHaveLength(1)
    expect(rectPage(text, heading()), 'chapter four’s heading').toBeGreaterThan(
      before,
    )
    expect(shown(text, heading()), 'chapter four’s heading shown').toBe(true)
    const reading = linesShown(text).map((line) => line.id)
    await pressed('Escape')
    expect(text.querySelectorAll('.book-peek'), 'the peek shut').toHaveLength(0)
    expect(
      linesShown(text).map((line) => line.id),
      'chapter four’s first page',
    ).toEqual(reading)
  })

  // On two pages a placing can leave its block, a heading opening the right
  // page, beside the end of the chapter before: a peek there lengthens that
  // chapter's flow, which takes the heading on a page but not the page read.
  it.each([
    ['words', 27, 5, 'slot'],
    ['words', 27, 5, 'Contents'],
    ['a figure', 32, 2, 'slot'],
  ] as const)(
    'a peek on a spread’s left page of %s keeps the spread, at %ipx, chapter %i placed by its %s',
    async (left, textSize, chapter, by) => {
      const book = chapters({ compared: true })
      const x = headingsOf(book)[chapter - 1]
      const text = await opened(
        SHORT_DESKTOP,
        book,
        SPREAD,
        { textSize },
        { slot: by === 'slot' ? x : 1 },
      )
      if (by === 'Contents') {
        await pressed('t')
        const entry = [
          ...document.querySelectorAll<HTMLButtonElement>(
            '[role="dialog"][aria-label="Contents"] ol button',
          ),
        ].find((button) => button.textContent === `Chapter ${chapter}`)
        if (!entry) throw new Error(`no Contents entry for chapter ${chapter}`)
        await act(async () => {
          entry.click()
        })
        await settled()
        await pressed('Escape')
      }
      const heading = linesOf(item(text, x))[0]
      const before = item(text, x - 1).closest('.book-flow') as HTMLElement
      const pages = Number(before.dataset.pages)
      const { first: leftPage, second } = pageBoxes(text)
      const first = linesShown(text)[0]
      // The fixture tells: the heading opens the spread's right page, and the
      // left page shows the chapter before's words, or its closing figure.
      expect(shown(text, heading), 'the heading shown').toBe(true)
      expect(meets(heading, second), 'the heading on the right page').toBe(true)
      if (left === 'words') {
        expect(meets(first.rect, leftPage), 'a line on the left page').toBe(
          true,
        )
      } else {
        expect(
          [...text.querySelectorAll('[data-figure]')].some((figure) =>
            meets(figure.getBoundingClientRect(), leftPage),
          ),
          'a figure on the left page',
        ).toBe(true)
      }
      const scroll = text.scrollLeft
      const read = topOf(text)
      const wide = text.clientWidth
      await pressed('p')
      const peek = text.querySelector('.book-peek')
      if (!peek) throw new Error('no peek drawn')
      // The fixture tells: the peek takes the chapter before on to another page.
      expect(Number(before.dataset.pages), 'the chapter before’s pages').toBe(
        pages + 1,
      )
      expect(text.scrollLeft, 'the spread').toBe(scroll)
      if (left === 'words') {
        expect(linesShown(text)[0]?.id, 'the first line shown').toBe(first.id)
      }
      expect(
        shown(text, peek.getBoundingClientRect()),
        'the peek in sight',
      ).toBe(true)
      if (left === 'words') {
        // Laid out again beside a search panel set in, the text goes back to
        // the words read, not to the heading the placing named.
        await pressed('/')
        expect(text.clientWidth, 'set in').toBeLessThan(wide)
        const char = charBox(text, read)
        expect(shown(text, char), `the character read, at ${at(char)}`).toBe(
          true,
        )
      }
    },
  )

  it('a search panel set in beside the text keeps the chapters on their pages', async () => {
    const book = chapters()
    const headings = headingsOf(book)
    const [, , three] = headings
    // Two pages: one page at this width is set narrower than the room the
    // panel leaves, so the panel would set nothing in.
    const text = await opened(DESKTOP, book, SPREAD, {}, { slot: three })
    const heading = item(text, three)
    const held = (what: string) => {
      expectEachOpensAPage(text, headings.slice(1), `${what}: `)
      expect(
        shown(text, linesOf(heading)[0]),
        `${what}: chapter three’s heading`,
      ).toBe(true)
    }
    held('opened')
    const wide = text.clientWidth
    await pressed('/')
    // The fixture tells: the panel docks beside the text and sets it in, so
    // its lines run shorter.
    expect(text.closest('.book-reader')?.getAttribute('data-panel')).toBe(
      'search',
    )
    expect(text.clientWidth, 'set in').toBeLessThan(wide)
    held('set in')
    await pressed('Escape')
    expect(text.clientWidth, 'closed').toBe(wide)
    held('closed')
  })

  it('turning chapters off and on lands on the same block', async () => {
    // No figure: one drawn again in a new flow puts the reader back as its
    // image loads, which would hide whether the setting's change keeps the
    // place.
    const whole = chapters()
    const { figures: _, ...read } = whole.editions[whole.hub]
    const book: Book = { ...whole, editions: { [whole.hub]: read } }
    const [, , three] = headingsOf(book)
    // Chapter three's second paragraph, which runs on over more than a page.
    const long = three + 2
    const text = await opened(PHONE, book, ONE_PAGE, {}, { slot: long })
    await pressed('ArrowRight')
    const on = flowsOf(text).length
    const kept = topOf(text)
    // The fixture tells: the page starts inside that paragraph.
    expect(kept.block, 'the block at the top').toBe(long)
    expect(kept.at, 'into it').toBeGreaterThan(0)
    for (const what of ['off', 'on']) {
      await chaptersClicked()
      const char = charBox(text, kept)
      expect(shown(text, char), `${what}: the character at ${at(char)}`).toBe(
        true,
      )
      if (what === 'off') {
        expect(flowsOf(text).length, 'fewer flows off').toBeLessThan(on)
      } else expect(flowsOf(text).length, 'the flows on again').toBe(on)
    }
  })

  it('with chapters off a chapter runs on in its page', async () => {
    const book = chapters()
    const text = await opened(PHONE, book, RUN_ON, {})
    expect(flowsOf(text), 'one flow').toHaveLength(1)
    const below = headingsOf(book)
      .slice(1)
      .filter((n) => !opensPage(text, item(text, n)))
    expect(below.length, `below a page's first line: ${below}`).toBeGreaterThan(
      0,
    )
  })

  it('a stored slice without the key starts chapters on a page', async () => {
    const book = chapters()
    // Every key a build before the setting saved, and not it.
    const saved = {
      mode: 'scroll',
      paged: true,
      twoPages: false,
      hideTranslation: false,
    }
    const text = await opened(PHONE, book, saved, {})
    expect(flowsOf(text), 'a flow a file').toHaveLength(
      book.editions[book.hub].document_starts?.length ?? 0,
    )
    expectEachOpensAPage(text, headingsOf(book).slice(1))
    await pressed('s')
    expect(chaptersBox().checked, 'the setting shown on').toBe(true)
    await pressed('Escape')
  })
})
