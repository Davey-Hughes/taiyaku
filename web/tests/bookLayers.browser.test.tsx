import { afterAll, describe, expect, it, vi } from 'vitest'
import '../src/index.css'
import type { Block, Book, Edition, Link } from '../src/book'
import { LAYERS, PICTURES } from './support/bookLayers'
import { LANDSCAPE, opened, SPREAD, type View } from './support/spreadReader'

/**
 * An open paged book positions no item but a block with a note's dot, and
 * makes no item a layer (`support/bookLayers.ts` says why), read from what
 * Chromium computes, so a rule the stylesheets' guard cannot read
 * (`styles/bookLayers.css.test.ts`), an inline style or a selector it does
 * not reach, is caught here.
 */

vi.mock('../src/book', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/book')>()),
  bookImageUrl: () => 'data:,',
}))

// After every mount is torn down, since a reader saves its place as it goes,
// to the stubbed server rather than the real one.
afterAll(() => {
  localStorage.removeItem('taiyaku.prefs.book-layout')
  localStorage.removeItem('taiyaku.prefs.book-text')
  vi.unstubAllGlobals()
})

/** A phone held upright. */
const PHONE: View = { name: '390 by 844', width: 390, height: 844 }
/** A phone held sideways, where a vertical page is short and wide. */
const SIDEWAYS: View = { name: '568 by 320', width: 568, height: 320 }

const WORDS = {
  en: {
    heading: 'Chapter One',
    words:
      'It was a bright cold day in April, and the clocks were striking thirteen. ',
    lines: [
      'Of Man’s first disobedience, and the fruit',
      'Of that forbidden tree whose mortal taste',
      'Brought death into the World, and all our woe,',
    ],
  },
  fr: {
    heading: 'Chapitre un',
    words:
      'Il faisait beau et froid en avril, et les horloges sonnaient treize heures. ',
    lines: [
      'De la première désobéissance de l’homme',
      'Et du fruit de cet arbre défendu',
      'Qui apporta la mort dans le monde',
    ],
  },
  ja: {
    heading: '第一章',
    words: '吾輩は猫である。名前はまだ無い。',
    lines: ['春はあけぼの', 'やうやう白くなりゆく山ぎは', 'すこしあかりて'],
  },
}

/** The verse lines' first number. */
const LINE = 10

const block = (text: string, more: Partial<Block> = {}): Block => ({
  text,
  heading: false,
  sentences: [[0, text.length]],
  ...more,
})

/**
 * An edition in `language`: a heading, two paragraphs, three numbered verse
 * lines and a paragraph, a figure before that last; the edition compared or
 * set under the one read (`fr`) sets a picture in its second paragraph
 * instead, so a later cell and a translation each hold one.
 */
function edition(language: 'en' | 'fr' | 'ja'): Edition {
  const { heading, words, lines } = WORDS[language]
  const later = language === 'fr'
  return {
    label: language,
    language,
    blocks: [
      block(heading, { heading: true }),
      block(words.repeat(3).trim()),
      block(
        words.repeat(2).trim(),
        later
          ? { marks: [{ kind: 'image', start: 0, end: 0, image: 1, alt: '' }] }
          : {},
      ),
      ...lines.map((line, i) => block(line, { line: LINE + i })),
      block(words.repeat(4).trim()),
    ],
    ...(!later && {
      figures: [
        { before: 6, image: 0, alt: 'a plate', width: 300, height: 200 },
      ],
    }),
    document_starts: [0],
  }
}

/** The book in English with French aligned block for block, or in Japanese alone. */
function small(language: 'en' | 'ja'): Book {
  const read = edition(language)
  if (language === 'ja') {
    return { title: 'Small', hub: 'ja', editions: { ja: read }, alignments: [] }
  }
  const links = read.blocks.map((_, i): Link => [i, i + 1, i, i + 1])
  return {
    title: 'Small',
    hub: 'en',
    editions: { en: read, fr: edition('fr') },
    alignments: [{ to: 'fr', links, sentences: links, pins: [] }],
  }
}

const STAMP = '2026-12-11T00:00:00Z'

/** A note on all of block 1, drawn as a dot, and a highlight on block 2. */
const notes = (edition: string) => [
  {
    id: 'dot',
    edition,
    slot: 1,
    color: 'yellow',
    body: 'a note',
    created: STAMP,
    updated: STAMP,
  },
  {
    id: 'tint',
    edition,
    slot: 2,
    text: { start: 0, end: 6 },
    color: 'yellow',
    body: '',
    created: STAMP,
    updated: STAMP,
  },
]

/** An element as its tag, classes and data attributes, which name the rule that styles it. */
function shape(element: Element): string {
  const classes = [...element.classList].map((name) => `.${name}`)
  const data = element
    .getAttributeNames()
    .filter((name) => name.startsWith('data-'))
    .map((name) => `[${name}]`)
  return [element.localName, ...classes, ...data].join('')
}

/** How `element` may be positioned: a block that draws a dot, as its containing block, and the dot. */
function placedAs(element: Element): string {
  if (element.matches('[data-note-mark]')) return 'relative'
  if (element.matches('[data-note-mark] > .book-note-mark')) return 'absolute'
  return 'static'
}

/** Whether `element` is a picture allowed `opacity`, by the rule that allows it. */
function allowed(element: Element, opacity: string): boolean {
  return PICTURES.some(
    (picture) =>
      element.matches(picture.selector) &&
      (picture.media === undefined || matchMedia(picture.media).matches) &&
      picture.opacity === opacity,
  )
}

/**
 * Each element under `text`, or its `::before` or `::after`, that is
 * positioned as it may not be or is a layer: its shape, the property and its
 * value, and how many share all three.
 */
function layered(text: HTMLElement): string[] {
  const found = new Map<string, number>()
  const add = (what: string) => found.set(what, (found.get(what) ?? 0) + 1)
  for (const element of text.querySelectorAll('*')) {
    for (const pseudo of ['', '::before', '::after']) {
      const style = getComputedStyle(element, pseudo || null)
      const named = `${shape(element)}${pseudo}`
      const placed = pseudo === '' ? placedAs(element) : 'static'
      if (style.position !== placed) add(`${named}: position ${style.position}`)
      for (const [property, none] of Object.entries(LAYERS)) {
        const value = style.getPropertyValue(property)
        if (value === none) continue
        if (
          pseudo === '' &&
          property === 'opacity' &&
          allowed(element, value)
        ) {
          continue
        }
        add(`${named}: ${property} ${value}`)
      }
    }
  }
  return [...found].map(([what, count]) => `${what} (${count})`)
}

const [IN_CELL, IN_TRANSLATION] = PICTURES

/** That `text` holds a picture `picture` allows its opacity, which it takes: an allowance the case uses. */
function dimmed(
  text: HTMLElement,
  picture: (typeof PICTURES)[number],
  what: string,
) {
  const image = text.querySelector(picture.selector)
  expect(image, what).not.toBeNull()
  expect(getComputedStyle(image as Element).opacity, what).toBe(picture.opacity)
}

// No peek, search or reading aloud is asked for, so none is drawn: a peek
// keeps its opacity, one drawn on demand and not one an item.
const CASES = [
  {
    name: `one page, ${PHONE.name}`,
    view: PHONE,
    language: 'en',
    layout: { paged: true },
    typeset: {},
  },
  {
    name: `two pages, ${LANDSCAPE.name}`,
    view: LANDSCAPE,
    language: 'en',
    layout: SPREAD,
    typeset: {},
  },
  {
    name: `one vertical page, ${SIDEWAYS.name}`,
    view: SIDEWAYS,
    language: 'ja',
    layout: { paged: true },
    typeset: { writingDirection: 'vertical' },
  },
  {
    name: `compared, ${PHONE.name}`,
    view: PHONE,
    language: 'en',
    layout: { mode: 'compare', paged: true },
    typeset: {},
  },
  {
    name: `interlinear, ${PHONE.name}`,
    view: PHONE,
    language: 'en',
    layout: { mode: 'interlinear', paged: true },
    typeset: {},
  },
] as const

describe('an open paged book', () => {
  for (const { name, view, language, layout, typeset } of CASES) {
    it(`positions no item but a block with a dot, and makes none a layer, ${name}`, async () => {
      const text = await opened(view, small(language), layout, typeset, {
        notes: notes(language),
      })
      // What the case draws, so that one drawing none of it cannot pass.
      expect(text.matches('[data-paged]'), 'paged').toBe(true)
      const line = text.querySelector('[data-line]')
      expect(line, 'a verse line').not.toBeNull()
      expect(
        getComputedStyle(line as Element, '::before').content,
        'its number',
      ).not.toBe('none')
      if ('mode' in layout && layout.mode === 'compare') {
        // Compared cells draw no notes. On a phone the row stacks, and the
        // later cell is dimmed, its picture by the first exception.
        expect(matchMedia('(max-width: 40rem)').matches, 'stacked').toBe(true)
        expect(
          text.querySelector(
            '.book-row > .book-cell:not(:first-child):not(:empty) [data-line]',
          ),
          'a verse line in a later cell',
        ).not.toBeNull()
        dimmed(text, IN_CELL, 'a picture in a later cell')
      } else {
        expect(
          text.querySelectorAll('[data-note-mark]'),
          'one block with a dot',
        ).toHaveLength(1)
        expect(
          text.querySelector('[data-note-mark] > .book-note-mark'),
          'its dot',
        ).not.toBeNull()
        expect(text.querySelector('mark'), 'a highlight').not.toBeNull()
      }
      if ('twoPages' in layout) {
        expect(text.matches('[data-spread]'), 'two pages').toBe(true)
      }
      if (
        'writingDirection' in typeset &&
        typeset.writingDirection === 'vertical'
      ) {
        expect(text.matches('[data-vertical]'), 'vertical').toBe(true)
      }
      if ('mode' in layout && layout.mode === 'interlinear') {
        dimmed(text, IN_TRANSLATION, 'a picture in a translation')
      }
      expect(layered(text)).toEqual([])
    })
  }
})
