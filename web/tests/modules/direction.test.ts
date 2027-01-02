import { describe, expect, it } from 'vitest'
import { directionModule, stepFor, turned } from '../../src/modules/direction'

describe('directionModule', () => {
  it('claims exactly one key, and says what it turns', () => {
    expect(directionModule.keys?.map(({ key, label }) => [key, label])).toEqual(
      [['d', 'flip this series between right-to-left and left-to-right']],
    )
  })

  // A preference here would be drawn in the settings panel and kept by the
  // browser, where the account keeps the direction.
  it('keeps nothing in the browser', () => {
    expect(directionModule.defaults).toEqual({})
  })
})

describe('turned', () => {
  it('is the other direction', () => {
    expect(turned('rtl')).toBe('ltr')
    expect(turned('ltr')).toBe('rtl')
  })
})

describe('stepFor', () => {
  it('leaves a left-to-right work alone', () => {
    expect(stepFor(1, 'ltr')).toBe(1)
    expect(stepFor(-1, 'ltr')).toBe(-1)
  })

  // The whole point: in a right-to-left work the next page is drawn to the
  // left, so the left arrow is the one that advances.
  it('makes the left arrow advance in a right-to-left work', () => {
    expect(stepFor(-1, 'rtl')).toBe(1)
    expect(stepFor(1, 'rtl')).toBe(-1)
  })

  it('is its own inverse, so a reader who flips direction twice is where they started', () => {
    for (const reading of ['ltr', 'rtl'] as const)
      for (const by of [1, -1] as const)
        expect(stepFor(stepFor(by, reading), reading)).toBe(by)
  })
})
