/**
 * A book reader opened on two pages in a window of a set size, and driven
 * as a reader drives it: turned by a key heard on the window or pressed for
 * real, switched by a real click, its window resized, its pictures loaded;
 * and what it then shows, read off the screen: the spread, the end of the
 * book, the readout.
 * Shared by the two-page test files, horizontal and vertical, so they open,
 * turn and read a book the same way.
 */
import { act } from 'react'
import { expect, vi } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import type { Book } from '../../src/book'
import { BookReader } from '../../src/BookReader'
import { pageImages } from './botchan'
import { mount } from './mount'
import { facing } from './spreads'

export interface View {
  name: string
  width: number
  height: number
}

/** An iPad held landscape. */
export const LANDSCAPE: View = { name: '1180 by 820', width: 1180, height: 820 }
/** An iPad held upright, where the spread is capped at the window's width. */
export const PORTRAIT: View = { name: '820 by 1180', width: 820, height: 1180 }
/** A desktop window wider than a spread of the usual measure. */
export const DESKTOP: View = { name: '1440 by 900', width: 1440, height: 900 }
export const VIEWS = [LANDSCAPE, PORTRAIT, DESKTOP]

/** Paged, two pages side by side. */
export const SPREAD = { paged: true, twoPages: true }

/**
 * The server's answers to a reader saved on `edition` of `sent` at block
 * `slot`, or never opened where `fresh`, holding `notes`.
 */
function served(
  sent: Book,
  edition: string,
  slot: number,
  fresh: boolean,
  notes: object[],
) {
  return vi.fn(async (url: string, init?: RequestInit) => {
    if (url === '/api/works/w/book') return Response.json(sent)
    if (url.startsWith('/api/dictionary/')) {
      return new Response(null, { status: 404 })
    }
    if (url === '/api/works/w/notes') {
      return Response.json({ work: 'w', notes }, { headers: { etag: '"n"' } })
    }
    if (init?.method === 'PUT') return new Response(null, { status: 204 })
    return Response.json({
      positions: fresh ? [] : [{ edition, slot, updated: 'now' }],
    })
  })
}

/**
 * The reader filling a `view`-sized window on `edition` of `sent` (its hub
 * unless named) at block `slot`, or opened for the first time where
 * `fresh`, set by `layout` and `typeset`, with `notes`; its `.book-text`.
 */
export async function opened(
  view: View,
  sent: Book,
  layout: object,
  typeset: object,
  {
    slot = 0,
    edition = sent.hub,
    fresh = false,
    notes = [],
  }: {
    slot?: number
    edition?: string
    fresh?: boolean
    notes?: object[]
  } = {},
): Promise<HTMLElement> {
  await page.viewport(view.width, view.height)
  await settled()
  localStorage.setItem('taiyaku.prefs.book-layout', JSON.stringify(layout))
  localStorage.setItem('taiyaku.prefs.book-text', JSON.stringify(typeset))
  vi.stubGlobal('fetch', served(sent, edition, slot, fresh, notes))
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
  await act(() => document.fonts.ready)
  await settled()
  return host.querySelector('.book-text') as HTMLElement
}

/** Three frames inside `act`, for what a placing sent to be drawn and the scroll it sent to be heard. */
export async function settled() {
  for (let i = 0; i < 3; i++) {
    await act(() => new Promise((done) => requestAnimationFrame(done)))
  }
}

/** `key` pressed as the reader hears it, on the window, and what it moved settled. */
export async function pressed(key: string) {
  await act(async () => {
    window.dispatchEvent(
      new KeyboardEvent('keydown', { key, cancelable: true }),
    )
  })
  await settled()
}

/**
 * Focus in the test's frame, so a real key reaches it: one sent before
 * anything in the frame has had focus goes to the frame.
 */
export function focusFrame() {
  const stop = document.createElement('button')
  document.body.append(stop)
  stop.focus()
  stop.remove()
}

/** `key` pressed for real, by the browser's own input, and what it moved settled. */
export async function typed(key: string) {
  await act(async () => {
    await userEvent.keyboard(`{${key}}`)
  })
  await settled()
}

/** `input` sent for real, outside `act` as a reader's is, then a few frames for what it changed. */
export async function forReal(input: () => Promise<unknown>) {
  const global = globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }
  global.IS_REACT_ACT_ENVIRONMENT = false
  try {
    await input()
    for (let i = 0; i < 5; i++) {
      await new Promise((done) => requestAnimationFrame(done))
    }
  } finally {
    global.IS_REACT_ACT_ENVIRONMENT = true
  }
  await settled()
}

/** A real click on `target`, outside `act`. */
export const clickedForReal = (target: Element) =>
  forReal(() => userEvent.click(target))

/**
 * The window resized to `view`, in `act`, as the reader sets state when
 * its window resizes, and what that moved settled.
 */
export async function resized(view: View) {
  await act(async () => {
    await page.viewport(view.width, view.height)
  })
  await settled()
}

/** The window resized to `view` for real, outside `act`, as a reader's window is. */
export const resizedForReal = (view: View) =>
  forReal(() => page.viewport(view.width, view.height))

/**
 * The top bar's layout button `name` clicked for real, the bars shown for it
 * by Tab first and hidden again after.
 */
export async function layoutClicked(name: string) {
  await pressed('Tab')
  const button = [
    ...document.querySelectorAll('[aria-label="Layout"] button'),
  ].find((b) => b.textContent === name)
  if (!button) throw new Error(`no layout button named ${name}`)
  await clickedForReal(button)
  await pressed('Escape')
}

/**
 * Two pages switched off and on again by real clicks on the switch, outside
 * `act`, which hides a transition's races, over three rounds: after each
 * click, that it took, then `held` asked of the layout it set, told which
 * that is and the round.
 */
export async function switchedOffAndOn(
  text: HTMLElement,
  held: (spread: boolean, what: string) => unknown,
) {
  for (let round = 1; round <= 3; round++) {
    for (const spread of [false, true]) {
      await layoutClicked('Two pages')
      const what = `${spread ? 'two pages' : 'one page'}, round ${round}`
      expect(text.matches('[data-spread]'), what).toBe(spread)
      await held(spread, what)
    }
  }
}

/** Every image in `text` decoded, and what loading them moved settled. */
export async function imagesDecoded(text: HTMLElement) {
  await act(async () => {
    await Promise.all(
      [...text.querySelectorAll('img')].map((image) => image.decode()),
    )
  })
  await settled()
}

/** A real PNG `width` by `height` px, as a `data:` address. */
export function png(width: number, height: number): string {
  const canvas = document.createElement('canvas')
  canvas.width = width
  canvas.height = height
  const pen = canvas.getContext('2d') as CanvasRenderingContext2D
  pen.fillStyle = '#888'
  pen.fillRect(0, 0, width, height)
  return canvas.toDataURL('image/png')
}

/** That `text` shows spread `spread`, from 0, to within a pixel (`snap` in `spreads.ts`). */
export function expectSpread(text: HTMLElement, spread: number, what: string) {
  expect(
    Math.abs(Math.abs(text.scrollLeft) - spread * text.clientWidth),
    `${what}: scrolled ${text.scrollLeft}, a spread ${text.clientWidth}`,
  ).toBeLessThan(1)
}

/**
 * A book's end, as `pageImages` makes it: the pages each spread shows from
 * the first to the last, by `facing`.
 */
export interface End {
  name: string
  /** The book, in `language` where given. */
  sent: (language?: string) => Book
  textPage: number
  spreads: [string, string][]
}

export const ENDS: End[] = [
  {
    name: 'five pages',
    sent: (language) => pageImages(5, { language }),
    textPage: 1,
    spreads: [
      ['page 1', 'page 2'],
      ['page 3', 'page 4'],
      ['page 5', ''],
    ],
  },
  {
    name: 'six pages',
    sent: (language) => pageImages(6, { language }),
    textPage: 1,
    spreads: [
      ['page 1', 'page 2'],
      ['page 3', 'page 4'],
      ['page 5', 'page 6'],
    ],
  },
  {
    name: 'four pages from a cover',
    sent: (language) => pageImages(4, { cover: true, language }),
    textPage: 2,
    spreads: [
      ['', 'page 1'],
      ['page 2', 'page 3'],
      ['page 4', ''],
    ],
  },
  {
    name: 'five pages from a cover',
    sent: (language) => pageImages(5, { cover: true, language }),
    textPage: 2,
    spreads: [
      ['', 'page 1'],
      ['page 2', 'page 3'],
      ['page 4', 'page 5'],
    ],
  },
]

/**
 * `end`'s spreads turned through from the first: each shows its pages, the
 * last lands exactly a spread's width per spread on, and a turn past it
 * moves nothing.
 */
export async function endsRight(text: HTMLElement, end: End) {
  for (let i = 0; i < end.spreads.length; i++) await pressed('PageUp')
  expect(Math.abs(text.scrollLeft), 'the first spread').toBe(0)
  const shown = [facing(text, end.textPage)]
  for (let i = 1; i < end.spreads.length; i++) {
    await pressed('PageDown')
    shown.push(facing(text, end.textPage))
  }
  expect(shown).toEqual(end.spreads)
  const last = end.spreads.length - 1
  expectSpread(text, last, 'the last spread')
  const there = text.scrollLeft
  await pressed('PageDown')
  expect(text.scrollLeft, 'a turn past the last spread').toBe(there)
  expect(facing(text, end.textPage), 'a turn past the last spread').toEqual(
    end.spreads[last],
  )
}

/**
 * The readout's counts of pages where `text` is: in the book, then in the
 * chapter where it has one. The bars are shown for it by Tab first.
 */
export async function pagesRead(text: HTMLElement): Promise<string[]> {
  const reader = text.closest('.book-reader')
  if (!reader?.querySelector('.reader-readout')) await pressed('Tab')
  const row = reader?.querySelector('.reader-readout span')?.textContent
  return row?.match(/pages? \d+(?:–\d+)? of \d+/g) ?? []
}
