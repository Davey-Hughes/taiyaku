import lateFont from '@fontsource/lora/files/lora-latin-400-normal.woff2?url'
import { act } from 'react'
import { afterAll, describe, expect, it, onTestFinished, vi } from 'vitest'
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

/** The text's own face reported landed, now: WebKit sends no such event itself. */
function faceReported() {
  const face = [...document.fonts].find((font) =>
    font.family.includes('Shippori Mincho B1'),
  )
  if (!face) throw new Error('no bundled face of Shippori Mincho B1')
  document.fonts.dispatchEvent(
    Object.assign(new Event('loadingdone'), { fontfaces: [face] }),
  )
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
})
