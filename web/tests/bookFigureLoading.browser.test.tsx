import { act } from 'react'
import { afterAll, describe, expect, it, vi } from 'vitest'
import { cdp, page, userEvent } from 'vitest/browser'
import type { Book } from '../src/book'
import { BookReader } from '../src/BookReader'
import { type Anchor, shows, topOf } from '../src/bookPages'
import '../src/index.css'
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
 * (O332): as the reader nears each where the text scrolls, and every one as
 * the book opens where it is paged, since there a figure loading later moves
 * every page after it.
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
  tall = '',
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
      return Response.json({
        positions: [{ edition: 'en', slot, updated: 'now' }],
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
  it('are every one asked for as the book opens, those pages ahead included', async () => {
    const text = await opened(true, 0)
    expect(
      await until(() => figures(text).every((image) => image.complete)),
      'every figure loaded',
    ).toBe(true)
  })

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
    const legacy = await opened(true, saved.block, book, 'settled')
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
      const text = await opened(true, saved.block, payload, 'held')
      expect(await until(() => requestId !== undefined)).toBe(true)
      const heldRequest = requestId
      if (heldRequest === undefined)
        throw new Error('figure request was not held')
      expect(figures(text)[0].complete).toBe(false)
      await pressed('Tab')
      const expectSavedPage = () => {
        expect(shows(text, saved)).toBe(true)
        expect(topOf(text)).toEqual(legacyTop)
        expect(readout(text)).toBe(legacyPage)
        expect(box(text)).toEqual(fitted)
      }
      expectSavedPage()
      await act(async () => {
        await session.send('Fetch.fulfillRequest', {
          requestId: heldRequest,
          responseCode: 200,
          responseHeaders: [{ name: 'Content-Type', value: 'image/svg+xml' }],
          body: btoa(addresses.tallImage),
        })
      })
      expect(await until(() => figures(text)[0].naturalWidth === 400)).toBe(
        true,
      )
      await settled()
      expectSavedPage()

      await act(() => userEvent.keyboard('{PageDown}'))
      await settled()
      expect(readout(text)).toBe(nextPage)
      expect(topOf(text)).toEqual(nextTop)
    } finally {
      await session.send('Fetch.disable')
      session.off('Fetch.requestPaused', paused)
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
