import { act } from 'react'
import { afterAll, describe, expect, it, vi } from 'vitest'
import { cdp, page, server, userEvent } from 'vitest/browser'
import type { Book } from '../src/book'
import { BookReader } from '../src/BookReader'
import {
  type Anchor,
  bookEndView,
  placeBookEnd,
  shows,
  showsBookEnd,
  topOf,
} from '../src/bookPages'
import '../src/index.css'
import { mouse } from './support/mouse'
import { mount, rerender } from './support/mount'

vi.mock('../src/Account', () => ({ Account: () => null }))

// Each figure of each test at an address of its own, a picture whose text
// names both, so none is drawn from the image cache an earlier one filled and
// a figure not yet asked for is one not yet `complete`.
const addresses = vi.hoisted(() => ({
  run: '',
  tall: '',
  tallImage:
    '<svg xmlns="http://www.w3.org/2000/svg" width="400" height="1600"><rect width="400" height="1600" fill="#888"/></svg>',
}))
vi.mock('../src/book', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/book')>()),
  bookImageUrl: (_work: string, _edition: string, image: number) => {
    if (image === 0 && addresses.tall === 'held') {
      return `/held-book-figure.svg?${addresses.run}`
    }
    const svg =
      image === 0 && addresses.tall === 'settled'
        ? addresses.tallImage
        : `<svg xmlns="http://www.w3.org/2000/svg" width="400" height="300"><!-- ${addresses.run} ${image} --><rect width="400" height="300" fill="#888"/></svg>`
    return `data:image/svg+xml,${encodeURIComponent(svg)}`
  },
}))

/**
 * When a book's figures are fetched, against a real layout in Chromium
 * (O332): as the reader nears each where the text scrolls; where it is paged,
 * as the book opens for those `/book` sends no size for, since one loading
 * later moves every page after it. `bookLazyFigures.browser.test.tsx` holds
 * the paged figures `/book` sizes, in every engine.
 */

const WORDS =
  'It was a bright cold day in April, and the clocks were striking thirteen. '

/** Forty blocks, a figure before blocks 3, 10, 18, 26 and 34: one every few pages. */
const book = {
  title: 'Figured',
  hub: 'en',
  editions: {
    en: {
      label: 'English',
      language: 'en',
      blocks: Array.from({ length: 40 }, (_, i) => {
        const text = `Block ${i}. ${WORDS.repeat(9 + (i % 5))}`
        return { text, heading: false, sentences: [[0, text.length]] }
      }),
      figures: [3, 10, 18, 26, 34].map((before, image) => ({
        before,
        image,
        alt: `figure ${image}`,
      })),
    },
  },
  alignments: [],
} satisfies Book

afterAll(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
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

/** The reader, `paged` or scrolled, open on block `slot`, and its text. */
async function opened(
  paged: boolean,
  slot: number,
  payload: Book = book,
  {
    tall = '',
    end,
    fresh = false,
  }: {
    tall?: string
    end?: { kind: 'epub'; revision: string }
    fresh?: boolean
  } = {},
): Promise<HTMLElement> {
  addresses.run = crypto.randomUUID()
  addresses.tall = tall
  await page.viewport(1000, 700)
  localStorage.setItem('taiyaku.prefs.book-layout', JSON.stringify({ paged }))
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string, init?: RequestInit) => {
      if (url === '/api/works/w/book') return Response.json(payload)
      if (url === '/api/works/w/notes') {
        return Response.json(
          { work: 'w', notes: [] },
          { headers: { etag: '"n"' } },
        )
      }
      if (init?.method === 'PUT') return new Response(null, { status: 204 })
      if (fresh) return Response.json({ positions: [] })
      return Response.json({
        positions: [{ edition: 'en', slot, end, updated: 'now' }],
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
  await settled()
  return host.querySelector('.book-text') as HTMLElement
}

const figures = (text: HTMLElement) => [...text.querySelectorAll('img')]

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

async function holdTallFigure() {
  const session = cdp()
  let requestId: string | undefined
  const paused = (event: { requestId: string }) => {
    requestId = event.requestId
  }
  // Initialize the CDP handler before the fire-and-forget listener RPC.
  await session.send('Fetch.disable')
  session.on('Fetch.requestPaused', paused)
  await session.send('Fetch.enable', {
    patterns: [{ urlPattern: '*/held-book-figure.svg?*' }],
  })
  return {
    /** Whether the browser has asked for the figure, and been held. */
    asked: () => requestId !== undefined,
    async load(svg = addresses.tallImage) {
      expect(await until(() => requestId !== undefined)).toBe(true)
      const held = requestId
      if (held === undefined) throw new Error('figure request was not held')
      await act(async () => {
        await session.send('Fetch.fulfillRequest', {
          requestId: held,
          responseCode: 200,
          responseHeaders: [{ name: 'Content-Type', value: 'image/svg+xml' }],
          body: btoa(svg),
        })
      })
    },
    async dispose() {
      await session.send('Fetch.disable')
      session.off('Fetch.requestPaused', paused)
    },
  }
}

/**
 * Turns by `key` until the text stops moving: each turn's first character,
 * whether it is still the first once what the turn brought near has loaded,
 * the presses made and the figures that loaded on the way.
 */
async function walk(text: HTMLElement, key: string) {
  const turns: { turned: Anchor; now: Anchor; held: boolean }[] = []
  const loaded: string[] = []
  const heard = (event: Event) => {
    loaded.push((event.target as HTMLImageElement).alt)
  }
  text.addEventListener('load', heard, true)
  let presses = 0
  for (let i = 0; i < 60; i++) {
    const from = `${text.scrollLeft},${text.scrollTop}`
    await act(async () => {
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key, cancelable: true, bubbles: true }),
      )
    })
    presses++
    // Read before a frame passes, so before any figure the turn brought near
    // can have loaded and moved the text.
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
  return { turns, presses, loaded }
}

describe('a paged book’s figures', () => {
  it('leave the opening block’s first words on the page shown once those before it load', async () => {
    const text = await opened(true, 30)
    await until(() => figures(text).every((image) => image.complete))
    await settled()
    expect(shows(text, { block: 30, at: 0 })).toBe(true)
  })

  it('keep the fitted box and saved page while an earlier figure is held', async () => {
    const saved = { block: 30, at: 0 }
    const readout = (text: HTMLElement) =>
      text
        .closest('.book-reader')
        ?.querySelector('[aria-valuetext]')
        ?.getAttribute('aria-valuetext')
    const box = (text: HTMLElement) => {
      const { width, height } = figures(text)[0].getBoundingClientRect()
      return { width, height }
    }
    const legacy = await opened(true, saved.block, book, { tall: 'settled' })
    expect(
      await until(() => figures(legacy).every((image) => image.complete)),
    ).toBe(true)
    await pressed('Tab')
    expect(shows(legacy, saved)).toBe(true)
    const legacyPage = readout(legacy)
    const count = /^page (\d+) of (\d+)$/.exec(legacyPage ?? '')
    if (!count) throw new Error(`expected a page count, got ${legacyPage}`)
    const [, at, of] = count
    const legacyTop = topOf(legacy)
    const fitted = box(legacy)
    expect(fitted.height).toBeGreaterThan(0)
    expect(fitted.height).toBeLessThan(1600)
    expect(fitted.width).toBeCloseTo(fitted.height / 4)
    await act(() => userEvent.keyboard('{PageDown}'))
    await settled()
    const nextPage = readout(legacy)
    expect(nextPage).toBe(`page ${Number(at) + 1} of ${of}`)
    const nextTop = topOf(legacy)
    rerender(null)

    const held = await holdTallFigure()
    try {
      const payload = {
        ...book,
        editions: {
          en: {
            ...book.editions.en,
            figures: book.editions.en.figures.map((figure, i) =>
              i === 0 ? { ...figure, width: 400, height: 1600 } : figure,
            ),
          },
        },
      }
      const text = await opened(true, saved.block, payload, { tall: 'held' })
      expect(figures(text)[0].complete).toBe(false)
      await pressed('Tab')
      const expectSavedPage = () => {
        expect(shows(text, saved)).toBe(true)
        expect(topOf(text)).toEqual(legacyTop)
        expect(readout(text)).toBe(legacyPage)
        expect(box(text)).toEqual(fitted)
      }
      expectSavedPage()
      // Sized and pages behind the place, the figure is asked for only as the
      // reader pages back towards it, and its bytes come late there too: the
      // page paged back to stays put as it is drawn, and paging on again
      // comes back to the saved page.
      let back = 0
      for (; back < 30 && !held.asked(); back++) await pressed('PageUp')
      expect(back, 'pages turned back before it is asked for').toBeGreaterThan(
        0,
      )
      const pagedBackTo = topOf(text)
      await held.load()
      expect(await until(() => figures(text)[0].naturalWidth === 400)).toBe(
        true,
      )
      await settled()
      expect(topOf(text), 'the page paged back to').toEqual(pagedBackTo)
      for (let i = 0; i < back; i++) await pressed('PageDown')
      expectSavedPage()

      await act(() => userEvent.keyboard('{PageDown}'))
      await settled()
      expect(readout(text)).toBe(nextPage)
      expect(topOf(text)).toEqual(nextTop)
    } finally {
      await held.dispose()
    }
  })

  it('place the reader nowhere as they page back from a book opened part way', async () => {
    const text = await opened(true, 30)
    await until(() => figures(text).every((image) => image.complete))
    await settled()
    const placed = vi.spyOn(text, 'scrollTo')
    const { turns, presses, loaded } = await walk(text, 'PageUp')
    expect(turns.length, 'pages turned back').toBeGreaterThan(10)
    // A paged turn is one scroll of the text; the reader placed again after a
    // figure behind it loads would be a second.
    expect(placed).toHaveBeenCalledTimes(presses)
    expect(turns.filter(({ held }) => !held)).toEqual([])
    expect(loaded, 'figures loaded while paging back').toEqual([])
  })
})

describe('a scrolled book’s figures', () => {
  it('are asked for only as the reader nears each, and loaded by the time it is on screen', async () => {
    const text = await opened(false, 0)
    const last = figures(text).at(-1) as HTMLImageElement
    expect(last.complete, 'the last figure, at the open').toBe(false)
    let seen = false
    for (let i = 0; i < 60 && !seen; i++) {
      await pressed('PageDown')
      seen = onScreen(text, last)
    }
    expect(seen, 'the last figure scrolled to').toBe(true)
    expect(await until(() => last.complete, 1000)).toBe(true)
  })

  it('hold the line read as those above it load, scrolling back from a book opened part way', async () => {
    const text = await opened(false, 30)
    const first = figures(text)[0]
    expect(first.complete, 'the first figure, at the open').toBe(false)
    // A scrolled turn scrolls the text by a screen, so any `scrollTo` is a
    // placing.
    const placed = vi.spyOn(text, 'scrollTo')
    const { turns, loaded } = await walk(text, 'PageUp')
    expect(loaded, 'figures loaded while scrolling back').toContain('figure 0')
    expect(turns.filter(({ held }) => !held)).toEqual([])
    expect(placed).not.toHaveBeenCalled()
  })
})

describe('the rendered book end', () => {
  const plate: Book = {
    ...book,
    editions: {
      en: {
        ...book.editions.en,
        progress_revision: 'plate-revision',
        blocks: [
          { text: WORDS, heading: false, sentences: [[0, WORDS.length]] },
        ],
        figures: [{ before: 1, image: 0, alt: 'last plate', page: true }],
      },
      ja: {
        ...book.editions.en,
        progress_revision: 'other-revision',
        blocks: [
          {
            text: WORDS.repeat(80),
            heading: false,
            sentences: [],
          },
        ],
        figures: [],
      },
    },
  }
  const writes = () =>
    vi
      .mocked(fetch)
      .mock.calls.flatMap(([url, init]) =>
        url === '/api/works/w/progress' && init?.method === 'PUT'
          ? [JSON.parse(String(init.body))]
          : [],
      )
  const end = { kind: 'epub', revision: 'plate-revision' } as const

  it.skipIf(server.browser !== 'chromium')(
    'keeps a fresh vertical ending pending through font completion until its figure loads',
    async () => {
      const held = await holdTallFigure()
      try {
        const text = await opened(
          true,
          0,
          {
            title: 'Short vertical book',
            hub: 'ja',
            editions: {
              ja: {
                label: 'Japanese',
                language: 'ja',
                page_progression_direction: 'rtl',
                progress_revision: end.revision,
                blocks: [{ text: '猫の話。', heading: false, sentences: [] }],
                figures: [
                  {
                    before: 1,
                    image: 0,
                    alt: 'ending',
                    width: 400,
                    height: 300,
                  },
                ],
              },
            },
            alignments: [],
          },
          { tall: 'held', fresh: true },
        )
        expect(text.dataset.vertical).toBe('true')
        expect(await until(held.asked)).toBe(true)
        const [image] = figures(text)
        expect(onScreen(text, image)).toBe(true)
        expect(bookEndView(text, 'ja')).toBe('pending')
        await act(() => document.fonts.ready)
        const face = [...document.fonts].find((font) =>
          font.family.includes('Shippori Mincho B1'),
        )
        if (!face) throw new Error('no bundled Japanese face')
        await act(() =>
          document.fonts.dispatchEvent(
            new FontFaceSetLoadEvent('loadingdone', { fontfaces: [face] }),
          ),
        )
        await settled()
        expect(writes()).toEqual([])
        await held.load(
          '<svg xmlns="http://www.w3.org/2000/svg" width="400" height="300"><rect width="400" height="300"/></svg>',
        )
        expect(await until(() => showsBookEnd(text, 'ja'))).toBe(true)
        await settled()
        rerender(null)
        expect(writes()).toEqual([
          expect.objectContaining({ edition: 'ja', slot: 0, end }),
        ])
      } finally {
        await held.dispose()
      }
    },
  )

  function ordinaryEnding(height: number): Book {
    return {
      ...plate,
      editions: {
        en: {
          ...plate.editions.en,
          progress_revision: `figure-${height}`,
          figures: [
            { before: 1, image: 0, alt: 'last figure', width: 400, height },
          ],
        },
      },
    }
  }

  it.skipIf(server.browser !== 'chromium')(
    'does not prove an ordinary ending from its reserved box before the art loads',
    async () => {
      const held = await holdTallFigure()
      try {
        const text = await opened(true, 0, ordinaryEnding(1600), {
          tall: 'held',
        })
        const [image] = figures(text)
        expect(onScreen(text, image)).toBe(false)
        await pressed('PageDown')
        expect(onScreen(text, image)).toBe(true)
        const before = image.getBoundingClientRect()
        expect(before.height).toBeGreaterThan(0)
        expect(image.naturalWidth).toBe(0)
        expect(bookEndView(text, 'en')).toBe('pending')
        await act(() => new Promise((done) => setTimeout(done, 1150)))
        expect(writes().every((write) => !write.end)).toBe(true)

        await held.load()
        expect(await until(() => showsBookEnd(text, 'en'))).toBe(true)
        expect(image.getBoundingClientRect()).toEqual(before)
        expect(await until(() => writes().some((write) => write.end))).toBe(
          true,
        )
        rerender(null)
        await settled()
        expect(writes().filter((write) => write.end)).toEqual([
          expect.objectContaining({
            edition: 'en',
            slot: 0,
            end: { kind: 'epub', revision: 'figure-1600' },
          }),
        ])
      } finally {
        await held.dispose()
      }
    },
  )

  it.each([true, false])(
    'restores a dimensioned ending read-only across intrinsic sizes, paged=%s',
    async (paged) => {
      for (const height of [300, 1600]) {
        const text = await opened(paged, 0, ordinaryEnding(height), {
          tall: height === 1600 ? 'settled' : '',
          end: { kind: 'epub', revision: `figure-${height}` },
        })
        const [image] = figures(text)
        await image.decode()
        expect(image.naturalHeight).toBe(height)
        expect(await until(() => showsBookEnd(text, 'en'))).toBe(true)
        await page.viewport(800, 570)
        await settled()
        expect(await until(() => showsBookEnd(text, 'en'))).toBe(true)
        rerender(null)
        await settled()
        expect(writes()).toEqual([])
      }
    },
  )

  it.skipIf(server.browser !== 'chromium')(
    'saves on a single wheel after the scrolled plate grows without moving the viewport',
    async () => {
      const text = await opened(false, 0, plate)
      const [image] = figures(text)
      await image.decode()
      await settled()
      const { top, bottom, x } = text.getBoundingClientRect()
      await mouse.moveTo(x + text.clientWidth / 2, (top + bottom) / 2)
      const offset = text.scrollTop
      const height = text.scrollHeight
      const scrolled = vi.fn()
      text.addEventListener('scroll', scrolled)
      await act(async () => {
        image.src = `data:image/svg+xml,${encodeURIComponent(
          '<svg xmlns="http://www.w3.org/2000/svg" width="240" height="645"><rect width="240" height="645" fill="#444"/></svg>',
        )}`
        await image.decode()
      })
      await settled()
      expect(text.scrollHeight).toBeGreaterThan(height)
      expect(text.scrollTop).toBe(offset)
      expect(scrolled).not.toHaveBeenCalled()
      expect(image.getBoundingClientRect().bottom).toBeGreaterThan(bottom)
      expect(writes()).toEqual([])

      await act(() => mouse.wheel(10000))
      expect(await until(() => text.scrollTop > offset)).toBe(true)
      const art = image.getBoundingClientRect()
      expect(art.top).toBeGreaterThanOrEqual(top)
      expect(art.bottom).toBeLessThanOrEqual(bottom)
      expect(
        document.elementFromPoint(
          art.x + art.width / 2,
          art.y + art.height / 2,
        ),
      ).toBe(image)
      await act(() => new Promise((done) => setTimeout(done, 1150)))
      expect(scrolled).toHaveBeenCalledTimes(1)
      expect(writes()).toEqual([
        expect.objectContaining({ edition: 'en', slot: 0, end }),
      ])
    },
  )

  it('does not save when layout clamps a restored viewport onto the plate', async () => {
    const last = plate.editions.en
    const lead = WORDS.repeat(50)
    const longer: Book = {
      ...plate,
      editions: {
        en: {
          ...last,
          blocks: [
            { text: lead, heading: false, sentences: [[0, lead.length]] },
            ...last.blocks,
          ],
          figures: [{ before: 2, image: 0, alt: 'last plate', page: true }],
        },
      },
    }
    const text = await opened(false, 1, longer, { end })
    const [image] = figures(text)
    await image.decode()
    await settled()
    const offset = text.scrollTop
    const height = text.scrollHeight
    expect(offset).toBeGreaterThan(0)
    const first = text.querySelector<HTMLElement>('[data-block="0"]')
    const scrolled = vi.fn()
    text.addEventListener('scroll', scrolled)
    await act(async () => {
      first?.style.setProperty('display', 'none')
    })
    expect(await until(() => scrolled.mock.calls.length > 0)).toBe(true)
    expect(text.scrollTop).toBeLessThan(offset)
    expect(text.scrollHeight).toBeLessThan(height)
    const art = image.getBoundingClientRect()
    expect(art.top).toBeGreaterThanOrEqual(text.getBoundingClientRect().top)
    expect(art.bottom).toBeLessThanOrEqual(text.getBoundingClientRect().bottom)
    await act(() => new Promise((done) => setTimeout(done, 1150)))
    expect(writes()).toEqual([])
  })

  it.each(['load', 'error', 'switch', 'leave', 'resize'] as const)(
    'only proves a trailing plate drawn for the current move (%s)',
    async (outcome) => {
      const text = await opened(true, 0, plate)
      const [image] = figures(text)
      await image.decode()
      const complete = vi.spyOn(image, 'complete', 'get')
      complete.mockReturnValue(false)
      expect(onScreen(text, image)).toBe(false)
      await pressed('PageDown')
      expect(onScreen(text, image)).toBe(true)
      await act(() => new Promise((done) => setTimeout(done, 1150)))
      expect(writes()).toEqual([
        expect.objectContaining({ edition: 'en', slot: 0 }),
      ])
      if (outcome === 'switch') await pressed(' ')
      if (outcome === 'leave') rerender(null)
      if (outcome === 'resize') {
        await page.viewport(800, 570)
        await settled()
      }
      await act(async () => {
        complete.mockRestore()
        if (outcome === 'error') {
          image.src = 'data:,'
          await expect(image.decode()).rejects.toThrow()
        } else {
          image.dispatchEvent(new Event('load'))
        }
      })
      await settled()
      rerender(null)
      await settled()
      expect(writes().filter((write) => write.end)).toEqual(
        outcome === 'load'
          ? [expect.objectContaining({ edition: 'en', slot: 0, end })]
          : [],
      )
      if (outcome === 'switch') {
        expect(writes().at(-1)).toEqual(
          expect.objectContaining({ edition: 'ja', slot: 0 }),
        )
      }
    },
  )

  it('restores the trailing illustration through layout without a write', async () => {
    const text = await opened(true, 0, plate, { end })
    const [image] = figures(text)
    await image.decode()
    await page.viewport(800, 570)
    await settled()
    expect(onScreen(text, image)).toBe(true)
    rerender(null)
    await settled()
    expect(writes()).toEqual([])
  })

  it('places a trailing plate while pending and observes only the painted image', async () => {
    const text = await opened(true, 0, {
      ...book,
      editions: {
        en: {
          ...book.editions.en,
          blocks: [
            { text: WORDS, heading: false, sentences: [[0, WORDS.length]] },
          ],
          figures: [{ before: 1, image: 0, alt: 'last plate', page: true }],
        },
      },
    })
    const figure = text.querySelector<HTMLElement>(
      '[data-page-image]',
    ) as HTMLElement
    const image = figures(text)[0]
    const screen = text.getBoundingClientRect()
    expect(figure.getBoundingClientRect().left).toBeGreaterThan(screen.right)
    expect(showsBookEnd(text, 'en')).toBe(false)

    await act(async () => {
      const source = `data:image/svg+xml,${encodeURIComponent(
        `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="400"><!-- ${addresses.run} --><rect width="80" height="400"/></svg>`,
      )}`
      image.src = source
      expect(image.complete).toBe(false)
      expect(placeBookEnd(text, 'en')).toBe(true)
      expect(onScreen(text, figure)).toBe(true)
      expect(showsBookEnd(text, 'en')).toBe(false)
      await image.decode()
      await new Promise((done) => requestAnimationFrame(done))
    })
    await act(async () => {
      text.dataset.upscale = 'true'
      await new Promise((done) => requestAnimationFrame(done))
    })
    const box = image.getBoundingClientRect()
    expect(box.width).toBeGreaterThan(400)
    expect(showsBookEnd(text, 'en')).toBe(true)
    expect(showsBookEnd(text, 'other-edition')).toBe(false)
    expect(placeBookEnd(text, 'other-edition')).toBe(false)

    // Scroll partway between pages: the image element's right side is
    // clipped, but the tall centred artwork is already fully on screen.
    await act(async () => {
      text.scrollLeft -= 150
      await new Promise((done) => requestAnimationFrame(done))
    })
    expect(image.getBoundingClientRect().right).toBeGreaterThan(screen.right)
    const paintedRight = box.left + (box.width + box.height / 5) / 2 + 150
    expect(paintedRight).toBeLessThan(screen.right)
    expect(showsBookEnd(text, 'en')).toBe(true)

    await act(async () => {
      image.src = 'data:,'
      await expect(image.decode()).rejects.toThrow()
    })
    expect(image.complete).toBe(true)
    expect(image.naturalWidth).toBe(0)
    expect(onScreen(text, figure)).toBe(true)
    expect(showsBookEnd(text, 'en')).toBe(false)
  })

  it('ends at the final inline image before trailing invisible controls', async () => {
    const words = `${WORDS}\u2063\u{e0001}`
    const text = await opened(false, 0, {
      ...book,
      editions: {
        en: {
          ...book.editions.en,
          blocks: [
            {
              text: words,
              heading: false,
              sentences: [[0, words.length]],
              marks: [
                {
                  kind: 'image',
                  start: WORDS.length,
                  end: WORDS.length,
                  image: 0,
                  alt: 'last inline image',
                },
              ],
            },
          ],
          figures: [],
        },
      },
    })
    const image = text.querySelector<HTMLImageElement>(
      '.book-inline-image',
    ) as HTMLImageElement
    await until(() => image.complete)
    expect(image.naturalHeight).toBeGreaterThan(0)
    const screen = text.getBoundingClientRect()
    const prose = text.querySelector('[data-text]') as HTMLElement
    expect(prose.getBoundingClientRect().bottom).toBeLessThan(screen.bottom)
    expect(onScreen(text, image)).toBe(true)
    expect(showsBookEnd(text, 'en')).toBe(true)
    const source = image.src
    await act(async () => {
      image.src = `data:image/png,${addresses.run}`
      expect(image.complete).toBe(false)
      expect(onScreen(text, image)).toBe(true)
      expect(showsBookEnd(text, 'en')).toBe(false)
      await expect(image.decode()).rejects.toThrow()
      image.src = source
      await image.decode()
    })
    await act(async () => {
      image.style.height = '900px'
      await new Promise((done) => requestAnimationFrame(done))
    })
    expect(onScreen(text, image)).toBe(true)
    expect(image.getBoundingClientRect().bottom).toBeGreaterThan(screen.bottom)
    expect(showsBookEnd(text, 'en')).toBe(false)

    await act(async () => {
      expect(placeBookEnd(text, 'en')).toBe(true)
      await new Promise((done) => requestAnimationFrame(done))
    })
    expect(
      Math.abs(image.getBoundingClientRect().bottom - screen.bottom),
    ).toBeLessThanOrEqual(1)
    expect(showsBookEnd(text, 'en')).toBe(true)
  })

  it('places a lazy trailing figure before it has a height when scrolled', async () => {
    const edition = book.editions.en
    const text = await opened(false, 0, {
      ...book,
      editions: {
        en: {
          ...edition,
          figures: [{ before: edition.blocks.length, image: 0, alt: '' }],
        },
      },
    })
    const image = figures(text)[0]
    const figure = image.closest('figure') as HTMLElement
    const screen = text.getBoundingClientRect()
    expect(figure.getBoundingClientRect().top).toBeGreaterThan(screen.bottom)
    expect(image.complete).toBe(false)
    expect(figure.getBoundingClientRect().height).toBe(0)

    await act(async () => {
      expect(placeBookEnd(text, 'en')).toBe(true)
      expect(figure.getBoundingClientRect().top).toBeLessThan(screen.bottom)
      expect(showsBookEnd(text, 'en')).toBe(false)
      await new Promise((done) => requestAnimationFrame(done))
    })
    expect(await until(() => image.naturalWidth > 0)).toBe(true)
    await act(async () => {
      expect(placeBookEnd(text, 'en')).toBe(true)
      await new Promise((done) => requestAnimationFrame(done))
    })
    expect(image.getBoundingClientRect().bottom).toBeLessThanOrEqual(
      screen.bottom + 1,
    )
    expect(showsBookEnd(text, 'en')).toBe(true)
  })
})
