import { afterAll, describe, expect, it, onTestFinished, vi } from 'vitest'
import type { Block, Book } from '../src/book'
import { canSpreadVertically, resumeBlock } from '../src/bookPages'
import '../src/index.css'
import { botchan, pageImages } from './support/botchan'
import {
  DESKTOP,
  ENDS,
  endsRight,
  expectSpread,
  focusFrame,
  imagesDecoded,
  LANDSCAPE,
  layoutClicked,
  opened,
  PORTRAIT,
  pagesRead,
  png,
  pressed,
  resized,
  resizedForReal,
  SPREAD,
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
  type Line,
  linesShown,
  meets,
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
// Firefox has neither engine setting a vertical spread is laid out by, so
// there the spreads' tests are skipped and the last test sees the real
// fallback; each engine is asked, as the reader asks it, never named.

// After every mount is torn down, since a reader saves its place as it goes,
// to the stubbed server rather than the real one.
afterAll(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
  localStorage.removeItem('taiyaku.prefs.book-text')
  vi.unstubAllGlobals()
})

/** A Japanese edition set vertically, as it is printed. */
const VERTICAL = { writingDirection: 'vertical' }

/**
 * *Botchan*'s words twice over, without its headings or readings, cut into
 * paragraphs from under a page long to several pages, so that a spread's
 * right page can lie inside one while its left page opens the next.
 */
function longParagraphs(): Book {
  const book = botchan()
  const { ja } = book.editions
  const words = ja.blocks
    .filter((block) => !block.heading)
    .map((block) => block.text)
    .join('')
    .repeat(2)
  const blocks: Block[] = []
  for (let at = 0, i = 0; at < words.length; i++) {
    const text = words.slice(at, at + 150 * (2 + ((i * 5) % 13)))
    blocks.push({ text, heading: false, sentences: [[0, text.length]] })
    at += text.length
  }
  return { ...book, editions: { ja: { ...ja, blocks } } }
}

/** A short Japanese paragraph, then a picture far wider than a page, in the text rather than a page of its own. */
function widePicture(): Book {
  const book = pageImages(1, { language: 'ja' })
  const { ja } = book.editions
  return {
    ...book,
    editions: {
      ja: { ...ja, figures: [{ before: 1, image: 1, alt: 'wide' }] },
    },
  }
}

/**
 * The lines of `shown`, a spread's, that lie astray, written out: outside
 * both its pages, each reached to the text's top and bottom edges, where it
 * clips, and on its right, where the page starts, to the text's right edge or
 * the spine: a column breaks between lines, so only a page's left edge, where
 * it ends, cuts one, and a heading's letters stand past its line box into the
 * room before a page it opens. A reading, set on its line's right, may stand
 * into the padding or the gutter, so only outside the text's box or across
 * the spine is it astray.
 */
function linesAstray(text: HTMLElement, shown = linesShown(text)): string[] {
  const box = text.getBoundingClientRect()
  const { first, second, spine } = pageBoxes(text)
  const reach = (left: number, right: number) =>
    new DOMRect(left, box.top, right - left, box.height)
  const pages = [reach(first.left, box.right), reach(second.left, spine)]
  const hair = 0.5 + snap(text)
  return shown
    .filter((line) =>
      line.reading
        ? !inside(line.rect, box, hair) ||
          (line.rect.left < spine - hair && line.rect.right > spine + hair)
        : !pages.some((page) => inside(line.rect, page, hair)),
    )
    .map(
      (line) =>
        `${line.reading ? 'reading' : 'line'} ${line.id} at ${at(line.rect)}, pages ${at(pages[0])} and ${at(pages[1])}, spine ${spine.toFixed(1)}, scrolled ${text.scrollLeft}`,
    )
}

/**
 * The lines of the book's words in `shown`, a spread's, that are read before
 * a line on the right page, though they are on the left: the right page is
 * read first, so every line on it comes before every line on the left one.
 */
function readOutOfOrder(
  text: HTMLElement,
  shown: Line[],
  order: string[],
): string[] {
  const { first, second } = pageBoxes(text)
  const words = shown.filter((line) => !line.reading)
  const right = words.filter((line) => meets(line.rect, first))
  const left = words.filter((line) => meets(line.rect, second))
  const lastRight = Math.max(...right.map((line) => order.indexOf(line.id)))
  return left
    .filter((line) => order.indexOf(line.id) < lastRight)
    .map((line) => `${line.id}, scrolled ${text.scrollLeft}`)
}

describe.runIf(canSpreadVertically())('vertical spreads', () => {
  const sizes = [
    ...VIEWS.map((view) => ({
      name: view.name,
      view,
      typeset: VERTICAL,
      short: false,
    })),
    {
      name: `${LANDSCAPE.name}, at 40 px text, where the side padding is 1em`,
      view: LANDSCAPE,
      typeset: { ...VERTICAL, textSize: 40 },
      short: true,
    },
  ]
  for (const { name, view, typeset, short } of sizes) {
    it(`lays every line of every spread inside one of its pages, the right page first, its readings within the box and short of the spine, and each line on one spread only, ${name}`, async () => {
      const text = await opened(view, botchan({ short }), SPREAD, typeset)
      expect(text.matches('[data-spread][data-vertical]')).toBe(true)
      // A page's padding is its flow's, and so is the engine's setting its
      // columns run on by.
      const flow = text.querySelector<HTMLElement>(':scope > .book-flow')
      if (!flow) throw new Error('no flow in the text')
      const style = getComputedStyle(flow)
      if ('textSize' in typeset) {
        // At the default size the padding is `--space-6`, and a gutter that
        // forgot the `1em` would still match it.
        expect(
          Number.parseFloat(style.paddingRight),
          'the side padding 1em',
        ).toBe(Number.parseFloat(style.fontSize))
      }
      // The engine's own setting, asked of the engine as the stylesheet's
      // `@supports` asks it: WebKit's column axis before Chromium's wrap.
      if (CSS.supports('-webkit-column-axis', 'horizontal')) {
        expect(
          style.getPropertyValue('-webkit-column-axis'),
          'WebKit’s column axis',
        ).toBe('horizontal')
      } else {
        expect(
          style.getPropertyValue('column-wrap'),
          'Chromium’s column wrap',
        ).toBe('wrap')
      }
      const all = everyLine(text)
      const astray: string[] = []
      const disordered: string[] = []
      const spreads = await everySpread(text, async (shown) => {
        astray.push(...linesAstray(text, shown))
        disordered.push(...readOutOfOrder(text, shown, all))
        await pressed('PageDown')
      })
      expect(spreads.length, 'more than one spread').toBeGreaterThan(1)
      expect(astray, 'lines and readings astray').toEqual([])
      expect(disordered, 'lines on the left page read first').toEqual([])
      expect(
        linesShown(text).length,
        'lines on the last spread',
      ).toBeGreaterThan(0)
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
    it(`turns two pages leftward: ← and PageDown on, → and PageUp back, ${view.name}`, async () => {
      const text = await opened(
        view,
        pageImages(8, { language: 'ja' }),
        SPREAD,
        VERTICAL,
      )
      focusFrame()
      expect(facing(text, 1)).toEqual(['page 1', 'page 2'])
      for (const [on, back] of [
        ['PageDown', 'PageUp'],
        ['ArrowLeft', 'ArrowRight'],
      ]) {
        await typed(on)
        expect(facing(text, 1), on).toEqual(['page 3', 'page 4'])
        expectSpread(text, 1, on)
        expect(text.scrollLeft, `${on}, leftward`).toBeLessThan(0)
        await typed(back)
        expect(facing(text, 1), back).toEqual(['page 1', 'page 2'])
        expectSpread(text, 0, back)
      }
    })

    // Turned on from one page on the cover as well as opened on two: the
    // switch lays the text out anew at a new size, and an empty page still
    // sized by the old one lands the switch a spread late, with the cover on
    // the second spread's left page.
    for (const switched of [false, true]) {
      const how = switched
        ? 'two pages turned on from the cover'
        : 'opened on two pages with no saved place'
      it(`opens on the cover alone on the left page of the first spread, the right one empty, read as page 1, ${how}, ${view.name}`, async () => {
        const text = await opened(
          view,
          pageImages(5, { cover: true, language: 'ja' }),
          switched ? { paged: true } : SPREAD,
          VERTICAL,
          { fresh: true },
        )
        if (switched) await layoutClicked('Two pages')
        expect(text.matches('[data-cover]')).toBe(true)
        expectSpread(text, 0, 'the first spread')
        expect(await pagesRead(text), 'the readout').toEqual(['page 1 of 5'])
        const { first, second } = pageBoxes(text)
        const cover = text.querySelector('[data-page-image]') as HTMLElement
        expect(cover.querySelector('img')?.alt).toBe('page 1')
        expect(
          inside(cover.getBoundingClientRect(), second),
          `the cover at ${at(cover.getBoundingClientRect())}, the left page ${at(second)}`,
        ).toBe(true)
        expect(
          itemsOf(text)
            .filter((child) => meets(child.getBoundingClientRect(), first))
            .map((child) => child.outerHTML.slice(0, 80)),
          'on the right page',
        ).toEqual([])
        await pressed('PageUp')
        expectSpread(text, 0, 'a turn back from the cover')
        expect(facing(text, 2), 'a turn back from the cover').toEqual([
          '',
          'page 1',
        ])
        await pressed('PageDown')
        expect(facing(text, 2)).toEqual(['page 2', 'page 3'])
        await pressed('PageDown')
        expect(facing(text, 2)).toEqual(['page 4', 'page 5'])
        expect(await pagesRead(text), 'the readout at the end').toEqual([
          'pages 4–5 of 5',
        ])
      })
    }

    it(`fits a wide picture within its page, not across the spine, ${view.name}`, async () => {
      figureImage.url = png(1600, 400)
      onTestFinished(() => {
        figureImage.url = 'data:,'
      })
      const text = await opened(view, widePicture(), SPREAD, VERTICAL)
      await imagesDecoded(text)
      const image = text.querySelector('img[alt="wide"]') as HTMLImageElement
      expect(image.naturalWidth).toBe(1600)
      expect(image.closest('[data-page-image]'), 'not a page').toBeNull()
      const { first, second } = pageBoxes(text)
      const box = image.getBoundingClientRect()
      expect(
        inside(box, first) || inside(box, second),
        `the picture at ${at(box)}, the pages ${at(first)} and ${at(second)}`,
      ).toBe(true)
    })

    for (const end of ENDS) {
      it(`ends an odd count with its left page empty, and never shows a page twice, ${end.name}, ${view.name}`, async () => {
        const text = await opened(view, end.sent('ja'), SPREAD, VERTICAL)
        await endsRight(text, end)
      })
    }

    it(`reads the right page first in the readout, and saves the block opening on it, ${view.name}`, async () => {
      const text = await opened(view, longParagraphs(), SPREAD, VERTICAL)
      // The line each block opens with: the first of its lines.
      const openers = new Set<string>()
      const blocks = new Set<string>()
      for (const id of everyLine(text)) {
        const block = id.split(':')[0]
        if (!blocks.has(block)) openers.add(id)
        blocks.add(block)
      }
      const [read] = await pagesRead(text)
      const of = Number(read?.match(/of (\d+)/)?.[1])
      const wrong: string[] = []
      const readouts: string[] = []
      const expected: string[] = []
      let firstOpens = 0
      let secondOnly = 0
      let secondShown = false
      const spreads = await everySpread(text, async (lines) => {
        const { first, second } = pageBoxes(text)
        const shown = lines.filter((line) => !line.reading)
        const onFirst = shown.filter((line) => meets(line.rect, first))
        const opening = onFirst.find((line) => openers.has(line.id))
        if (opening) firstOpens++
        else if (
          shown.some((line) => meets(line.rect, second) && openers.has(line.id))
        ) {
          secondOnly++
        }
        const block = Number((opening ?? onFirst[0])?.id.split(':')[0])
        const saved = resumeBlock(text)
        if (saved !== block) {
          wrong.push(`scrolled ${text.scrollLeft}: ${saved}, not ${block}`)
        }
        // The right page is the spread's first, numbered before the left.
        const right = 2 * readouts.length + 1
        secondShown = shown.some((line) => meets(line.rect, second))
        expected.push(
          secondShown
            ? `pages ${right}–${right + 1} of ${of}`
            : `page ${right} of ${of}`,
        )
        readouts.push((await pagesRead(text))[0])
        await pressed('PageDown')
      })
      expect(readouts).toEqual(expected)
      expect(of, 'the count of pages').toBe(
        2 * spreads.length - (secondShown ? 0 : 1),
      )
      expect(
        firstOpens,
        'a spread its right page opens a block on',
      ).toBeGreaterThan(0)
      expect(
        secondOnly,
        'a spread only its left page opens a block on',
      ).toBeGreaterThan(0)
      expect(wrong).toEqual([])
    })
  }

  it('counts the pages right after two pages is turned on from a cover as opened on two pages, and the same from the first spread to the last', async () => {
    const text = await opened(
      LANDSCAPE,
      botchan({ cover: true }),
      SPREAD,
      VERTICAL,
      { fresh: true },
    )
    // The reference is the book opened straight on two pages, styled as two
    // from its first draw. The switch is read before any turn, since a turn
    // can restyle the text and hide a page size left from one page.
    const [straight] = await pagesRead(text)
    const of = Number(straight?.match(/of (\d+)/)?.[1])
    expect(straight, 'opened on two pages').toBe(`page 1 of ${of}`)
    await layoutClicked('Two pages')
    expect(text.matches('[data-spread]'), 'one page').toBe(false)
    await layoutClicked('Two pages')
    expect((await pagesRead(text))[0], 'right after the switch').toBe(straight)
    expectSpread(text, 0, 'right after the switch')
    const spreads = await everySpread(text, () => pressed('PageDown'))
    expect((await pagesRead(text))[0], 'the last spread').toMatch(
      new RegExp(`${of} of ${of}$`),
    )
    // The cover's empty page and the book's pages, two a spread.
    expect(spreads.length, 'the spreads').toBe(Math.ceil((of + 1) / 2))
  })

  it('sets two narrower pages beside a docked panel, lines whole and the place kept', async () => {
    const text = await opened(DESKTOP, botchan(), SPREAD, VERTICAL)
    for (let i = 0; i < 3; i++) await pressed('PageDown')
    const place = firstShown(text)
    // One page and two: the pages run down, then leftward again.
    await switchedOffAndOn(text, (spread, what) => {
      if (spread) {
        expectSpread(
          text,
          Math.round(Math.abs(text.scrollLeft) / text.clientWidth),
          `a whole spread, ${what}`,
        )
      }
      expect(showing(text, place), `the place, ${what}`).toBe(true)
    })
    const wide = text.clientWidth
    await pressed('/')
    expect(
      document.querySelector('[data-panel="search"]'),
      'the search docked',
    ).not.toBeNull()
    expect(text.clientWidth, 'both pages narrowed').toBeLessThan(wide)
    const panel = document.querySelector('.docked-panel') as HTMLElement
    expect(
      text.getBoundingClientRect().left,
      'the text clear of the panel on its left',
    ).toBeGreaterThanOrEqual(panel.getBoundingClientRect().right)
    expectSpread(
      text,
      Math.round(Math.abs(text.scrollLeft) / text.clientWidth),
      'a whole spread',
    )
    expect(showing(text, place), 'the place').toBe(true)
    expect(linesAstray(text), 'lines and readings astray').toEqual([])
  })

  for (const [how, resize] of [
    ['in `act`', resized],
    ['for real, outside `act`', resizedForReal],
  ] as const) {
    it(`keeps the place and every line whole through a rotation and a size step, the window resized ${how}`, async () => {
      const text = await opened(LANDSCAPE, botchan(), SPREAD, VERTICAL)
      for (let i = 0; i < 3; i++) await pressed('PageDown')
      const place = firstShown(text)
      const left: string[] = []
      for (const [step, taken] of [
        ['to portrait', () => resize(PORTRAIT)],
        ['a size step up', () => pressed('=')],
        ['back to landscape', () => resize(LANDSCAPE)],
        ['a size step down', () => pressed('-')],
        ['to the desktop', () => resize(DESKTOP)],
      ] as const) {
        await taken()
        expect(text.matches('[data-spread]'), step).toBe(true)
        expectSpread(
          text,
          Math.round(Math.abs(text.scrollLeft) / text.clientWidth),
          step,
        )
        expect(showing(text, place), `the place, ${step}`).toBe(true)
        expect(linesAstray(text), `lines astray, ${step}`).toEqual([])
        const box = boxAt(text, place) as DOMRect
        if (meets(box, pageBoxes(text).second)) left.push(step)
      }
      // Kept on a left page at least once, where a place taken at the pitch
      // would turn to a spread that starts with that page.
      expect(left.length, 'the place on a left page').toBeGreaterThan(0)
    })
  }

  for (const end of ENDS) {
    it(`holds the end through a rotation, a size step, and a rotation back for real, ${end.name}`, async () => {
      const text = await opened(LANDSCAPE, end.sent('ja'), SPREAD, VERTICAL)
      await endsRight(text, end)
      await resized(PORTRAIT)
      await endsRight(text, end)
      await pressed('=')
      await endsRight(text, end)
      await resizedForReal(LANDSCAPE)
      await endsRight(text, end)
    })
  }
})

describe('vertical text where neither engine setting exists', () => {
  it('keeps one vertical page, and says so on the switch, where neither engine setting exists', async () => {
    // Where the engine has a setting, it is taken away from what the reader
    // asks; where it has none, as in Firefox, this is the real fallback.
    if (canSpreadVertically()) {
      vi.spyOn(CSS, 'supports').mockReturnValue(false)
      onTestFinished(() => {
        vi.restoreAllMocks()
      })
    }
    expect(canSpreadVertically(), 'no engine setting').toBe(false)
    const text = await opened(LANDSCAPE, botchan(), SPREAD, VERTICAL)
    expect(text.matches('[data-vertical]')).toBe(true)
    expect(text.matches('[data-spread]'), 'no spread').toBe(false)
    expect(text.scrollHeight, 'pages running down').toBeGreaterThan(
      text.clientHeight,
    )
    await pressed('Tab')
    const button = [
      ...document.querySelectorAll('[aria-label="Layout"] button'),
    ].find((b) => b.textContent === 'Two pages')
    expect(button?.getAttribute('aria-pressed'), 'the switch on').toBe('true')
    expect(button?.getAttribute('title')).toBe(
      'Two pages: on, not for vertical text in this browser (F)',
    )
  })
})
