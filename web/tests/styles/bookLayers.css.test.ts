import { describe, expect, it } from 'vitest'
import { LAYERS, PICTURES } from '../support/bookLayers'
import { atRulesOf, rules, selectors, subject, valuesOf } from '../support/css'

/**
 * No rule makes a book item, or its number, positioned or a layer
 * (`../support/bookLayers.ts` says why). This half is the one CI runs;
 * `../bookLayers.browser.test.tsx` reads what an open book computes.
 */

const SOURCES = import.meta.glob<string>('./**/*.css', {
  base: '../../src',
  query: '?raw',
  import: 'default',
  eager: true,
})

/** What names an item in a compound: a block, a verse line, a compared cell's paragraph, a sentence, a block with a dot, a row, a cell, a translation. */
const ITEMS = [
  '[data-block',
  '[data-line',
  '[data-pick',
  '[data-sentence',
  '[data-note-mark',
  '.book-row',
  '.book-cell',
  '.book-interlinear',
]

/** What an item, or anything in one, is drawn in: whatever a selector names after one of these is in the book. */
const HOLDERS = ['.book-text', '.book-flow', ...ITEMS]

/** Whether `text` names one of `names` whole: `.book-row` is not `.book-rows`. */
function names(text: string, list: string[]): boolean {
  return list.some((name) =>
    new RegExp(`${name.replace(/[.[\]]/g, '\\$&')}(?![-\\w])`).test(text),
  )
}

/**
 * Whether `selector` styles an item or anything drawn in one: its subject
 * names an item, with or without a pseudo-element, or what comes before it
 * names the text, a flow or an item. So `p`, `h2` or `*` in the text is
 * reached, and so is a picture in a cell.
 */
function inBook(selector: string): boolean {
  const last = subject(selector)
  return names(last, ITEMS) || names(selector.slice(0, -last.length), HOLDERS)
}

/** `value` without an `!important`, which leaves what it sets as it was. */
const bare = (value: string) => value.replace(/\s*!important$/, '')

/** Each declaration in `css` that positions an item or makes it a layer, as `selector { property: value }`, with its `@media` or `@supports`. */
function layered(css: string): string[] {
  const found: string[] = []
  const preludes = new Set(rules(css).map(({ prelude }) => prelude))
  for (const prelude of preludes) {
    const placed = atRulesOf(css, prelude)
    // A rule `atRulesOf` cannot find would be swept as setting nothing.
    if (placed.length === 0) found.push(`${prelude}: not read`)
    for (const { at, body } of placed) {
      for (const selector of selectors(prelude).filter(inBook)) {
        const said = (property: string, value: string) =>
          `${at === '' ? '' : `${at} `}${selector} { ${property}: ${value} }`
        for (const value of valuesOf(body, 'position').map(bare)) {
          const dot = names(subject(selector), ['[data-note-mark'])
          if (value !== 'static' && !(dot && value === 'relative')) {
            found.push(said('position', value))
          }
        }
        for (const [property, none] of Object.entries(LAYERS)) {
          for (const value of valuesOf(body, property).map(bare)) {
            if (value === none) continue
            if (property === 'opacity' && allowed(selector, at, value)) continue
            found.push(said(property, value))
          }
        }
      }
    }
  }
  return found
}

/** Whether `selector`, in `at`, is a picture allowed its `opacity`. */
function allowed(selector: string, at: string, opacity: string): boolean {
  return PICTURES.some(
    (picture) =>
      picture.selector === selector &&
      (picture.media === undefined ? '' : `@media ${picture.media}`) === at &&
      picture.opacity === opacity,
  )
}

describe('a layer per book item', () => {
  it('reads every stylesheet, and the book’s items in it', () => {
    // A `.css` file the `node` project does not process arrives as `''`,
    // and an empty sweep, or one that reaches no item, would pass.
    const css = Object.entries(SOURCES)
    expect(css.length).toBeGreaterThan(5)
    expect(
      css.filter(([, source]) => source.trim() === '').map(([path]) => path),
    ).toEqual([])
    const reached = css.flatMap(([, source]) =>
      rules(source).flatMap(({ prelude }) => selectors(prelude).filter(inBook)),
    )
    for (const selector of [
      '.book-text [data-line]::before',
      '.book-text [data-note-mark]',
      '.book-row > .book-cell:not(:first-child):not(:empty)',
      '.book-interlinear',
      '.book-text[data-indent] p',
      ...PICTURES.map(({ selector }) => selector),
    ]) {
      expect(reached).toContain(selector)
    }
  })

  it.each([
    ['.book-interlinear', true],
    ['.book-text [data-block]', true],
    ['.book-text [data-line]::before', true],
    ['.book-flow > .book-row', true],
    ['.book-flow > *', true],
    ['.book-text h2', true],
    ['.book-cell > *', true],
    ['.book-row > .book-cell:not(:first-child) img', true],
    ['.book-text .book-upright', true],
    ['.book-text', false],
    ['.book-text[data-spread]::after', false],
    ['.book-note-mark', false],
    ['.book-peek', false],
    ['.book-rows > p', false],
  ])('reaches %s: %s', (selector, reached) => {
    expect(inBook(selector)).toBe(reached)
  })

  it('allows only pictures a stylesheet still dims', () => {
    // An exception no rule uses any more would let the next rule of that
    // shape in unseen.
    for (const picture of PICTURES) {
      const at = picture.media === undefined ? '' : `@media ${picture.media}`
      const set = Object.values(SOURCES).some((css) =>
        rules(css).some(
          ({ prelude }) =>
            selectors(prelude).includes(picture.selector) &&
            atRulesOf(css, prelude).some(
              (rule) =>
                rule.at === at &&
                valuesOf(rule.body, 'opacity').includes(picture.opacity),
            ),
        ),
      )
      expect(set, `${picture.selector}: ${picture.reason}`).toBe(true)
    }
  })

  it('no rule makes a book item, or its number, positioned or a layer', () => {
    const found = Object.entries(SOURCES).flatMap(([file, css]) =>
      layered(css).map((rule) => `${file}: ${rule}`),
    )
    expect(found).toEqual([])
  })
})
