import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { whenOpeningImagesReady, whenViewSettled } from '../src/firstView'
import { deferred } from './support/async'

afterEach(() => {
  document.body.replaceChildren()
})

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

const fire = (image: HTMLImageElement, event: 'load' | 'error') =>
  image.dispatchEvent(new Event(event))

describe('whenViewSettled', () => {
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

  // As a held pair's are until both halves have decoded: `complete` is true of
  // an image with no source, which has nothing on screen yet.
  it('does not settle while an image has no source yet', () => {
    const { area, images } = drawn('/p/2', '/p/3')
    for (const image of images) image.removeAttribute('src')
    const settle = vi.fn()
    whenViewSettled(area, settle)
    const held = settle.mock.calls.length
    images[0].setAttribute('src', '/p/2')
    images[1].setAttribute('src', '/p/3')
    fire(images[0], 'load')
    const one = settle.mock.calls.length
    fire(images[1], 'load')
    expect([held, one, settle.mock.calls.length]).toEqual([0, 0, 1])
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

describe('whenOpeningImagesReady', () => {
  function watch(area: HTMLElement, images: () => HTMLImageElement[]) {
    const ready = vi.fn()
    const failed = vi.fn()
    const stop = whenOpeningImagesReady(area, images, ready, failed)
    return { ready, failed, stop }
  }

  it('waits for both the cached opening image and the newly loaded image to decode', async () => {
    const { area, images } = drawn('/p/2', '/p/3')
    const cached = deferred<void>()
    const loaded = deferred<void>()
    Object.defineProperties(images[0], {
      complete: { value: true },
      naturalWidth: { value: 600 },
      decode: { value: () => cached.promise },
    })
    images[1].decode = () => loaded.promise
    const { ready, failed } = watch(area, () => images)
    fire(images[1], 'load')
    loaded.resolve()
    await loaded.promise
    expect(ready).not.toHaveBeenCalled()
    cached.resolve()
    await cached.promise
    fire(images[1], 'error')
    expect(ready).toHaveBeenCalledOnce()
    expect(failed).not.toHaveBeenCalled()
  })

  it.each(['no image', 'cached error', 'load error', 'decode error'] as const)(
    'reports an unusable opening once: %s',
    async (failure) => {
      const { area, images } = drawn('/p/2')
      const [image] = images
      if (failure === 'cached error') {
        Object.defineProperty(image, 'complete', { value: true })
      }
      const decoding = deferred<void>()
      image.decode = () => decoding.promise
      const { ready, failed } = watch(area, () =>
        failure === 'no image' ? [] : images,
      )
      if (failure === 'decode error') {
        fire(image, 'load')
        decoding.reject(new Error('undecodable'))
        await decoding.promise.catch(() => {})
      } else if (failure === 'load error') {
        fire(image, 'error')
      }
      expect(failed).toHaveBeenCalledOnce()
      fire(image, 'error')
      expect(failed).toHaveBeenCalledOnce()
      expect(ready).not.toHaveBeenCalled()
    },
  )

  // A held pair's images are `complete` with no width until both have decoded,
  // which is also how a broken one reads.
  it('waits for an image that has no source yet', async () => {
    const { area, images } = drawn('/p/2')
    const [image] = images
    image.removeAttribute('src')
    Object.defineProperty(image, 'complete', { value: true })
    image.decode = () => Promise.resolve()
    const { ready, failed } = watch(area, () => images)
    expect([ready.mock.calls.length, failed.mock.calls.length]).toEqual([0, 0])
    image.setAttribute('src', '/p/2')
    Object.defineProperty(image, 'naturalWidth', { value: 600 })
    fire(image, 'load')
    await Promise.resolve()
    expect([ready.mock.calls.length, failed.mock.calls.length]).toEqual([1, 0])
  })

  it('accepts a successful load when the browser has no decode method', () => {
    const { area, images } = drawn('/p/2')
    Object.defineProperty(images[0], 'decode', { value: undefined })
    const { ready, failed } = watch(area, () => images)
    expect(ready).not.toHaveBeenCalled()
    fire(images[0], 'load')
    expect(ready).toHaveBeenCalledOnce()
    expect(failed).not.toHaveBeenCalled()
  })

  it.each(['resolves', 'rejects'] as const)(
    'ignores a replaced image source when its old decode %s',
    async (outcome) => {
      const { area, images } = drawn('/p/2')
      const [image] = images
      const old = deferred<void>()
      const replacement = deferred<void>()
      image.decode = () =>
        image.src.endsWith('/p/2') ? old.promise : replacement.promise
      const { ready, failed } = watch(area, () => images)
      fire(image, 'load')
      image.src = '/p/3'
      fire(image, 'load')
      if (outcome === 'resolves') old.resolve()
      else old.reject(new Error('source replaced'))
      await old.promise.catch(() => {})
      expect(ready).not.toHaveBeenCalled()
      expect(failed).not.toHaveBeenCalled()
      replacement.resolve()
      await replacement.promise
      expect(ready).toHaveBeenCalledOnce()
    },
  )

  it.each(['cancelled', 'detached'] as const)(
    'does not promote a %s stage after decode',
    async (state) => {
      const { area, images } = drawn('/p/2')
      const decoding = deferred<void>()
      images[0].decode = () => decoding.promise
      const { ready, failed, stop } = watch(area, () => images)
      fire(images[0], 'load')
      if (state === 'cancelled') stop()
      else area.remove()
      decoding.resolve()
      await decoding.promise
      expect(ready).not.toHaveBeenCalled()
      expect(failed).not.toHaveBeenCalled()
      stop()
    },
  )
})
