import { act } from 'react'
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from 'vitest'
import { useStripScroll, watchHold } from '../src/stripScroll'
import { anchoring, fakeStrip } from './support/fakeStrip'
import { mount, rerender } from './support/mount'

/**
 * What the hook does with a scroll the browser left short, and with the room
 * of the pages above it. That a browser does leave one short is for
 * `stripPlace.engines.browser.test.tsx`.
 */

beforeEach(() => {
  vi.useFakeTimers({
    toFake: ['requestAnimationFrame', 'cancelAnimationFrame', 'performance'],
  })
  anchoring(true)
})
afterEach(() => {
  vi.useRealTimers()
})

type Strip = ReturnType<typeof fakeStrip>

/** Six pages of 600, with page 1 at the top. */
function open(heights = [600, 600, 600, 600, 600, 600], top = 600) {
  const strip = fakeStrip(heights, top)
  const images = strip.pages.map((page) => {
    const image = page.appendChild(document.createElement('img'))
    image.src = '/page.png'
    image.getBoundingClientRect = () => page.getBoundingClientRect()
    Object.defineProperty(image, 'complete', { value: true, writable: true })
    return image as HTMLImageElement & { complete: boolean }
  })
  const area = { current: strip.area }
  const goal = { current: undefined }
  const Reader = ({ place }: { place: string }) => {
    useStripScroll(area, true, place, goal)
    return null
  }
  mount(<Reader place="1" />)
  return {
    ...strip,
    images,
    turn: () => rerender(<Reader place="2" />),
  }
}
const frames = (ms: number) => act(() => vi.advanceTimersByTime(ms))
const key = ({ area }: Strip, name: string, init?: KeyboardEventInit) =>
  area.dispatchEvent(new KeyboardEvent('keydown', { key: name, ...init }))
const wheel = ({ area }: Strip, deltaY: number) =>
  area.dispatchEvent(new WheelEvent('wheel', { deltaY }))
const say = ({ area }: Strip, type: string) =>
  area.dispatchEvent(new Event(type))

describe('a scroll by End or Home that stopped short', () => {
  it.each([
    ['End', 3100],
    ['Home', 0],
  ])('is taken the rest of the way by %s', (name, to) => {
    const strip = open()
    key(strip, name)
    frames(100)
    strip.at.top += to > 600 ? 200 : -200
    frames(30)
    expect(strip.at.top).toBe(to > 600 ? 800 : 400)
    frames(100)
    expect(strip.at.top).toBe(to)
  })

  it('is left alone while it goes on', () => {
    const strip = open()
    key(strip, 'End')
    for (let i = 1; i <= 40; i++) {
      strip.at.top += 10
      frames(16)
      expect(strip.at.top).toBe(600 + 10 * i)
    }
  })

  it('follows the end as a page there comes, and no more once all have', () => {
    const strip = open()
    const last = strip.images[5]
    last.complete = false
    key(strip, 'End')
    frames(500)
    expect(strip.at.top).toBe(3100)
    strip.heights[5] = 900
    last.complete = true
    say(strip, 'load')
    frames(200)
    expect(strip.at.top).toBe(3400)
    strip.heights[5] = 1200
    say(strip, 'load')
    frames(200)
    expect(strip.at.top).toBe(3400)
  })

  it.each([
    ['a wheel', (strip: Strip) => wheel(strip, -10)],
    ['another key', (strip: Strip) => key(strip, 'ArrowUp')],
    ['a finger', (strip: Strip) => say(strip, 'touchmove')],
    ['a press', (strip: Strip) => say(strip, 'pointerdown')],
  ])('is left where it is after %s', (_, meanwhile) => {
    const strip = open()
    key(strip, 'End')
    strip.at.top += 200
    frames(20)
    meanwhile(strip)
    const { top } = strip.at
    frames(1000)
    say(strip, 'load')
    frames(1000)
    expect(strip.at.top).toBe(top)
  })

  it('is left where it was scrolled by other means while it waited for a page there', () => {
    const strip = open()
    const last = strip.images[5]
    last.complete = false
    key(strip, 'End')
    frames(500)
    expect(strip.at.top).toBe(3100)
    strip.at.top = 2900
    say(strip, 'scrollend')
    strip.heights[5] = 900
    last.complete = true
    say(strip, 'load')
    frames(1000)
    expect(strip.at.top).toBe(2900)
  })

  it('goes on where the browser moves the strip back for a page on the way', () => {
    const strip = open()
    key(strip, 'End')
    strip.at.top += 200
    frames(20)
    strip.heights[0] -= 100
    frames(20)
    // Made up for a frame late, so the size no longer says whose it was.
    strip.at.top -= 100
    frames(200)
    expect(strip.at.top).toBe(3000)
  })

  it('is left where it is at another place of the reader’s', () => {
    const strip = open()
    key(strip, 'End')
    strip.turn()
    frames(1000)
    expect(strip.at.top).toBe(600)
  })

  it.each([
    ['held with another', { ctrlKey: true }],
    ['on a control', undefined],
  ])('is not the strip’s for a key %s', (_, init) => {
    const strip = open()
    if (init) key(strip, 'End', init)
    else
      strip.pages[1]
        .appendChild(document.createElement('input'))
        .dispatchEvent(
          new KeyboardEvent('keydown', { key: 'End', bubbles: true }),
        )
    frames(1000)
    expect(strip.at.top).toBe(600)
  })

  it('is not the strip’s where the key was taken for something else', () => {
    const strip = open()
    const event = new KeyboardEvent('keydown', { key: 'End', cancelable: true })
    strip.area.dispatchEvent(event)
    event.preventDefault()
    frames(1000)
    expect(strip.at.top).toBe(600)
  })
})

describe('the room of a page above that is still to come', () => {
  const kept = ({ pages }: Strip) => pages.map((page) => page.style.height)

  it.each([
    ['a wheel', (strip: Strip) => wheel(strip, 100)],
    ['Page Down', (strip: Strip) => key(strip, 'PageDown')],
    ['the space bar', (strip: Strip) => key(strip, ' ')],
  ])('is kept until the scroll of %s has ended', (_, move) => {
    const strip = open(undefined, 1200)
    strip.images[0].complete = false
    strip.images[2].complete = false
    strip.images[4].complete = false
    move(strip)
    expect(kept(strip)).toEqual(['600px', '', '', '', '', ''])
    // Page 2 goes out of view on the way.
    strip.at.top = 1850
    frames(20)
    expect(kept(strip)).toEqual(['600px', '', '600px', '', '', ''])
    frames(100)
    expect(kept(strip)).toEqual(['', '', '', '', '', ''])
    expect(strip.pages[0].style.overflow).toBe('')
  })

  it('is let go where the input scrolls nothing', () => {
    const strip = open()
    strip.images[0].complete = false
    wheel(strip, 100)
    frames(200)
    expect(kept(strip)[0]).toBe('600px')
    frames(200)
    expect(kept(strip)[0]).toBe('')
  })

  it.each([
    ['a wheel up', (strip: Strip) => wheel(strip, -100)],
    [
      'Shift and the space bar',
      (strip: Strip) => key(strip, ' ', { shiftKey: true }),
    ],
    [
      'a scroll back by other means',
      (strip: Strip) => {
        strip.at.top -= 30
        frames(20)
      },
    ],
  ])('is let go by %s', (_, back) => {
    const strip = open()
    strip.images[0].complete = false
    wheel(strip, 100)
    back(strip)
    expect(kept(strip)[0]).toBe('')
  })

  it('is kept on the way back too, of pages a view off till they come nearer', () => {
    const strip = open(undefined, 1800)
    strip.images[0].complete = false
    strip.images[2].complete = false
    wheel(strip, -100)
    expect(kept(strip)).toEqual(['600px', '', '', '', '', ''])
    strip.at.top = 1150
    frames(20)
    expect(kept(strip)[0]).toBe('600px')
    strip.at.top = 1050
    frames(20)
    expect(kept(strip)[0]).toBe('')
  })

  it('is not kept again next to a page scrolled back to by other means', () => {
    const strip = open(undefined, 1200)
    strip.images[0].complete = false
    strip.images[1].complete = false
    wheel(strip, 100)
    expect(kept(strip).slice(0, 2)).toEqual(['600px', '600px'])
    for (let i = 0; i < 3; i++) {
      strip.at.top -= 50
      frames(20)
    }
    expect(kept(strip).slice(0, 2)).toEqual(['', ''])
  })

  it('is let go at another place of the reader’s', () => {
    const strip = open()
    strip.images[0].complete = false
    wheel(strip, 100)
    strip.turn()
    expect(kept(strip)[0]).toBe('')
  })

  it('is not kept where the browser does not anchor its scroll', () => {
    anchoring(false)
    const strip = open()
    strip.images[0].complete = false
    wheel(strip, 100)
    expect(kept(strip)[0]).toBe('')
  })
})

describe('a strip that got shorter and was moved to its new end', () => {
  /** Page 1 gets shorter, and the engine puts the strip at its new end. */
  const shorten = (strip: Strip, to = 3600 - 400 - 500) => {
    strip.heights[0] = 200
    strip.at.top = to
    say(strip, 'scroll')
  }

  it('is put back at the page that was on screen', () => {
    const strip = open(undefined, 3000)
    shorten(strip)
    expect(strip.at.top).toBe(2600)
  })

  it('goes by where it last stood', () => {
    const strip = open()
    strip.at.top = 2900
    say(strip, 'scroll')
    shorten(strip)
    expect(strip.at.top).toBe(2500)
  })

  it('stays at its end where it stood there', () => {
    const strip = open(undefined, 3100)
    // An engine rounds a page's place, and the end is not to creep away by it.
    const at = strip.pages[5].getBoundingClientRect
    strip.pages[5].getBoundingClientRect = () => {
      const box = at()
      return new DOMRect(0, box.y - (strip.heights[0] < 600 ? 1 : 0), 800, 600)
    }
    strip.pages[4].remove()
    shorten(strip)
    expect(strip.at.top).toBe(2700)
  })

  it('is left at its new end where it stood short of that and was scrolled there', () => {
    const strip = open(undefined, 2500)
    shorten(strip)
    expect(strip.at.top).toBe(2700)
  })

  it('is left where it was scrolled back from a page the browser kept', () => {
    const strip = open(undefined, 3000)
    shorten(strip, 2600 - 100)
    expect(strip.at.top).toBe(2500)
  })

  it('is left where the page that was on screen is no longer drawn', () => {
    const strip = open(undefined, 3000)
    strip.pages[5].remove()
    strip.pages[5].getBoundingClientRect = () => new DOMRect()
    shorten(strip)
    expect(strip.at.top).toBe(2700)
  })

  it('is left to what holds it at the reader’s place', () => {
    const strip = open(undefined, 3000)
    strip.area.style.overflowAnchor = 'none'
    shorten(strip)
    expect(strip.at.top).toBe(2700)
  })
})

describe('a strip the reader has hold of with a finger', () => {
  function hold() {
    const area = document.body.appendChild(document.createElement('div'))
    onTestFinished(() => area.remove())
    const onRelease = vi.fn()
    const { held, stop } = watchHold(area, onRelease)
    onTestFinished(stop)
    const touch = (type: string, fingers: number, outside = 0) =>
      area.dispatchEvent(
        Object.assign(new Event(type, { bubbles: true }), {
          touches: [
            ...Array(outside).fill({ clientY: 100, target: document.body }),
            ...Array(fingers).fill({ clientY: 100, target: area }),
          ],
        }),
      )
    // A press on a page is no hold.
    area.dispatchEvent(new PointerEvent('pointerdown', { buttons: 1 }))
    expect(held()).toBe(false)
    touch('touchstart', 1)
    expect(held()).toBe(true)
    return { area, held, stop, touch, onRelease }
  }
  const pointer = (type: string, init: PointerEventInit) =>
    window.dispatchEvent(new PointerEvent(type, init))

  it('is held till the last finger is lifted', () => {
    const { held, touch, onRelease } = hold()
    touch('touchstart', 2)
    touch('touchend', 1)
    expect(held()).toBe(true)
    expect(onRelease).not.toHaveBeenCalled()
    touch('touchend', 0)
    expect(held()).toBe(false)
    expect(onRelease).toHaveBeenCalledOnce()
  })

  it('is held no longer for a finger that rests outside it', () => {
    const { held, touch, onRelease } = hold()
    touch('touchstart', 1, 1)
    touch('touchend', 1, 1)
    expect(held()).toBe(true)
    touch('touchend', 0, 1)
    expect(held()).toBe(false)
    expect(onRelease).toHaveBeenCalledOnce()
  })

  it('is held on where the browser takes the finger’s pointer for its scroll', () => {
    const { held } = hold()
    pointer('pointercancel', { pointerType: 'touch' })
    expect(held()).toBe(true)
  })

  it('is held on where a mouse moves', () => {
    const { held } = hold()
    pointer('pointermove', { pointerType: 'mouse' })
    expect(held()).toBe(true)
  })

  it('tells nothing once it is no longer watched, nor of what was not held', () => {
    const { stop, touch, onRelease } = hold()
    touch('touchend', 0)
    touch('touchend', 0)
    expect(onRelease).toHaveBeenCalledOnce()
    touch('touchstart', 1)
    stop()
    touch('touchend', 0)
    expect(onRelease).toHaveBeenCalledOnce()
  })
})
