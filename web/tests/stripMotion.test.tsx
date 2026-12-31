import { describe, expect, it } from 'vitest'
import { markStrip, readerMoved } from '../src/stripMotion'
import { anchoring, fakeStrip as strip } from './support/fakeStrip'

describe('how far the reader has moved the strip', () => {
  it('is what they scrolled while no page comes', () => {
    const { area, at } = strip([600, 600, 600, 600], 700)
    const mark = markStrip(area)
    expect(readerMoved(area, mark)).toBe(0)
    at.top = 740
    expect(readerMoved(area, mark)).toBe(40)
    at.top = 690
    expect(readerMoved(area, mark)).toBe(-10)
  })

  it.each([
    ['taller', 900],
    ['shorter', 400],
  ])('leaves out what the browser does for a %s page above', (_, height) => {
    anchoring(true)
    const { area, at, heights } = strip([600, 600, 600, 600], 700)
    const mark = markStrip(area)
    const by = height - heights[0]
    heights[0] = height
    // Not corrected yet, so there is no telling.
    expect(readerMoved(area, mark)).toBeUndefined()
    at.top += by
    expect(readerMoved(area, mark)).toBe(0)
    at.top += 30
    expect(readerMoved(area, mark)).toBe(30)
    at.top -= 80
    expect(readerMoved(area, mark)).toBe(-50)
  })

  it('goes by the last page where only that is in view', () => {
    anchoring(true)
    const { area, at, heights } = strip([600, 600, 900], 1300)
    const mark = markStrip(area)
    heights[0] = 900
    readerMoved(area, mark)
    at.top += 300
    expect(readerMoved(area, mark)).toBe(0)
    at.top += 40
    expect(readerMoved(area, mark)).toBe(40)
  })

  it('is nothing where a strip that got shorter is moved to its new end', () => {
    anchoring(true)
    const { area, at, heights } = strip([600, 600, 600], 1250)
    const mark = markStrip(area)
    heights[2] = 200
    readerMoved(area, mark)
    at.top = 900
    expect(readerMoved(area, mark)).toBe(0)
  })

  it('is nothing where the pages move and the browser corrects nothing', () => {
    anchoring(false)
    const { area, at, heights } = strip([600, 600, 600, 600], 1300)
    const mark = markStrip(area)
    heights[0] = 100
    readerMoved(area, mark)
    expect(readerMoved(area, mark)).toBe(0)
    // Moved to the new end, with the page read further up all the same.
    heights[3] = 100
    readerMoved(area, mark)
    at.top = 900
    expect(readerMoved(area, mark)).toBe(0)
  })

  it('is nothing once the page it went by is gone', () => {
    const { area, at, heights } = strip([600, 600, 600, 600], 700)
    const mark = markStrip(area)
    heights[0] = 900
    readerMoved(area, mark)
    mark.page?.remove()
    readerMoved(area, mark)
    at.top = 800
    expect(readerMoved(area, mark)).toBe(0)
  })
})
