import { describe, expect, it } from 'vitest'
import { rules, selectors } from '../support/css'

/**
 * A selector with a `:has()` in a compound before a subject that names nothing
 * (`names`) makes Chromium restyle the whole document on every insertion or
 * title, and a reader's open draws tens of thousands of elements
 * (`docs/notes.md`, "Reader streaming, part 1"). Whether one such rule costs
 * anything depends on the rest of the sheet, so the shape is refused in every
 * stylesheet whatever else is there. `../restyle.browser.test.tsx` measures
 * the restyle itself; this half is the one CI runs.
 */

const SOURCES = import.meta.glob<string>('./**/*.css', {
  base: '../../src',
  query: '?raw',
  import: 'default',
  eager: true,
})

/**
 * `selector`'s compounds, split at its top-level combinators. What is inside
 * parentheses or brackets stays in its compound: `:has(> .a)` and
 * `[title="a b"]` hold combinator characters of their own.
 */
function compounds(selector: string): string[] {
  const list: string[] = []
  let depth = 0
  let current = ''
  for (const char of selector) {
    if (char === '(' || char === '[') depth++
    else if (char === ')' || char === ']') depth--
    if (depth === 0 && /[\s>+~]/.test(char)) {
      if (current !== '') list.push(current)
      current = ''
    } else {
      current += char
    }
  }
  if (current !== '') list.push(current)
  return list
}

/**
 * Whether `compound` names a type, class, id or attribute outside `:not()`,
 * `:has()` and the `:nth-*()` pseudo-classes, or holds an `:is()` or
 * `:where()` each of whose arguments' subjects does. Any functional
 * pseudo-class but `:is()` and `:where()` is passed over whole: `:not()`,
 * `:has()` and `:nth-*()` by the rule, and `:dir()` and the like because
 * their arguments are not selectors.
 */
function names(compound: string): boolean {
  let i = 0
  while (i < compound.length) {
    const char = compound[i]
    if (char === ':') {
      const [head, name, open] = /^::?([-\w]*)(\(?)/.exec(
        compound.slice(i),
      ) ?? [':', '', '']
      let end = i + head.length
      if (open !== '') {
        let depth = 1
        while (depth > 0 && end < compound.length) {
          if (compound[end] === '(') depth++
          else if (compound[end] === ')') depth--
          end++
        }
        const argument = compound.slice(i + head.length, end - 1)
        if (
          (name === 'is' || name === 'where') &&
          selectors(argument).every((one) => names(compounds(one).at(-1) ?? ''))
        ) {
          return true
        }
      }
      i = end
    } else if (/[.#[a-z]/i.test(char)) {
      return true
    } else {
      i++
    }
  }
  return false
}

/** Whether `selector` has the shape above. */
function costlyHas(selector: string): boolean {
  const list = compounds(selector)
  const subject = list.pop() ?? ''
  return list.some((one) => one.includes(':has(')) && !names(subject)
}

describe('a :has() that restyles the whole document', () => {
  it('reads every stylesheet as its text, not as the empty string', () => {
    // A `.css` file the `node` project does not process (`vite.config.ts`,
    // `css.include`) arrives here as `''` rather than failing, and would be
    // swept as holding no rule.
    const css = Object.entries(SOURCES)
    expect(css.length).toBeGreaterThan(5)
    expect(
      css.filter(([, source]) => source.trim() === '').map(([path]) => path),
    ).toEqual([])
  })

  it.each([
    // The seven that restyled a reader's whole document.
    'section:has(.callout[data-over-focus], .linked[data-over-focus]) :focus-visible',
    '.dir-browser:has(> .reading) > :not(.reading)',
    '.reader-readout:has(> .reader-help) > :first-child',
    '.reader-readout:has(> .reader-button) > :first-child',
    '.reader-readout:has(> .reader-button) > :nth-last-child(1 of :not(.reader-help))',
    '.reader-readout:has(> .reader-button) > :nth-last-child(1 of :not(.reader-help)):has(+ .reader-help)',
    '.reader-readout:has(> .reader-button) :focus-visible',
    // A `:where()` names nothing when one of its arguments names nothing.
    'section:has(.c) :where(a, :hover):focus-visible',
    // The `:has()` need not be in the compound just before the subject.
    '.a:has(.b) .c :focus-visible',
  ])('flags %s', (selector) => {
    expect(costlyHas(selector)).toBe(true)
  })

  it.each([
    // A subject that names a type or a class.
    ':root:has(.reader-route, .reader) body',
    '.continue > ul > li:has(:focus-visible) > .panel-open',
    // A `:has()` in the subject alone.
    ':has(> .callout)',
    // The nine that took the seven's place.
    'section:has(.callout[data-over-focus], .linked[data-over-focus]) :where(a, button, input, select, textarea, summary, [tabindex]):focus-visible',
    '.dir-browser[data-slow] > :not(.reading)',
    '.reader-readout[data-help] > :first-child',
    '.reader-readout[data-buttons]',
    '.reader-readout[data-buttons] > :first-child',
    '.reader-readout[data-buttons] > :nth-last-child(1 of :not(.reader-help))',
    '.reader-readout[data-buttons] > :nth-last-child(1 of :not(.reader-help)):has(+ .reader-help)',
    '.reader-readout[data-buttons]::-webkit-scrollbar',
    '.reader-readout[data-buttons] :focus-visible',
  ])('passes %s', (selector) => {
    expect(costlyHas(selector)).toBe(false)
  })

  it('is in no stylesheet', () => {
    const costly = Object.entries(SOURCES).flatMap(([file, css]) =>
      rules(css)
        .flatMap(({ prelude }) => selectors(prelude))
        .filter(costlyHas)
        .map((selector) => `${file}: ${selector}`),
    )
    expect(costly).toEqual([])
  })
})
