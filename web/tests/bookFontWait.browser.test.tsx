import { act } from 'react'
import { afterEach, expect, it, vi } from 'vitest'
import { page } from 'vitest/browser'
import type { Book } from '../src/book'
import { FONT_WAIT_MS } from '../src/bookFonts'
import { BookReader } from '../src/BookReader'
import '../src/index.css'
import { saveBookLayout } from './support/bookLayout'
import { mount, rerender } from './support/mount'

/**
 * A book opened while its fonts are still coming: in pages its text waits for
 * them, a while, since Firefox lays the whole of it out again for each that
 * lands later (O1075).
 */

vi.mock('../src/Account', () => ({ Account: () => null }))

const edition = (label: string, word: string) => ({
  label,
  language: 'en',
  blocks: Array.from({ length: 20 }, (_, i) => {
    const text = `${word} ${i}. ${`${word} `.repeat(40)}`
    return { text, heading: false, sentences: [[0, text.length]] }
  }),
})

const book = (word: string) =>
  ({
    title: word,
    hub: 'en',
    editions: { en: edition('English', word), fr: edition('French', 'été') },
    alignments: [
      {
        to: 'fr',
        links: Array.from({ length: 20 }, (_, i) => [i, i + 1, i, i + 1]),
      },
    ],
  }) as unknown as Book

afterEach(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
  vi.unstubAllGlobals()
  vi.restoreAllMocks()
})

/** Every font held until `land` is called, for those asked for from the `from`th on, and what was asked for. */
function fontsHeld() {
  const held: (() => void)[] = []
  const load = vi
    .spyOn(document.fonts, 'load')
    .mockImplementation(() => new Promise((done) => held.push(() => done([]))))
  const land = (from = 0) => {
    for (const one of held.slice(from)) one()
  }
  return { land, load }
}

const reader = (work: string) => (
  <div style={{ position: 'fixed', inset: 0 }}>
    <BookReader work={work} onLeave={() => {}} />
  </div>
)

async function opening(layout: object): Promise<HTMLElement> {
  await page.viewport(1000, 700)
  saveBookLayout(layout)
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string, init?: RequestInit) => {
      if (url === '/api/works/w/book') return Response.json(book('first'))
      if (url === '/api/works/x/book') return Response.json(book('second'))
      if (url.endsWith('/notes')) {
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
  return mount(reader('w'))
}

const pass = (ms: number) =>
  act(() => new Promise((done) => setTimeout(done, ms)))

const drawn = (host: HTMLElement) => host.querySelector('[data-block]') !== null

/** Waits until `load` has been asked for a font, which the book's data comes before. */
async function asked(load: ReturnType<typeof fontsHeld>['load']) {
  for (let i = 0; i < 100 && load.mock.calls.length === 0; i++) await pass(10)
  expect(load).toHaveBeenCalled()
}

it('draws a book in pages once its fonts land', async () => {
  const { land, load } = fontsHeld()
  const host = await opening({ paged: true })
  await asked(load)
  await pass(300)
  expect(drawn(host)).toBe(false)
  land()
  await pass(50)
  expect(drawn(host)).toBe(true)
})

it('draws a book in pages at the limit when a font never lands', async () => {
  const { load } = fontsHeld()
  const host = await opening({ paged: true })
  await asked(load)
  await pass(FONT_WAIT_MS - 500)
  expect(drawn(host)).toBe(false)
  await pass(1000)
  expect(drawn(host)).toBe(true)
})

it('draws a scrolled book without waiting', async () => {
  const { load } = fontsHeld()
  const host = await opening({ paged: false })
  await asked(load)
  await pass(50)
  expect(drawn(host)).toBe(true)
})

it('asks for the fonts of each edition a compared book opens on', async () => {
  const { load } = fontsHeld()
  await opening({ paged: true, mode: 'compare' })
  await asked(load)
  expect(
    load.mock.calls.some(
      ([font, text]) => font.includes('Lora') && text?.includes('é'),
    ),
  ).toBe(true)
})

it('draws and saves nothing of a book left while it waits', async () => {
  const { land, load } = fontsHeld()
  const host = await opening({ paged: true })
  await asked(load)
  const before = load.mock.calls.length
  rerender(reader('x'))
  for (let i = 0; i < 100 && load.mock.calls.length === before; i++) {
    await pass(10)
  }
  // The book left is the last to have its fonts.
  land(before)
  await pass(100)
  expect(host.querySelector('[data-block]')?.textContent).toContain('second')
  land()
  await pass(100)
  expect(host.querySelector('[data-block]')?.textContent).toContain('second')
  rerender(null)
  await pass(50)
  expect(
    vi
      .mocked(fetch)
      .mock.calls.filter(
        ([url, init]) =>
          init?.method === 'PUT' && String(url).includes('/works/w/'),
      ),
  ).toEqual([])
})
