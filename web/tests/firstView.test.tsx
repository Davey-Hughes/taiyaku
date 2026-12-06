import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { whenViewSettled } from '../src/firstView'

describe('whenViewSettled', () => {
  afterEach(() => {
    document.body.replaceChildren()
  })

  /** A page area in the document holding one image per `src`. */
  function drawn(...srcs: string[]) {
    const area = document.createElement('div')
    const images = srcs.map((src) => {
      const image = document.createElement('img')
      image.setAttribute('src', src)
      return image
    })
    area.append(...images)
    document.body.append(area)
    return { area, images }
  }

  /** `event`, fired at `image` as the browser fires it: it does not bubble. */
  const fire = (image: HTMLImageElement, event: 'load' | 'error') =>
    image.dispatchEvent(new Event(event))

  it('settles at once with no image', () => {
    const { area } = drawn()
    const settle = vi.fn()
    whenViewSettled(area, settle)
    expect(settle).toHaveBeenCalledOnce()
  })

  it('settles at once where every image is complete', () => {
    // As one from the memory cache is when the reader looks.
    const complete = vi
      .spyOn(HTMLImageElement.prototype, 'complete', 'get')
      .mockReturnValue(true)
    onTestFinished(() => complete.mockRestore())
    const { area } = drawn('/p/2', '/p/3')
    const settle = vi.fn()
    whenViewSettled(area, settle)
    expect(settle).toHaveBeenCalledOnce()
  })

  it('does not settle while one of two images has loaded, then settles once, when the second has', () => {
    const { area, images } = drawn('/p/2', '/p/3')
    const settle = vi.fn()
    whenViewSettled(area, settle)
    const before = settle.mock.calls.length
    fire(images[0], 'load')
    const one = settle.mock.calls.length
    fire(images[1], 'load')
    const both = settle.mock.calls.length
    fire(images[0], 'load')
    fire(images[1], 'load')
    expect([before, one, both, settle.mock.calls.length]).toEqual([0, 0, 1, 1])
  })

  it('an error counts as settled', () => {
    const { area, images } = drawn('/p/2')
    const settle = vi.fn()
    whenViewSettled(area, settle)
    fire(images[0], 'error')
    expect(settle).toHaveBeenCalledOnce()
  })

  it('a load heard for an image’s earlier src does not count once its src has changed', () => {
    const { area, images } = drawn('/p/2', '/p/3')
    const settle = vi.fn()
    whenViewSettled(area, settle)
    fire(images[0], 'load')
    // A turn: the first image now asks for another page, not yet loaded.
    images[0].setAttribute('src', '/p/4')
    fire(images[1], 'load')
    const turned = settle.mock.calls.length
    fire(images[0], 'load')
    expect([turned, settle.mock.calls.length]).toEqual([0, 1])
  })

  it('settles nothing after it is unsubscribed', () => {
    const { area, images } = drawn('/p/2')
    const settle = vi.fn()
    const unsubscribe = whenViewSettled(area, settle)
    unsubscribe()
    fire(images[0], 'load')
    expect(settle).not.toHaveBeenCalled()
  })
})
