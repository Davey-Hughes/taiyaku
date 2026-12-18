import type { CSSProperties, ReactNode } from 'react'
import { describe, expect, it, onTestFinished } from 'vitest'
import { page, server } from 'vitest/browser'
import { BookFootnote } from '../src/BookFootnote'
import { BookSettings } from '../src/BookSettings.tsx'
import '../src/index.css'
import { bookLayoutModule } from '../src/modules/bookLayout'
import { bookTextModule } from '../src/modules/bookText'
import { paintedBox } from '../src/notes'
import { channels } from './support/colour'
import './support/dialog'
import { mount } from './support/mount'

/**
 * `book.css` as a browser draws it: what a link, a note opened from one and
 * a paragraph under a heading's figure look like, which jsdom computes none
 * of.
 */

const note = {
  text: 'See 1 here.',
  heading: false,
  sentences: [[0, 11]] as [number, number][],
  marks: [{ kind: 'link' as const, start: 4, end: 5, block: 0, note: true }],
}

function footnote(page?: string): HTMLElement {
  const host = mount(
    <div className="reader">
      <BookFootnote
        block={note}
        work="w"
        edition="en"
        furigana
        page={page}
        onGo={() => {}}
        onFollow={() => {}}
        onClose={() => {}}
      />
    </div>,
  )
  return host.querySelector('.book-footnote-card') as HTMLElement
}

describe('book.css', () => {
  it('underlines a link in the page’s own ink, and raises a note reference with no superscript of its own', () => {
    const host = mount(
      <div className="reader">
        <div className="book-text" style={{ color: 'rgb(1, 2, 3)' }}>
          <div className="book-flow" data-flow={0}>
            <p>
              <a href="#n" data-link data-link-note>
                1
              </a>{' '}
              <a href="#n" data-link data-link-note>
                <sup>2</sup>
              </a>{' '}
              <a href="#n" data-link>
                on
              </a>
            </p>
          </div>
        </div>
      </div>,
    )
    const [bare, sup, plain] = host.querySelectorAll('a')
    const style = getComputedStyle(plain)
    expect(style.color).toBe('rgb(1, 2, 3)')
    expect(style.textDecorationLine).toBe('underline')
    expect(style.cursor).toBe('pointer')
    expect(style.verticalAlign).toBe('baseline')
    expect(getComputedStyle(bare).verticalAlign).toBe('super')
    expect(getComputedStyle(sup).verticalAlign).toBe('baseline')
  })

  it('draws a note’s card opaque, and on paper where the page is paper', () => {
    const dark = getComputedStyle(footnote())
    expect(dark.backgroundColor).toBe('rgb(21, 19, 15)')
    expect(
      getComputedStyle(footnote().querySelector('a') as Element)
        .textDecorationLine,
    ).toBe('underline')
    const paper = getComputedStyle(footnote('paper'))
    expect(paper.backgroundColor).toBe('rgb(255, 255, 255)')
    expect(paper.color).toBe('rgb(26, 26, 26)')
  })

  it('draws the text and a note’s card in each iOS-parity theme’s ground and ink', () => {
    const pages = {
      paper: ['rgb(255, 255, 255)', 'rgb(26, 26, 26)'],
      warmPaper: ['rgb(251, 248, 241)', 'rgb(38, 33, 28)'],
      sepia: ['rgb(244, 236, 216)', 'rgb(59, 46, 30)'],
      sage: ['rgb(235, 242, 234)', 'rgb(31, 45, 34)'],
      slate: ['rgb(232, 234, 237)', 'rgb(31, 35, 40)'],
      dusk: ['rgb(30, 34, 42)', 'rgb(216, 222, 233)'],
      midnight: ['rgb(23, 22, 20)', 'rgb(214, 207, 194)'],
      oledBlack: ['rgb(0, 0, 0)', 'rgb(207, 207, 207)'],
    }
    for (const [name, [ground, ink]] of Object.entries(pages)) {
      const host = mount(
        <div className="reader">
          <div className="book-text" data-page={name} />
        </div>,
      )
      const text = getComputedStyle(
        host.querySelector('.book-text') as HTMLElement,
      )
      expect([text.backgroundColor, text.color], name).toEqual([ground, ink])
      const card = getComputedStyle(footnote(name))
      expect([card.backgroundColor, card.color], name).toEqual([ground, ink])
    }
  })

  it('docks book settings to the side without dimming on wide screens and falls back to a centred scrim on narrow screens', async () => {
    const was = [window.innerWidth, window.innerHeight] as const
    onTestFinished(() => page.viewport(...was))

    await page.viewport(1280, 800)
    const host = mount(
      <div
        className="reader book-reader"
        style={{ position: 'relative', width: '100vw', height: '100vh' }}
      >
        <div className="reader-dialog book-settings-dialog" role="dialog">
          <div className="reader-dialog-panel book-settings" />
        </div>
      </div>,
    )
    const dialog = host.querySelector('.book-settings-dialog') as HTMLElement
    const panel = host.querySelector('.book-settings') as HTMLElement
    const wideDialog = getComputedStyle(dialog)
    expect(channels(wideDialog.backgroundColor).a).toBe(0)
    expect(wideDialog.pointerEvents).toBe('none')
    expect(getComputedStyle(panel).pointerEvents).toBe('auto')
    const wideBox = panel.getBoundingClientRect()
    expect(wideBox.left).toBeGreaterThan(1280 / 2)

    await page.viewport(390, 844)
    const narrowDialog = getComputedStyle(dialog)
    expect(channels(narrowDialog.backgroundColor).a).toBeGreaterThan(0)
    expect(narrowDialog.pointerEvents).toBe('auto')
  })

  it('scales book settings width and spacing with the viewport without vertical scrolling on desktop', async () => {
    const was = [window.innerWidth, window.innerHeight] as const
    onTestFinished(() => page.viewport(...was))
    await page.viewport(1440, 900)
    const host = mount(
      <div
        className="reader book-reader"
        style={{ position: 'relative', width: '100vw', height: '100vh' }}
      >
        <BookSettings
          visible
          text={{ ...bookTextModule.defaults }}
          layout={{ ...bookLayoutModule.defaults, paged: true }}
          japanese
          onChange={() => {}}
          onReset={() => {}}
          onClose={() => {}}
          onAccount={() => {}}
        />
      </div>,
    )
    const panel = host.querySelector('.book-settings') as HTMLElement
    expect(panel.scrollHeight).toBeLessThanOrEqual(panel.clientHeight)
    const select = host.querySelector('.book-settings-select') as HTMLElement
    expect(select.tagName).toBe('BUTTON')

    const at900 = {
      width: panel.getBoundingClientRect().width,
      height: panel.getBoundingClientRect().height,
    }
    await page.viewport(1000, 760)
    const at760 = {
      width: panel.getBoundingClientRect().width,
      height: panel.getBoundingClientRect().height,
    }
    await page.viewport(1920, 1080)
    const at1080 = {
      width: panel.getBoundingClientRect().width,
      height: panel.getBoundingClientRect().height,
    }
    expect(panel.scrollHeight).toBeLessThanOrEqual(panel.clientHeight)
    expect(at900.width).toBeGreaterThan(at760.width)
    expect(at1080.height).toBeGreaterThan(at900.height)
  })

  it('vertically centres horizontal paged text including compared editions on desktop', async () => {
    const was = [window.innerWidth, window.innerHeight] as const
    onTestFinished(() => page.viewport(...was))
    await page.viewport(1440, 900)
    for (const compared of [false, true]) {
      const host = mount(
        <div
          className="reader book-reader"
          style={{
            display: 'flex',
            flexDirection: 'column',
            width: '100vw',
            height: '100vh',
          }}
        >
          <div className="book-area">
            <div
              className="book-text"
              data-paged=""
              data-compared={compared ? '' : undefined}
              style={
                {
                  '--book-text-size': '18px',
                  '--book-column-width': '34rem',
                  '--book-line-spacing': '1.6',
                  ...(compared ? { '--columns': 2 } : {}),
                } as CSSProperties
              }
            >
              <div className="book-flow">
                <p>Sample text</p>
              </div>
            </div>
          </div>
        </div>,
      )
      const area = host.querySelector('.book-area') as HTMLElement
      const text = host.querySelector('.book-text') as HTMLElement
      const areaBox = area.getBoundingClientRect()
      const textBox = text.getBoundingClientRect()
      const topGap = textBox.top - areaBox.top
      const bottomGap = areaBox.bottom - textBox.bottom
      expect(topGap, `compared=${compared}`).toBeGreaterThan(20)
      expect(
        Math.abs(topGap - bottomGap),
        `compared=${compared}`,
      ).toBeLessThanOrEqual(1)
    }
  })

  it('styles compared column selects with appearance none', () => {
    const host = mount(
      <div className="reader book-reader">
        <div className="book-columns">
          <span className="book-column-name">
            <span className="book-column-select-wrap">
              <select className="book-column-select">
                <option>English</option>
                <option>French</option>
              </select>
            </span>
          </span>
        </div>
      </div>,
    )
    const select = host.querySelector('.book-column-select') as HTMLElement
    expect(getComputedStyle(select).appearance).toBe('none')
  })

  it('pads scrolled text by its margins, never under the 1em a note’s mark needs', async () => {
    const was = [window.innerWidth, window.innerHeight] as const
    onTestFinished(() => page.viewport(...was))
    await page.viewport(390, 844)
    const padding = (margins: string) => {
      const host = mount(
        <div className="reader">
          <div
            className="book-text"
            data-margins={margins}
            style={{ '--book-text-size': '18px' } as CSSProperties}
          />
        </div>,
      )
      const style = getComputedStyle(
        host.querySelector('.book-text') as HTMLElement,
      )
      return [style.paddingLeft, style.paddingRight]
    }
    expect(padding('narrow')).toEqual(['18px', '18px'])
    expect(padding('normal')).toEqual(['27px', '27px'])
    expect(padding('wide')).toEqual(['45px', '45px'])
  })

  it('sets no indent on the paragraph under a heading’s figure', () => {
    const host = mount(
      <div className="reader">
        <div className="book-text" data-indent>
          <div className="book-flow" data-flow={0}>
            <h2>One</h2>
            <figure className="book-figure" data-figure />
            <p>First.</p>
            <p>Second.</p>
          </div>
        </div>
      </div>,
    )
    const [first, second] = host.querySelectorAll('p')
    expect(getComputedStyle(first).textIndent).toBe('0px')
    expect(getComputedStyle(second).textIndent).not.toBe('0px')
  })

  it('takes the browser’s double-tap zoom, and only that, from the text, paged or scrolled', () => {
    const host = mount(
      <div className="reader">
        <div className="book-text" data-paged="">
          <div className="book-flow" data-flow={0}>
            <p>One.</p>
          </div>
        </div>
        <div className="book-text">
          <div className="book-flow" data-flow={0}>
            <p>One.</p>
          </div>
        </div>
      </div>,
    )
    const [paged, scrolled] = host.querySelectorAll('.book-text')
    expect(getComputedStyle(paged).touchAction).toBe('manipulation')
    expect(getComputedStyle(scrolled).touchAction).toBe('manipulation')
  })
})

describe('book.css on an image set in a link', () => {
  it('offers a link’s pointer on an inline image or a figure set in one, and zoom on one not', () => {
    const host = mount(
      <div className="reader">
        <div className="book-text">
          <div className="book-flow" data-flow={0}>
            <p>
              <a href="#n" data-link>
                <img className="book-inline-image" alt="linked" />
              </a>
              <img className="book-inline-image" alt="plain" />
            </p>
            <figure className="book-figure">
              <a href="#n" data-link>
                <img alt="figure" />
              </a>
            </figure>
          </div>
        </div>
      </div>,
    )
    const cursor = (alt: string) =>
      getComputedStyle(host.querySelector(`img[alt="${alt}"]`) as Element)
        .cursor
    expect(cursor('linked')).toBe('pointer')
    expect(cursor('figure')).toBe('pointer')
    expect(cursor('plain')).toBe('zoom-in')
  })
})

/** An image `width` by `height` px. */
function svg(width: number, height: number): string {
  return `data:image/svg+xml,${encodeURIComponent(
    `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}"><rect width="${width}" height="${height}"/></svg>`,
  )}`
}

/**
 * Where `image` draws its picture: contained in its own box and centred in
 * it, which this checks, and so where `paintedBox` reckons it.
 */
function drawnOf(image: HTMLImageElement): DOMRect {
  const style = getComputedStyle(image)
  expect([style.objectFit, style.objectPosition]).toEqual([
    'contain',
    '50% 50%',
  ])
  const box = image.getBoundingClientRect()
  const art = paintedBox(
    { w: image.naturalWidth, h: image.naturalHeight },
    { w: box.width, h: box.height },
  )
  return new DOMRect(box.left + art.x, box.top + art.y, art.w, art.h)
}

const middleOf = (rect: DOMRect) => ({
  x: rect.left + rect.width / 2,
  y: rect.top + rect.height / 2,
})

describe('book.css on a page image', () => {
  /**
   * A text 400 px wide and 600 high holding a page image between two
   * paragraphs: paged, scrolled, or paged and compared, where the three are
   * the first cell of a row beside a second edition's. Its image is not
   * loaded (`loaded`). `upscale` is the comic reader's upscale-to-fit
   * setting, set on the text as the book reader sets it, `linked` sets the
   * image in a link, and `vertical` sets the text as vertical Japanese.
   */
  const withPageImage = (
    as: 'paged' | 'scrolled' | 'compared',
    { upscale = false, linked = false, vertical = false } = {},
  ) => {
    const image = <img alt="cover" />
    const read = (
      <>
        <p>Before.</p>
        <figure className="book-figure" data-figure data-page-image>
          {linked ? (
            <a href="#n" data-link>
              {image}
            </a>
          ) : (
            image
          )}
        </figure>
        <p>After.</p>
      </>
    )
    return mount(
      <div className="reader" style={{ display: 'flex', height: '600px' }}>
        <div
          className="book-text"
          data-paged={as !== 'scrolled' || undefined}
          data-compared={as === 'compared' || undefined}
          data-upscale={upscale || undefined}
          data-vertical={vertical || undefined}
          lang={vertical ? 'ja' : undefined}
          style={
            {
              '--book-column-width': '20em',
              '--book-text-size': '16px',
              width: '400px',
              height: '600px',
            } as CSSProperties
          }
        >
          <div className="book-flow" data-flow={0}>
            {as === 'compared' ? (
              <div className="book-row" data-block={0}>
                <div className="book-cell" data-column="en">
                  {read}
                </div>
                <div className="book-cell" data-column="ko">
                  <p>Avant.</p>
                </div>
              </div>
            ) : (
              read
            )}
          </div>
        </div>
      </div>,
    )
  }

  /** `host`'s image, loaded from an image `width` by `height` px. */
  async function loaded(host: HTMLElement, width: number, height: number) {
    const image = host.querySelector('img') as HTMLImageElement
    image.src = svg(width, height)
    await image.decode()
    return image
  }

  it.each([
    ['off', false],
    ['on', true],
  ] as const)(
    'gives it a whole page of a paged text before its image loads, and loading it moves no text, with upscale-to-fit %s',
    async (_, upscale) => {
      const host = withPageImage('paged', { upscale })
      const text = host.querySelector('.book-text') as HTMLElement
      const figure = host.querySelector('figure') as HTMLElement
      const after = host.querySelectorAll('p')[1] as HTMLElement
      // A page's padding is its flow's, the box a page is drawn in.
      const style = getComputedStyle(
        text.querySelector('.book-flow') as Element,
      )
      const top =
        text.getBoundingClientRect().top + Number.parseFloat(style.paddingTop)
      const pageHigh =
        text.clientHeight -
        Number.parseFloat(style.paddingTop) -
        Number.parseFloat(style.paddingBottom)
      const box = figure.getBoundingClientRect()
      expect(box.height).toBeCloseTo(pageHigh, 0)
      expect(box.top).toBeCloseTo(top, 0)
      // Its own page: the paragraph after it starts the next page at its top.
      const next = after.getBoundingClientRect()
      expect(next.top).toBeCloseTo(top, 0)
      await loaded(host, 40, 30)
      expect(figure.getBoundingClientRect().toJSON()).toEqual(box.toJSON())
      expect(after.getBoundingClientRect().toJSON()).toEqual(next.toJSON())
    },
  )

  /**
   * Vertical, the pages run down the screen, a `clientHeight` apart, and a
   * page's width is its block size, which the figure takes whole.
   */
  it.each([
    ['off', false],
    ['on', true],
  ] as const)(
    'gives it a whole page of a paged vertical text, the next block on the page below, with upscale-to-fit %s',
    async (_, upscale) => {
      const host = withPageImage('paged', { upscale, vertical: true })
      const text = host.querySelector('.book-text') as HTMLElement
      const figure = host.querySelector('figure') as HTMLElement
      const after = host.querySelectorAll('p')[1] as HTMLElement
      await loaded(host, 40, 30)
      // A page's padding is its flow's, the box a page is drawn in.
      const style = getComputedStyle(
        text.querySelector('.book-flow') as Element,
      )
      expect(style.writingMode).toBe('vertical-rl')
      const outer = text.getBoundingClientRect()
      const page = {
        left: outer.left + Number.parseFloat(style.paddingLeft),
        right: outer.right - Number.parseFloat(style.paddingRight),
        top: outer.top + Number.parseFloat(style.paddingTop),
        bottom:
          outer.top +
          text.clientHeight -
          Number.parseFloat(style.paddingBottom),
      }
      // The page after the one "Before." is on, and "After." on the next.
      const down = text.clientHeight
      const box = figure.getBoundingClientRect()
      expect([box.left, box.right, box.top, box.bottom]).toEqual(
        [page.left, page.right, page.top + down, page.bottom + down].map(
          (edge) => expect.closeTo(edge, 0),
        ),
      )
      const next = after.getBoundingClientRect()
      expect(next.right).toBeCloseTo(page.right, 0)
      expect(next.top).toBeCloseTo(page.top + 2 * down, 0)
    },
  )

  /**
   * As the comic reader sizes a page: never larger than the page, and larger
   * than its own size only while upscale-to-fit is on. Set in a link or not,
   * and set across or down, the same.
   */
  it.each([
    ['off', 40, 30, 'its own size'],
    ['on', 40, 30, 'as large as the page lets it'],
    ['off', 2000, 1000, 'as large as the page lets it'],
    ['on', 2000, 1000, 'as large as the page lets it'],
    ['off', 1000, 4000, 'as large as the page lets it'],
    ['on', 1000, 4000, 'as large as the page lets it'],
  ] as const)(
    'with upscale-to-fit %s, draws a %i×%i image %s, centred on its page, set in a link or not, across or down',
    async (setting, width, height, size) => {
      for (const [linked, vertical] of [
        [false, false],
        [true, false],
        [false, true],
        [true, true],
      ]) {
        const host = withPageImage('paged', {
          upscale: setting === 'on',
          linked,
          vertical,
        })
        const image = await loaded(host, width, height)
        const page = (
          host.querySelector('figure') as HTMLElement
        ).getBoundingClientRect()
        const drawn = drawnOf(image)
        const scale =
          size === 'its own size'
            ? 1
            : Math.min(page.width / width, page.height / height)
        const said = `linked: ${linked}, vertical: ${vertical}`
        expect(drawn.width, said).toBeCloseTo(width * scale, 0)
        expect(drawn.height, said).toBeCloseTo(height * scale, 0)
        expect(middleOf(drawn).x, said).toBeCloseTo(middleOf(page).x, 0)
        expect(middleOf(drawn).y, said).toBeCloseTo(middleOf(page).y, 0)
        if (linked) {
          // The link is under all of the picture, so a tap on it is the link's.
          const link = (
            host.querySelector('a') as HTMLElement
          ).getBoundingClientRect()
          expect(link.left).toBeLessThanOrEqual(drawn.left + 0.5)
          expect(link.top).toBeLessThanOrEqual(drawn.top + 0.5)
          expect(link.right).toBeGreaterThanOrEqual(drawn.right - 0.5)
          expect(link.bottom).toBeGreaterThanOrEqual(drawn.bottom - 0.5)
        }
      }
    },
  )

  it('shows neither zoom nor a link’s pointer on it paged, set in a link or not, the pointer where a press follows its link, and zoom compared', () => {
    const cursor = (host: HTMLElement) =>
      getComputedStyle(host.querySelector('img') as Element).cursor
    const follows = withPageImage('paged', { linked: true, upscale: true })
    follows.querySelector('img')?.toggleAttribute('data-follows', true)
    expect([
      cursor(withPageImage('paged')),
      cursor(withPageImage('paged', { linked: true })),
      cursor(withPageImage('paged', { upscale: true })),
      cursor(follows),
      cursor(withPageImage('compared')),
    ]).toEqual(['default', 'default', 'default', 'pointer', 'zoom-in'])
  })

  it('shows no link’s pointer on the room beside its picture paged, drawn its own size in a link', async () => {
    const host = withPageImage('paged', { linked: true })
    const image = await loaded(host, 40, 30)
    const text = host.querySelector('.book-text') as HTMLElement
    const figure = host.querySelector('figure') as HTMLElement
    // Its page brought onto the screen, the one after "Before.".
    text.scrollLeft =
      figure.getBoundingClientRect().left - text.getBoundingClientRect().left
    const page = figure.getBoundingClientRect()
    const picture = drawnOf(image)
    const beside = document.elementFromPoint(
      middleOf(page).x,
      (page.top + picture.top) / 2,
    ) as Element
    // THE STATE THIS TEST NAMES: the room above the picture is the link's.
    expect([beside, picture.top - page.top > 20]).toEqual([
      host.querySelector('a'),
      true,
    ])
    expect(getComputedStyle(beside).cursor).toBe('default')
  })

  it('leaves it a figure like any other in a scrolled text', () => {
    const host = withPageImage('scrolled')
    expect(
      getComputedStyle(host.querySelector('img') as Element).objectFit,
    ).toBe('fill')
  })

  it('leaves it a figure like any other in a compared paged text, so its row is not carried onto a page of its own', () => {
    const host = withPageImage('compared')
    const text = host.querySelector('.book-text') as HTMLElement
    const figure = host.querySelector('figure') as HTMLElement
    expect(figure.getBoundingClientRect().height).toBeLessThan(
      text.clientHeight / 2,
    )
    expect(
      getComputedStyle(host.querySelector('img') as Element).objectFit,
    ).toBe('fill')
  })
})

describe('book.css on a note card opened from a tall reference', () => {
  it('keeps the card on the screen when its reference, a figure, runs past both edges or reaches high', () => {
    const tall: typeof note = {
      text: 'A long note. '.repeat(200).trim(),
      heading: false,
      sentences: [[0, 2599]],
      marks: [],
    }
    const h = window.innerHeight
    for (const near of [
      { left: 10, right: 300, top: -200, bottom: h + 200 },
      { left: 10, right: 300, top: h * 0.2, bottom: h * 0.9 },
      { left: 10, right: 300, top: h * 0.6, bottom: h * 0.7 },
    ]) {
      const host = mount(
        <div className="reader">
          <BookFootnote
            block={tall}
            work="w"
            edition="en"
            furigana
            near={near}
            onGo={() => {}}
            onFollow={() => {}}
            onClose={() => {}}
          />
        </div>,
      )
      const card = (
        host.querySelector('.book-footnote-card') as HTMLElement
      ).getBoundingClientRect()
      expect(card.height, JSON.stringify(near)).toBeGreaterThan(h * 0.4)
      expect(card.top, JSON.stringify(near)).toBeGreaterThanOrEqual(0)
      expect(card.bottom, JSON.stringify(near)).toBeLessThanOrEqual(h)
    }
  })
})

describe('book.css on editions compared on a phone', () => {
  /** A window `width` by `height` for the test, given back after it. */
  async function windowOf(width: number, height: number) {
    const was = [window.innerWidth, window.innerHeight] as const
    onTestFinished(() => page.viewport(...was))
    await page.viewport(width, height)
    expect(window.innerWidth).toBe(width)
  }

  /** A later cell's paragraph with a search hit in it, a verse line and a picture. */
  const verses = (
    <>
      <p>
        Avant la <mark className="book-found">tempête</mark>.
      </p>
      <p data-line={12}>Un vers.</p>
      <figure className="book-figure" data-figure>
        <img alt="planche" />
      </figure>
    </>
  )

  /**
   * A compared text holding one row of two editions: the first cell a
   * paragraph and a picture, the later cell `content`, by default `verses`.
   * `paper` sets the page to paper.
   */
  function compared(paper = false, content: ReactNode = verses) {
    const host = mount(
      <div className="reader">
        <div
          className="book-text"
          data-compared
          data-page={paper ? 'paper' : undefined}
          style={
            {
              '--book-column-width': '20em',
              '--book-text-size': '16px',
            } as CSSProperties
          }
        >
          <div className="book-flow" data-flow={0}>
            <div className="book-row" data-block={0}>
              <div className="book-cell" data-column="en">
                <p>Before the storm.</p>
                <figure className="book-figure" data-figure>
                  <img alt="plate" />
                </figure>
              </div>
              <div className="book-cell" data-column="fr">
                {content}
              </div>
            </div>
          </div>
        </div>
      </div>,
    )
    const [first, later] = host.querySelectorAll<HTMLElement>('.book-cell')
    return { first, later }
  }

  it('dims the later cell by its colour on a phone, on either page and in either scheme', async () => {
    await windowOf(390, 844)
    const theme = document.documentElement.dataset.theme
    onTestFinished(() => {
      if (theme === undefined) delete document.documentElement.dataset.theme
      else document.documentElement.dataset.theme = theme
    })
    for (const scheme of ['ink', 'paper']) {
      document.documentElement.dataset.theme = scheme
      for (const paper of [false, true]) {
        const { first, later } = compared(paper)
        const ink = channels(getComputedStyle(first).color)
        const style = getComputedStyle(later)
        const at = `${scheme}, ${paper ? 'paper' : 'dark'} page`
        expect(ink.a, at).toBe(1)
        expect(style.opacity, at).toBe('1')
        for (const [what, colour] of [
          ['ink', style.color],
          ['rule', style.borderLeftColor],
        ]) {
          const drawn = channels(colour)
          const said = `${what} on ${at}: ${colour}`
          expect(drawn.r, said).toBeCloseTo(ink.r, 0)
          expect(drawn.g, said).toBeCloseTo(ink.g, 0)
          expect(drawn.b, said).toBeCloseTo(ink.b, 0)
          expect(Math.abs(drawn.a - 0.8), said).toBeLessThanOrEqual(0.01)
        }
      }
    }
  })

  it('keeps what the cell tints from its ink at opacity’s strength', async () => {
    await windowOf(390, 844)
    const { later } = compared()
    const wash = getComputedStyle(
      later.querySelector('mark.book-found') as Element,
    ).backgroundColor
    expect(Math.abs(channels(wash).a - 0.22 * 0.8), wash).toBeLessThanOrEqual(
      0.01,
    )
    const number = getComputedStyle(
      later.querySelector('[data-line]') as Element,
      '::before',
    )
    expect(number.content).toBe('"12"')
    expect(
      Math.abs(channels(number.color).a - 0.55 * 0.8),
      number.color,
    ).toBeLessThanOrEqual(0.01)
  })

  it('leaves every cell its full ink on a wide screen', async () => {
    await windowOf(1024, 768)
    const { first, later } = compared()
    expect(getComputedStyle(later).color).toBe(getComputedStyle(first).color)
    expect(getComputedStyle(later).opacity).toBe('1')
    expect(
      getComputedStyle(later.querySelector('img') as Element).opacity,
    ).toBe('1')
  })

  it('dims a picture in the later cell as before', async () => {
    await windowOf(390, 844)
    const { first, later } = compared()
    expect(
      getComputedStyle(first.querySelector('img') as Element).opacity,
    ).toBe('1')
    expect(
      getComputedStyle(later.querySelector('img') as Element).opacity,
    ).toBe('0.8')
  })

  // A cell with no block for its row stays `:empty`, skips the side-by-side
  // `::before` box (`:not(:empty)`), and on a phone draws no rule.
  it('keeps an empty cell empty with no opening box', async () => {
    const was = [window.innerWidth, window.innerHeight] as const
    onTestFinished(() => page.viewport(...was))
    for (const width of [1024, 390]) {
      await page.viewport(width, 768)
      expect(window.innerWidth).toBe(width)
      const { later } = compared(false, null)
      const said = `${server.browser}, ${width} wide, row 0, cell ${later.dataset.column}`
      expect(later.matches(':empty'), `${said}: empty`).toBe(true)
      expect(
        getComputedStyle(later, '::before').content,
        `${said}: no opening box`,
      ).toBe('none')
      if (width === 390) {
        expect(
          getComputedStyle(later).borderLeftWidth,
          `${said}: its rule`,
        ).toBe('0px')
      }
    }
  })

  // A grid item holds its children's margins and floats, as a formatting
  // context of its own; in a block row a stacked cell is no longer a grid
  // item and must hold them too, or its last paragraph's end margin falls
  // outside it.
  it("keeps a stacked cell's last end margin inside it", async () => {
    await windowOf(390, 844)
    const { later } = compared(
      false,
      <>
        <p>Avant la tempête.</p>
        <p>Après la tempête.</p>
      </>,
    )
    const last = later.lastElementChild as HTMLElement
    const size = Number.parseFloat(getComputedStyle(last).fontSize)
    const under =
      later.getBoundingClientRect().bottom - last.getBoundingClientRect().bottom
    expect(
      Math.abs(under - 0.9 * size),
      `${server.browser}, 390 wide, row 0, cell ${later.dataset.column}: ${under.toFixed(2)} px under its last paragraph, of ${(0.9 * size).toFixed(2)}`,
    ).toBeLessThanOrEqual(0.5)
  })
})

describe('book.css on a translation set under its sentence', () => {
  /**
   * A paragraph whose one sentence has its translation set under it, as
   * interlinear sets one, on a dark page or a named `page`, the translation
   * `hidden` or shown; sentence and translation each hold a picture.
   */
  function translated({
    page,
    hidden = false,
  }: {
    page?: string
    hidden?: boolean
  } = {}) {
    const host = mount(
      <div className="reader">
        <div
          className="book-text"
          data-page={page}
          style={
            {
              '--book-column-width': '20em',
              '--book-text-size': '16px',
            } as CSSProperties
          }
        >
          <div className="book-flow" data-flow={0}>
            <p data-block={0}>
              <span data-text>
                Before the <img className="book-inline-image" alt="storm" />{' '}
                storm.
                <span
                  className="book-interlinear"
                  data-aside
                  data-interlinear={0}
                  data-hidden={hidden || undefined}
                  lang="fr"
                >
                  Avant la <img className="book-inline-image" alt="tempête" />{' '}
                  tempête.
                </span>
              </span>
            </p>
          </div>
        </div>
      </div>,
    )
    return {
      paragraph: host.querySelector('[data-block]') as HTMLElement,
      translation: host.querySelector('.book-interlinear') as HTMLElement,
    }
  }

  it('dims a translation by its colour', () => {
    for (const page of [
      undefined,
      'paper',
      'warmPaper',
      'sepia',
      'sage',
      'slate',
      'dusk',
      'midnight',
      'oledBlack',
    ] as const) {
      const { paragraph, translation } = translated({ page })
      const ink = channels(getComputedStyle(paragraph).color)
      const style = getComputedStyle(translation)
      const drawn = channels(style.color)
      const said = `${page ?? 'dark'} page: ${style.color}`
      expect(ink.a, said).toBe(1)
      expect(style.opacity, said).toBe('1')
      expect(drawn.r, said).toBeCloseTo(ink.r, 0)
      expect(drawn.g, said).toBeCloseTo(ink.g, 0)
      expect(drawn.b, said).toBeCloseTo(ink.b, 0)
      expect(Math.abs(drawn.a - 0.65), said).toBeLessThanOrEqual(0.01)
    }
  })

  it('keeps a hidden translation’s bar as faint as it was, tinted in each page’s own ink', () => {
    for (const page of [
      undefined,
      'paper',
      'warmPaper',
      'sepia',
      'sage',
      'slate',
      'dusk',
      'midnight',
      'oledBlack',
    ] as const) {
      const { paragraph, translation } = translated({ page, hidden: true })
      const ink = channels(getComputedStyle(paragraph).color)
      const style = getComputedStyle(translation)
      const drawn = channels(style.backgroundColor)
      const said = `${page ?? 'dark'} page: ${style.backgroundColor}`
      expect(channels(style.color).a, style.color).toBe(0)
      expect(drawn.r, said).toBeCloseTo(ink.r, 0)
      expect(drawn.g, said).toBeCloseTo(ink.g, 0)
      expect(drawn.b, said).toBeCloseTo(ink.b, 0)
      expect(Math.abs(drawn.a - 0.078), said).toBeLessThanOrEqual(0.002)
      if (
        page === undefined ||
        page === 'dusk' ||
        page === 'midnight' ||
        page === 'oledBlack'
      ) {
        expect(drawn.r, said).toBeGreaterThan(190)
        expect(drawn.g, said).toBeGreaterThan(190)
        expect(drawn.b, said).toBeGreaterThan(190)
      }
    }
  })

  it('dims a picture in a translation as before', () => {
    for (const hidden of [false, true]) {
      const { paragraph, translation } = translated({ hidden })
      const said = hidden ? 'hidden' : 'shown'
      expect(
        getComputedStyle(
          paragraph.querySelector('[data-text] > img') as Element,
        ).opacity,
        said,
      ).toBe('1')
      expect(
        getComputedStyle(translation.querySelector('img') as Element).opacity,
        said,
      ).toBe('0.65')
    }
  })
})
