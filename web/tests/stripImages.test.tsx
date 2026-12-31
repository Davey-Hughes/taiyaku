import { act } from 'react'
import { beforeEach, describe, expect, it } from 'vitest'
import { useRestOfStrip } from '../src/stripImages'
import { anchoring, fakeStrip } from './support/fakeStrip'
import { mount } from './support/mount'

/**
 * Which pages the hook asks for next. The pages a browser fetches by itself
 * hide that from a count of requests, so this reads what the hook sets. That
 * the pages come is for `stripPlace.browser.test.tsx`.
 */

beforeEach(() => anchoring(true))

/** Pages of 600 in a view of 500. */
function open(count: number, top: number) {
  const strip = fakeStrip(Array(count).fill(600), top)
  const images = strip.pages.map((page) => {
    const image = page.appendChild(document.createElement('img'))
    image.setAttribute('src', '/page.png')
    image.setAttribute('loading', 'lazy')
    return image
  })
  const area = { current: strip.area }
  const Reader = () => {
    useRestOfStrip(area, true, true)
    return null
  }
  mount(<Reader />)
  return {
    asked: () =>
      [...images.keys()].filter(
        (slot) => images[slot].getAttribute('loading') === 'eager',
      ),
    comes: (slot: number) =>
      act(() => images[slot].dispatchEvent(new Event('load'))),
  }
}

describe('the pages the strip asks for', () => {
  it('are those near the reader first, one just behind them before one further on', () => {
    const { asked, comes } = open(7, 1200)
    expect(asked()).toEqual([1, 2, 3])
    comes(1)
    expect(asked()).toEqual([2, 3, 4])
  })
})
