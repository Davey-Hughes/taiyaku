import { afterEach, describe, expect, it, vi } from 'vitest'
import type { Block, Edition, Mark } from '../src/book'
import {
  chromeRequests,
  FONT_WAIT_MS,
  fontRequests,
  fontsReady,
  type OpeningLayout,
  openingRequests,
} from '../src/bookFonts'

/** The fonts a book's text is set in, asked for before it is drawn in pages. */

const block = (text: string, more: Partial<Block> = {}): Block => ({
  text,
  heading: false,
  sentences: [[0, text.length]],
  ...more,
})

const edition = (...blocks: Block[]): Edition => ({
  label: 'English',
  language: 'en',
  blocks,
})

const mark = (kind: 'italic' | 'bold', start: number, end: number): Mark => ({
  kind,
  start,
  end,
})

/** Each font asked for, with its characters in order, but the space each has. */
const asked = (...of: Parameters<typeof fontRequests>) =>
  Object.fromEntries(
    fontRequests(...of).map(({ font, text }) => [
      font,
      [...text].sort().join('').trim(),
    ]),
  )

const LORA = '"Lora", serif'
const TITLE = '"Shippori Mincho B1", serif'

afterEach(() => {
  vi.useRealTimers()
  vi.unstubAllGlobals()
})

describe('fontRequests', () => {
  it('asks once for each character of the plain text', () => {
    expect(asked(LORA, [edition(block('abba'), block('cab'))], false)).toEqual({
      '400 16px "Lora", serif': 'abc',
    })
  })

  it('asks for a heading in the title face, in bold', () => {
    expect(
      asked(LORA, [edition(block('ab', { heading: true }), block('c'))], false),
    ).toEqual({
      [`700 16px ${TITLE}`]: 'ab',
      '400 16px "Lora", serif': 'c',
    })
  })

  it('asks for a translation’s heading in the title face, not in bold', () => {
    const under = [edition(block('xy', { heading: true }), block('z'))]
    expect(asked(LORA, [edition(block('a'))], false, under)).toEqual({
      '400 16px "Lora", serif': 'az',
      [`400 16px ${TITLE}`]: 'xy',
    })
  })

  it('asks for a space in each font, which Firefox measures every line by', () => {
    const requests = fontRequests(
      LORA,
      [edition(block('字'), block('題', { heading: true }))],
      false,
    )
    expect(requests).toHaveLength(2)
    for (const { text } of requests) expect(text).toContain(' ')
  })

  it('asks for a marked run in its own style, and for both where two marks cross', () => {
    expect(
      asked(
        LORA,
        [
          edition(
            block('abcdefgh', {
              marks: [mark('italic', 1, 5), mark('bold', 3, 7)],
            }),
          ),
        ],
        false,
      ),
    ).toEqual({
      '400 16px "Lora", serif': 'ah',
      'italic 400 16px "Lora", serif': 'bc',
      'italic 700 16px "Lora", serif': 'de',
      '700 16px "Lora", serif': 'fg',
    })
  })

  it('asks for the readings only where they are drawn', () => {
    const read = [
      edition(
        block('漢字', {
          marks: [{ kind: 'ruby', start: 0, end: 2, reading: 'かな' }],
        }),
      ),
    ]
    expect(asked(LORA, read, false)).toEqual({
      '400 16px "Lora", serif': '字漢',
    })
    expect(asked(LORA, read, true)).toEqual({
      '400 16px "Lora", serif': 'かな字漢',
    })
  })

  it('asks for the digits of a printed line number', () => {
    expect(asked(LORA, [edition(block('a', { line: 120 }))], false)).toEqual({
      '400 16px "Lora", serif': '012a',
    })
  })

  it('asks for the characters of every edition drawn', () => {
    expect(
      asked(LORA, [edition(block('ab')), edition(block('bc'))], false),
    ).toEqual({ '400 16px "Lora", serif': 'abc' })
  })

  it("asks for the headings alone in the book's own typeface, which no bundled font sets", () => {
    const read = [edition(block('ab'), block('c', { heading: true }))]
    expect(asked(null, read, false)).toEqual({ [`700 16px ${TITLE}`]: 'c' })
  })

  it('keeps a character of two code units whole', () => {
    expect(asked(LORA, [edition(block('𠮟𠮟'))], false)).toEqual({
      '400 16px "Lora", serif': '𠮟',
    })
  })
})

describe('chromeRequests', () => {
  it("asks for the bars' fonts, with the title and the editions' names", () => {
    const requests = chromeRequests({
      title: '坊',
      hub: 'en',
      editions: { en: { ...edition(block('a')), label: '英' } },
      alignments: [],
    })
    expect(requests.map(({ font }) => font)).toEqual([
      '400 14px "Zen Kaku Gothic New"',
      '500 14px "Zen Kaku Gothic New"',
      '700 14px "Zen Kaku Gothic New"',
      '600 16px "Shippori Mincho B1"',
      '700 16px "Shippori Mincho B1"',
    ])
    expect(requests[0].text).toContain('坊')
    expect(requests[0].text).toContain('英')
    expect(requests[3].text).toContain('坊')
  })
})

describe('openingRequests', () => {
  const japanese = {
    ...edition(block('坊')),
    language: 'ja',
    page_progression_direction: 'rtl' as const,
  }
  const book = {
    title: 'T',
    hub: 'en',
    editions: {
      en: edition(block('ab')),
      fr: edition(block('é')),
      ja: japanese,
    },
    alignments: [],
  }
  const reading: OpeningLayout = {
    mode: 'scroll',
    others: [],
    typeface: 'lora',
    writingDirection: 'auto',
    furigana: false,
  }
  /** The text's own requests, after the bars'. */
  const text = (key: string, layout: Partial<OpeningLayout> = {}) =>
    openingRequests(book, key, { ...reading, ...layout })
      .slice(chromeRequests(book).length)
      .map(({ font, text }) => ({ font, text: text.replace(' ', '') }))

  it("asks for the bars' fonts and the read edition's", () => {
    expect(openingRequests(book, 'en', reading)).toEqual(
      expect.arrayContaining(chromeRequests(book)),
    )
    expect(text('en')).toEqual([
      { font: '400 16px "Lora", Georgia, serif', text: 'ab' },
    ])
  })

  it('asks for the Japanese face where the text is set vertically, and only there', () => {
    const vertical = '400 16px "Lora", "Shippori Mincho B1", Georgia, serif'
    expect(text('ja')).toEqual([{ font: vertical, text: '坊' }])
    expect(text('ja', { writingDirection: 'horizontal' })).toEqual([
      { font: '400 16px "Lora", Georgia, serif', text: '坊' },
    ])
  })

  it('asks for every compared edition, set horizontally', () => {
    expect(text('ja', { mode: 'compare', others: ['fr'] })).toEqual([
      { font: '400 16px "Lora", Georgia, serif', text: '坊é' },
    ])
  })

  it('asks for the translation between the lines too', () => {
    expect(text('en', { mode: 'interlinear' })).toEqual([
      { font: '400 16px "Lora", Georgia, serif', text: 'abé' },
    ])
  })
})

describe('fontsReady', () => {
  const two = [
    { font: '400 16px a', text: 'x' },
    { font: '700 16px a', text: 'y' },
  ]

  /** Whether `waited` has settled, once what is already due has run. */
  async function settled(waited: Promise<void>) {
    let done = false
    void waited.then(() => {
      done = true
    })
    await vi.advanceTimersByTimeAsync(0)
    return () => done
  }

  it('waits for the last font, each asked for with its own text', async () => {
    vi.useFakeTimers()
    const land: (() => void)[] = []
    const load = vi.fn(
      () => new Promise<FontFace[]>((done) => land.push(() => done([]))),
    )
    vi.stubGlobal('document', { fonts: { load } })
    const done = await settled(fontsReady(two))
    expect(load.mock.calls).toEqual([
      ['400 16px a', 'x'],
      ['700 16px a', 'y'],
    ])
    land[0]()
    await vi.advanceTimersByTimeAsync(0)
    expect(done()).toBe(false)
    land[1]()
    await vi.advanceTimersByTimeAsync(0)
    expect(done()).toBe(true)
  })

  it('does not wait on a font that fails', async () => {
    vi.useFakeTimers()
    const load = vi.fn(() => Promise.reject(new Error('no network')))
    vi.stubGlobal('document', { fonts: { load } })
    const done = await settled(fontsReady(two))
    expect(done()).toBe(true)
  })

  it('stops waiting at the limit for a font that never answers', async () => {
    vi.useFakeTimers()
    vi.stubGlobal('document', {
      fonts: { load: () => new Promise(() => {}) },
    })
    const done = await settled(fontsReady(two))
    await vi.advanceTimersByTimeAsync(FONT_WAIT_MS - 1)
    expect(done()).toBe(false)
    await vi.advanceTimersByTimeAsync(1)
    expect(done()).toBe(true)
    expect(FONT_WAIT_MS).toBe(2000)
  })

  it('waits for nothing where the browser cannot load a font by name', async () => {
    vi.useFakeTimers()
    vi.stubGlobal('document', {})
    const done = await settled(fontsReady(two))
    expect(done()).toBe(true)
  })
})
