import lateFont from '@fontsource/lora/files/lora-latin-400-normal.woff2?url'
import heldFont from '@fontsource/shippori-mincho-b1/files/shippori-mincho-b1-latin-600-normal.woff2?url'
import { act } from 'react'
import {
  afterAll,
  beforeAll,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from 'vitest'
import { commands } from 'vitest/browser'
import { BookReader } from '../src/BookReader'
import { resumeBlock, topBlock } from '../src/bookPages'
import '../src/index.css'
import { botchan } from './support/botchan'
import { rerender } from './support/mount'
import { LANDSCAPE, opened, settled } from './support/spreadReader'

/**
 * A font landing in a vertical book read scrolled, in every engine
 * (`IN_EVERY_ENGINE` in `vite.config.ts`): the text is laid out again, and
 * what an engine does with the scroll as it does so is its own.
 */

vi.mock('../src/Account', () => ({ Account: () => null }))

declare module 'vitest/browser' {
  interface BrowserCommands {
    keepIntercepting: () => Promise<void>
    stopIntercepting: () => Promise<void>
    holdShippori: () => Promise<void>
    releaseShipporiText: () => Promise<void>
    stopHoldingShippori: () => Promise<void>
  }
}

beforeAll(() => commands.keepIntercepting())
afterAll(() => commands.stopIntercepting())

// After every mount is torn down, since a reader saves its place as it goes,
// to the stubbed server rather than the real one.
afterAll(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
  localStorage.removeItem('taiyaku.prefs.book-text')
  vi.unstubAllGlobals()
})

const SLOT = 12

const openedVertically = () =>
  opened(
    LANDSCAPE,
    botchan(),
    { paged: false },
    { writingDirection: 'vertical' },
    { slot: SLOT },
  )

/** A face no text is set in, fetched and landed for real: the page is laid out again for any. */
async function faceLands() {
  const face = new FontFace('late', `url("${lateFont}")`)
  document.fonts.add(face)
  onTestFinished(() => {
    document.fonts.delete(face)
  })
  await act(() => face.load())
  await settled()
}

/** A bundled face, the text's own unless named, reported landed, now: WebKit sends no such event itself. */
function faceReported(family = 'Shippori Mincho B1') {
  const face = [...document.fonts].find((font) => font.family.includes(family))
  if (!face) throw new Error(`no bundled face of ${family}`)
  document.fonts.dispatchEvent(
    Object.assign(new Event('loadingdone'), { fontfaces: [face] }),
  )
}

/** A face no text is set in, kept loading until the function returned is called. */
async function faceHeld() {
  // An address of its own, as one already fetched comes from the cache, unheld.
  const url = `${heldFont}?held=${crypto.randomUUID()}`
  const face = new FontFace('held', `url("${url}")`)
  let loaded: Promise<FontFace> | undefined
  onTestFinished(async () => {
    await commands.stopHoldingShippori()
    await loaded
    document.fonts.delete(face)
  })
  await commands.holdShippori()
  document.fonts.add(face)
  loaded = face.load()
  return async () => {
    expect(document.fonts.status).toBe('loading')
    await act(async () => {
      await commands.releaseShipporiText()
      await loaded
      await document.fonts.ready
    })
    await settled()
  }
}

/** `text` moved `by` pixels, further on where that is below 0, and its scroll heard. */
async function moved(text: HTMLElement, by: number) {
  const heard = vi.fn()
  text.addEventListener('scroll', heard, { once: true })
  await act(async () => {
    text.scrollLeft += by
  })
  await settled()
  expect(heard).toHaveBeenCalledOnce()
}

const HANDS = ['wheel', 'touchstart', 'pointerdown', 'keydown']

/** The reader's hand, as the event a scroll by it follows: one the page's own handlers may stop. */
const handSeen = (type: string) =>
  act(async () => {
    document.body.dispatchEvent(new Event(type))
  })

/** The open reader taking no input, as while a volume is handed over, or taking it again. */
async function locked(inputLocked: boolean) {
  rerender(
    <div style={{ position: 'fixed', inset: 0 }}>
      <BookReader work="w" onLeave={() => {}} inputLocked={inputLocked} />
    </div>,
  )
  await settled()
}

/** The blocks saved by a reader that is then closed. */
async function savedOnLeaving(): Promise<number[]> {
  rerender(null)
  await settled()
  return vi
    .mocked(fetch)
    .mock.calls.filter(([, init]) => init?.method === 'PUT')
    .map(([, init]) => JSON.parse(String(init?.body)).slot)
}

describe('a font landing in vertical text, scrolled', () => {
  // The jump to the start that size containment brings in Firefox was seen only
  // in the app itself, so this holds the style and not the jump
  // (`docs/notes.md`, "A wheel that sent a vertical book to its start").
  it('fills its column with no size containment (O981)', async () => {
    const text = await openedVertically()
    const column = text.parentElement as HTMLElement
    expect(getComputedStyle(text).contain).toBe('none')
    expect(text.offsetWidth).toBe(column.clientWidth)
    expect(text.offsetHeight).toBe(column.clientHeight)
  })

  it('leaves the reader at the place the book opened at, and saves none', async () => {
    const text = await openedVertically()
    const left = text.scrollLeft
    expect(left).toBeLessThan(0)
    expect(topBlock(text)).toBe(SLOT)
    await faceLands()
    expect(text.scrollLeft).toBeCloseTo(left, 0)
    expect(topBlock(text)).toBe(SLOT)
    expect(await savedOnLeaving()).toEqual([])
  })

  it('keeps and saves a scroll by hand it lands ahead of the event of', async () => {
    const text = await openedVertically()
    let left = text.scrollLeft
    await act(async () => {
      text.scrollLeft -= 1.5 * text.clientWidth
      expect(text.scrollLeft).toBeLessThan(left - text.clientWidth)
      left = text.scrollLeft
      faceReported()
    })
    await settled()
    expect(text.scrollLeft).toBeCloseTo(left, 0)
    const slot = resumeBlock(text)
    expect(slot).toBeGreaterThan(SLOT)
    expect(await savedOnLeaving()).toEqual([slot])
  })

  // Chromium's scroll anchoring moves the text 3 px as some faces land (O984).
  it.each([1, -1, 3, -3])(
    'saves no place for a move of %i px as it loads, the text as long as before',
    async (by) => {
      const text = await openedVertically()
      const length = text.scrollWidth
      const lands = await faceHeld()
      await moved(text, by)
      expect(text.scrollWidth).toBe(length)
      await lands()
      expect(await savedOnLeaving()).toEqual([])
    },
  )

  it.each([
    ['Shippori Mincho B1', 1],
    ['Literata', 1],
    ['Shippori Mincho B1', 3],
  ])(
    'saves no place, the last of %s landed, for a move of %i px heard after it',
    async (family, by) => {
      const text = await openedVertically()
      expect(document.fonts.status).toBe('loaded')
      const left = text.scrollLeft
      const heard = vi.fn()
      text.addEventListener('scroll', heard, { once: true })
      await act(async () => {
        text.scrollLeft += by
        faceReported(family)
        expect(heard).not.toHaveBeenCalled()
      })
      await settled()
      expect(heard).toHaveBeenCalled()
      expect(text.scrollLeft).toBeCloseTo(left + by, 0)
      expect(await savedOnLeaving()).toEqual([])
    },
  )

  it('saves a scroll by hand of a pixel once none is loading', async () => {
    const text = await openedVertically()
    expect(document.fonts.status).toBe('loaded')
    await moved(text, -1)
    const slot = resumeBlock(text)
    expect(await savedOnLeaving()).toEqual([slot])
  })

  it.each(HANDS)(
    'saves a scroll by hand as it loads, however slow, after a %s',
    async (type) => {
      const text = await openedVertically()
      const left = text.scrollLeft
      const lands = await faceHeld()
      await handSeen(type)
      for (let i = 0; i < 2; i++) await moved(text, -1)
      expect(text.scrollLeft).toBeCloseTo(left - 2, 0)
      const slot = resumeBlock(text)
      await lands()
      expect(await savedOnLeaving()).toEqual([slot])
    },
  )

  it('saves no place for a move of 3 px as it loads, after a hand while the book took no input', async () => {
    const text = await openedVertically()
    await locked(true)
    for (const type of HANDS) await handSeen(type)
    await locked(false)
    const lands = await faceHeld()
    await moved(text, 3)
    await lands()
    expect(await savedOnLeaving()).toEqual([])
  })

  it('saves a slow scroll as it loads, after a hand from before the book took no input', async () => {
    const text = await openedVertically()
    await handSeen('wheel')
    await locked(true)
    await locked(false)
    const lands = await faceHeld()
    for (let i = 0; i < 2; i++) await moved(text, -1)
    const slot = resumeBlock(text)
    await lands()
    expect(await savedOnLeaving()).toEqual([slot])
  })

  // As assistive technology can scroll, with no event before it.
  it('saves a scroll of just over a line as it loads, with no hand seen', async () => {
    const text = await openedVertically()
    const lands = await faceHeld()
    const line = Number.parseFloat(getComputedStyle(text).lineHeight)
    await moved(text, -Math.ceil(line) - 1)
    const slot = resumeBlock(text)
    await lands()
    expect(await savedOnLeaving()).toEqual([slot])
  })
})
