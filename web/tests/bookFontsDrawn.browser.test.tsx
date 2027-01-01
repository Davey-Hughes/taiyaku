import { act } from 'react'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { page } from 'vitest/browser'
import { BookReader } from '../src/BookReader'
import '../src/index.css'
import { saveBookLayout } from './support/bookLayout'
import { mount } from './support/mount'

/**
 * The fonts a paged book waits for (`bookFonts.ts`) against those its page is
 * then drawn in, as the stylesheets set them: one drawn in and not asked for
 * lands late, and Firefox lays the book out again for it (O1075).
 */

vi.mock('../src/Account', () => ({ Account: () => null }))

interface Said {
  text: string
  heading?: boolean
  marks?: object[]
}

const edition = (label: string, language: string, said: Said[]) => ({
  label,
  language,
  blocks: said.map(({ text, heading = false, marks }) => ({
    text,
    heading,
    sentences: [[0, text.length]],
    marks,
  })),
})

const english = edition('English', 'en', [
  { text: 'Chapter One', heading: true },
  {
    text: 'Plain then italic then bold.',
    marks: [
      { kind: 'italic', start: 11, end: 17 },
      { kind: 'bold', start: 23, end: 27 },
    ],
  },
])

const japanese = edition('Japanese', 'ja', [
  { text: '第一章', heading: true },
  {
    text: '坊っちゃんは走る。',
    marks: [{ kind: 'ruby', start: 0, end: 1, reading: 'ぼう' }],
  },
])

const both = [
  [0, 1, 0, 1],
  [1, 2, 1, 2],
]

const book = (hub: 'en' | 'ja') => ({
  title: 'Novel',
  hub,
  editions: { en: english, ja: japanese },
  alignments: [
    { to: hub === 'en' ? 'ja' : 'en', links: both, sentences: both, pins: [] },
  ],
})

afterEach(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
  localStorage.removeItem('taiyaku.prefs.book-text')
  vi.unstubAllGlobals()
  vi.restoreAllMocks()
})

const plain = (families: string) => families.replaceAll(/["']/g, '')

/** Every character drawn in a bundled face that was in no request for it, by font. */
async function drawnUnasked(
  hub: 'en' | 'ja',
  layout: object,
  typeset: object,
): Promise<{ checked: number; unasked: string[] }> {
  await page.viewport(1000, 700)
  saveBookLayout({ paged: true, ...layout })
  localStorage.setItem('taiyaku.prefs.book-text', JSON.stringify(typeset))
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string, init?: RequestInit) => {
      if (url === '/api/works/w/book') return Response.json(book(hub))
      if (url.endsWith('/notes')) {
        return Response.json(
          { work: 'w', notes: [] },
          { headers: { etag: '"n"' } },
        )
      }
      if (init?.method === 'PUT') return new Response(null, { status: 204 })
      return Response.json({ positions: [] })
    }),
  )
  const load = vi.spyOn(document.fonts, 'load').mockResolvedValue([])
  const host = mount(
    <div style={{ position: 'fixed', inset: 0 }}>
      <BookReader work="w" onLeave={() => {}} />
    </div>,
  )
  for (let i = 0; i < 100 && !host.querySelector('[data-block]'); i++) {
    await act(() => new Promise((done) => setTimeout(done, 10)))
  }
  const asked = new Map<string, string>()
  for (const [font, text = ''] of load.mock.calls) {
    asked.set(plain(font), (asked.get(plain(font)) ?? '') + text)
  }
  const bundled = new Set([...document.fonts].map((f) => plain(f.family)))
  let checked = 0
  const unasked: string[] = []
  const words = document.createTreeWalker(
    host.querySelector('.book-text') as HTMLElement,
    NodeFilter.SHOW_TEXT,
  )
  while (words.nextNode()) {
    const style = getComputedStyle(words.currentNode.parentElement as Element)
    const families = plain(style.fontFamily)
    if (!families.split(', ').some((family) => bundled.has(family))) continue
    const font = `${style.fontStyle === 'italic' ? 'italic ' : ''}${
      Number(style.fontWeight) >= 600 ? 700 : 400
    } 16px ${families}`
    const text = asked.get(font) ?? ''
    for (const character of words.currentNode.textContent ?? '') {
      checked += 1
      if (!text.includes(character)) unasked.push(`${character} in ${font}`)
    }
  }
  return { checked, unasked }
}

describe('a book in pages is drawn in no font it did not ask for', () => {
  const upright = { writingDirection: 'vertical' }
  it.each([
    ['English', 'en', {}, {}],
    ['English, in its own typeface', 'en', {}, { typeface: 'publisher' }],
    ['Japanese, horizontal', 'ja', {}, { writingDirection: 'horizontal' }],
    ['Japanese, vertical', 'ja', {}, upright],
    [
      'Japanese, vertical in Inter',
      'ja',
      {},
      { ...upright, typeface: 'inter' },
    ],
    ['compared', 'en', { mode: 'compare' }, {}],
    ['interlinear', 'en', { mode: 'interlinear' }, {}],
    ['interlinear, from Japanese', 'ja', { mode: 'interlinear' }, {}],
  ] as const)('%s', async (_name, hub, layout, typeset) => {
    const { checked, unasked } = await drawnUnasked(hub, layout, typeset)
    expect(checked).toBeGreaterThan(0)
    expect(unasked).toEqual([])
  })
})
