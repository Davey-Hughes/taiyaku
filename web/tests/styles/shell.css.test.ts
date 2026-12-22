import { describe, expect, it } from 'vitest'
import { PHONE_LAYOUT, PHONE_LAYOUT_PARTS } from '../../src/phoneLayout'
import { atRulesOf, rules, selectors, subject, valuesOf } from '../support/css'
import shellSource from '../../src/styles/shell.css?raw'
import librarySource from '../../src/styles/library.css?raw'
import tokensSource from '../../src/styles/tokens.css?raw'

const SHEETS = import.meta.glob<string>(['./index.css', './styles/*.css'], {
  base: '../../src',
  query: '?raw',
  import: 'default',
  eager: true,
})

/** `value` split at its top-level spaces, so `env(…, 0px)` stays one part. */
function parts(value: string): string[] {
  const found: string[] = []
  let depth = 0
  let start = 0
  for (let i = 0; i < value.length; i++) {
    const char = value[i]
    if (char === '(') depth++
    else if (char === ')') depth--
    else if (char === ' ' && depth === 0) {
      found.push(value.slice(start, i))
      start = i + 1
    }
  }
  found.push(value.slice(start))
  return found
}

/**
 * The open drawer is the sidebar column's width (O307): 14rem of content,
 * with the notch's safe area added to the width and padded on the left, so
 * a phone held sideways keeps the same 14rem beside its notch. A headless
 * browser reports no inset, so only the stylesheet shows the inset's part;
 * `Shell.browser.test.tsx`'s "the drawer on a short screen" measures the
 * rest.
 */
describe('shell.css draws the drawer and its foot', () => {
  it('draws the drawer 14rem wide plus the left safe area it pads', () => {
    const drawer = atRulesOf(shellSource, '.sidebar-column').filter(
      ({ at }) => at === `@media ${PHONE_LAYOUT}`,
    )
    expect(drawer).toHaveLength(1)
    const body = drawer[0]?.body ?? ''
    expect(valuesOf(body, 'width')).toEqual([
      'calc(14rem + env(safe-area-inset-left, 0px))',
    ])
    // The inset is inside the width only where the width holds the padding.
    expect(valuesOf(body, 'box-sizing')).toEqual(['border-box'])
    const padding = valuesOf(body, 'padding').map(parts)
    // The fixture tells: one shorthand, each side written out.
    expect(padding.map((sides) => sides.length)).toEqual([4])
    expect(padding[0]?.[3]).toBe('env(safe-area-inset-left, 0px)')
  })

  // O309: on a short screen the foot follows the navigation, which then has
  // the whole drawer. Every sheet is read, so a second rule turning the foot
  // static under another condition is found wherever it is written.
  it('sets the foot static under (height < 500px) and nowhere else', () => {
    const static_ = Object.entries(SHEETS).flatMap(([file, css]) =>
      [
        ...new Set(
          rules(css)
            .map(({ prelude }) => prelude)
            .filter((prelude) =>
              selectors(prelude).some((one) =>
                subject(one).includes('.sidebar-foot'),
              ),
            ),
        ),
      ].flatMap((prelude) =>
        atRulesOf(css, prelude)
          .filter(({ body }) => valuesOf(body, 'position').includes('static'))
          .map(({ at }) => `${file}: ${prelude} in ${at}`),
      ),
    )
    expect(static_).toEqual([
      `./styles/shell.css: .sidebar-foot in @media ${PHONE_LAYOUT_PARTS[1]}`,
    ])
  })

  it('hands the bottom safe-area inset to an active proposal status strip below tile panels', () => {
    const shellReset = atRulesOf(
      shellSource,
      '.library:has(> .proposal-status[data-active])',
    ).filter(({ at }) => at === `@media ${PHONE_LAYOUT}`)
    expect(shellReset).toHaveLength(1)
    expect(valuesOf(shellReset[0]?.body ?? '', 'padding-bottom')).toEqual(['0'])

    const active = atRulesOf(
      shellSource,
      '.proposal-status[data-active]',
    ).filter(({ at }) => at === `@media ${PHONE_LAYOUT}`)
    expect(active).toHaveLength(1)
    const body = active[0]?.body ?? ''
    expect(valuesOf(body, 'z-index').map(Number)).toEqual([4])
    expect(valuesOf(body, 'padding').join(' ')).toContain(
      'env(safe-area-inset-bottom, 0px)',
    )
  })
})

/**
 * The column's seal grows with its name (O932's design, "Sidebar"): set in
 * em of the name at the share `--text-badge` is of `--text-h3`, the plain
 * wordmark's, so it stays in that ratio whatever the root. Only the
 * stylesheet can be read against the tokens; `Shell.browser.test.tsx`
 * measures the sizes drawn.
 */
describe('shell.css grows the column’s seal with its name', () => {
  it('sets the seal in em of the name at --text-badge’s share of --text-h3', () => {
    const rem = (token: string) => {
      const found = [
        ...tokensSource.matchAll(new RegExp(`${token}:\\s*([\\d.]+)rem;`, 'g')),
      ].map((m) => Number(m[1]))
      expect(found, token).toHaveLength(1)
      return found[0] ?? Number.NaN
    }
    const seal = atRulesOf(
      shellSource,
      '.sidebar-column > .wordmark-home .seal',
    ).filter(({ at }) => at === '')
    expect(seal).toHaveLength(1)
    const sizes = valuesOf(seal[0]?.body ?? '', 'font-size')
    // The fixture tells: one size, in em.
    expect(sizes).toHaveLength(1)
    expect(sizes[0]).toMatch(/^[\d.]+em$/)
    expect(Number.parseFloat(sizes[0] ?? '')).toBeCloseTo(
      rem('--text-badge') / rem('--text-h3'),
      6,
    )
  })
})

/**
 * A heading's hairline is lowered by `.library`'s `--rule-low`: 0.2em
 * where `round()` is unknown, and 0.2em to the whole pixel where it is, and
 * the Continue heading's margin counts the Libraries hairline's the same way
 * in each (O288). A group's rule rounds down where it rounds at all, since
 * its name stands on a library's line, which sets the letters' middle a
 * little higher. The browser tests run in an engine that has `round()`, so
 * only the stylesheets show the other branch.
 */
describe('the hairlines’ lowering, with round() and without', () => {
  it('lowers by 0.2em without round() and to the whole pixel with it, the Continue margin alike', () => {
    const round = '@supports (width: round(1px, 1px))'
    const desk = '@media (width >= 900px) and (height >= 500px)'
    const declared = (
      css: string,
      prelude: string,
      at: string,
      property: string,
    ) =>
      atRulesOf(css, prelude)
        .filter((rule) => rule.at === at)
        .flatMap(({ body }) => valuesOf(body, property))
    expect(declared(shellSource, '.library', '', '--rule-low')).toEqual([
      '0.2em',
    ])
    expect(declared(shellSource, '.library', round, '--rule-low')).toEqual([
      'round(0.2em, 1px)',
    ])
    expect(declared(shellSource, '.group-collapse', '', '--rule-low')).toEqual(
      [],
    )
    expect(
      declared(shellSource, '.group-collapse', round, '--rule-low'),
    ).toEqual(['round(down, 0.2em, 1px)'])
    expect(declared(librarySource, '.continue h2', desk, '--lowered')).toEqual([
      'calc(0.2 * var(--side-heading) - var(--rule-low))',
    ])
    expect(
      declared(librarySource, '.continue h2', `${desk} ${round}`, '--lowered'),
    ).toEqual(['calc(round(0.2 * var(--side-heading), 1px) - var(--rule-low))'])
  })
})
