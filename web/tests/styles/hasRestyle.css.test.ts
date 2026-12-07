import { describe, expect, it } from 'vitest'
import { rules, selectors } from '../support/css'

/**
 * A selector with a `:has()` in a compound before a subject that names nothing
 * makes Chromium restyle the whole document on every insertion or title
 * write, and a reader's open draws tens of thousands of elements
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

type SubjectShape = 'named' | 'unnamed' | 'costly'

/**
 * A type, class, id or attribute constrains the entire subject, even when
 * an `:is()` or `:where()` beside it has a costly alternative. Those
 * functions also constrain the subject if every alternative names its own.
 * Other functional pseudo-classes don't name the subject.
 */
function subjectShape(compound: string): SubjectShape {
  let shape: SubjectShape = 'unnamed'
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
        if (name === 'is' || name === 'where') {
          const argument = compound.slice(i + head.length, end - 1)
          const alternatives = selectors(argument).map(selectorShape)
          if (alternatives.every((one) => one === 'named')) return 'named'
          if (alternatives.includes('costly')) shape = 'costly'
        }
      }
      i = end
    } else if (/[.#[a-z]/i.test(char)) {
      return 'named'
    } else {
      i++
    }
  }
  return shape
}

function selectorShape(selector: string): SubjectShape {
  const list = compounds(selector)
  const shape = subjectShape(list.pop() ?? '')
  if (shape === 'unnamed' && list.some((one) => one.includes(':has('))) {
    return 'costly'
  }
  return shape
}

function costlyHas(prelude: string): boolean {
  // Escapes and attributes keep their naming effect without exposing their
  // contents as syntax. Match escapes first so `\[` can't open an attribute.
  // A CRLF after a hex escape counts as a single terminator.
  const opaque = prelude.replace(
    /\\(?:[\da-f]{1,6}(?:\r\n|[ \t\n\r\f])?|.)|\[(?:[^\]"'\\]|\\.|"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')*\]/gis,
    (token) => (token.startsWith('\\') ? 'x' : '[]'),
  )
  return selectors(opaque).some(
    (selector) => selectorShape(selector) === 'costly',
  )
}

function costlyPreludes(css: string): string[] {
  // Only the first space after a hex escape is part of the escape.
  return rules(css, { rawPrelude: true })
    .filter(({ prelude }) => costlyHas(prelude))
    .map(({ prelude }) => prelude.trim())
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
    // Pseudo-class-only subjects after a compound with `:has()`.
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
    // The combinator can be inside one of the subject's alternatives.
    '.x :is(.a:has(.b) *, .target)',
    '.x :where(.a:has(.b) > *)',
    '.x :is(:where(.a:has(.b) > *))',
    // Escaped brackets in a class do not start or end an attribute.
    String.raw`.x :is(.row\[open\]:has(.b)[data-anchor] *)`,
    String.raw`.x :is(.row\[:has(.b) *)`,
    String.raw`.x :where(.row\]:has(.b) > *)`,
    // A class name can hold a comma without ending the alternative.
    String.raw`.x :is(.a:has(.b).row\,3 *)`,
  ])('flags %s', (selector) => {
    expect(costlyHas(selector)).toBe(true)
  })

  it.each([
    // A subject that names a type or a class.
    ':root:has(.reader-route, .reader) body',
    '.continue > ul > li:has(:focus-visible) > .panel-open',
    // A `:has()` in the subject alone.
    ':has(> .callout)',
    '.x :is(.a:has(.b))',
    // An independently named subject or a named alternative target.
    '.x :is(.a:has(.b) *).target',
    '.x :where(.a:has(.b) .target, *)',
    // Attribute contents cannot introduce a pseudo-class or an alternative.
    '.x :is([data-note=":has()"] *)',
    '.x :is(.a:has(.b) :where([aria-label="Items, 3"]))',
    // An escaped backslash leaves the following attribute opener unescaped.
    String.raw`.x :is(.row\\[data-note=":has()"] *)`,
    // Typed focus targets and subjects after an attribute-based condition.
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

  it('flags a descendant after a hex escape terminator in a stylesheet', () => {
    const selector = String.raw`.x :is(.row:has(.b).name\5b  :hover)`
    expect(costlyPreludes(`${selector} { color: red; }`)).toEqual([selector])
  })

  it('passes a hex escape terminator alone in a stylesheet', () => {
    const selector = String.raw`.x :is(.row:has(.b).name\5b :hover)`
    expect(costlyPreludes(`${selector} { color: red; }`)).toEqual([])
    const withCrlf = selector.replace(' :hover', '\r\n:hover')
    expect(costlyPreludes(`${withCrlf} { color: red; }`)).toEqual([])
  })

  it('is in no stylesheet', () => {
    const costly = Object.entries(SOURCES).flatMap(([file, css]) =>
      costlyPreludes(css).map((prelude) => `${file}: ${prelude}`),
    )
    expect(costly).toEqual([])
  })
})
