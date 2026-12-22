import { act, Profiler, type ProfilerOnRenderCallback } from 'react'
import { afterAll, describe, expect, it, vi } from 'vitest'
import { page } from 'vitest/browser'
import { BookReader } from '../src/BookReader'
import '../src/index.css'
import { fontsLanded } from './support/fonts'
import { mount } from './support/mount'

vi.mock('../src/Account', () => ({ Account: () => null }))

/**
 * How many times the reader is drawn again before the browser paints, as a
 * switch lays the book out afresh: each `nested-update` commit is one, set
 * off by a `useLayoutEffect` and run before the frame it belongs to.
 * Counted in Chromium, where the book is really laid out, so the pages a
 * placing counts change as they do for a reader.
 */

const WORDS =
  'It was a bright cold day in April, and the clocks were striking thirteen. '

const book = {
  title: 'Paged',
  hub: 'en',
  editions: {
    en: {
      label: 'English',
      language: 'en',
      blocks: Array.from({ length: 30 }, (_, i) => {
        const text = `Block ${i}. ${WORDS.repeat(9 + (i % 5))}`
        return { text, heading: false, sentences: [[0, text.length]] }
      }),
    },
  },
  alignments: [],
}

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

/** The reader, paged, open on block 5, and the kind of every commit it makes from here on. */
async function pagedOpen(): Promise<string[]> {
  await page.viewport(1000, 700)
  localStorage.setItem(
    'taiyaku.prefs.book-layout',
    JSON.stringify({ paged: true, twoPages: false }),
  )
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string, init?: RequestInit) => {
      if (url === '/api/works/w/book') return Response.json(book)
      if (url === '/api/works/w/notes') {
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
  const commits: string[] = []
  const counted: ProfilerOnRenderCallback = (_id, phase) => {
    commits.push(phase)
  }
  const host = mount(
    <div style={{ position: 'fixed', inset: 0 }}>
      <Profiler id="reader" onRender={counted}>
        <BookReader work="w" onLeave={() => {}} />
      </Profiler>
    </div>,
  )
  for (let i = 0; i < 100 && !host.querySelector('[data-block="5"]'); i++) {
    await act(() => new Promise((done) => setTimeout(done, 10)))
  }
  // A late font's placing is a `nested-update` too, and none a switch asks for.
  await fontsLanded()
  commits.length = 0
  return commits
}

describe('the book laid out again by a switch', () => {
  // Two pages switched by key places the reader in the switch's own commit,
  // as a setting does: placed from the layout effect after it instead, the
  // reader is drawn once more before the frame, for a place known before.
  it('draws the reader again before the frame only for the pages it counts, two pages switched by key', async () => {
    const commits = await pagedOpen()
    await act(async () => {
      window.dispatchEvent(
        new KeyboardEvent('keydown', { key: 'F', cancelable: true }),
      )
    })
    await settled()
    expect(
      document.querySelector('.book-text')?.hasAttribute('data-spread'),
    ).toBe(true)
    expect(commits.filter((phase) => phase === 'nested-update')).toHaveLength(1)
  })
})
