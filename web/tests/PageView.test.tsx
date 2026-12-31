import { act } from 'react'
import { describe, expect, it, onTestFinished, vi } from 'vitest'
import { createCohort, noCohort } from '../src/cohort'
import {
  createDecodeQueue,
  type Decodable,
  type ImageFactory,
  unboundedDecodeQueue,
} from '../src/decode'
import { fitModule } from '../src/modules/fit'
import { PageView } from '../src/PageView'
import { mount, rerender } from './support/mount'

/**
 * `PageView` in `jsdom`, covering the half of it that does not need a real
 * browser.
 *
 * `PageView.browser.test.tsx` already states the split: `jsdom` has no
 * layout engine (`getBoundingClientRect` returns zeroes) and no real
 * `HTMLImageElement.decode()`, and both are load-bearing for that file's own
 * tests — the two-cell geometry assertions and the "a real decode actually
 * resolves and paints" assertions. Neither is attempted here.
 *
 * What jsdom *can* answer honestly is everything `PageView` does around a
 * decode rather than the decode itself: the buffered swap gate, monotonic
 * ordering under overlapping attempts, `onShown` reporting, prop
 * pass-through to `pageStyle`, and default wiring for `decodeQueue` and
 * `cohort`. The seam that makes this possible without faking a browser is
 * `makeImage` — documented on `PageViewProps` as exactly this: "a future
 * test of this component would hand in a fake, the same seam
 * `decode.test.ts` already exercises directly against `presentWhenDecoded`".
 * Every buffered test below does that, modelled on `decode.test.ts`'s own
 * `fakeImage` helper.
 *
 * Deliberately left uncovered, and left to the browser project: the default
 * `makeImage` branch (`newImage`, i.e. a real `new Image()`), because
 * exercising it honestly means exercising a real `decode()` — which is
 * exactly the property `jsdom` does not have.
 */

interface ControlledImage {
  image: Decodable
  resolve: () => void
  reject: () => void
}

/** A `makeImage` factory whose decodes settle only when the test says so —
 * `decode.test.ts`'s `fakeImage`, reached through the same prop `PageView`
 * documents for this purpose. */
function controlledImages(): {
  makeImage: ImageFactory
  images: ControlledImage[]
} {
  const images: ControlledImage[] = []
  const makeImage: ImageFactory = () => {
    let resolveFn!: () => void
    let rejectFn!: () => void
    const promise = new Promise<void>((resolve, reject) => {
      resolveFn = resolve
      rejectFn = () => reject(new Error('undecodable'))
    })
    const image: Decodable = { src: '', decode: () => promise }
    images.push({ image, resolve: resolveFn, reject: rejectFn })
    return image
  }
  return { makeImage, images }
}

/** Drains the microtask queue a resolved fake decode runs through —
 * `decodeTo`'s await, the queue, the cohort, and the `setShown` it ends in —
 * inside `act` so the resulting state update is not a warning. */
async function flush(): Promise<void> {
  await act(async () => {
    await new Promise((resolve) => setTimeout(resolve, 0))
  })
}

const imgOf = (host: HTMLElement) =>
  host.querySelector('img') as HTMLImageElement

describe('PageView', () => {
  it('draws the initial src immediately, without starting a decode', () => {
    const { makeImage, images } = controlledImages()
    const host = mount(
      <PageView src="a.png" alt="first page" buffered makeImage={makeImage} />,
    )
    const img = imgOf(host)
    expect(img.getAttribute('src')).toBe('a.png')
    expect(img.alt).toBe('first page')
    expect(img.getAttribute('draggable')).toBe('false')
    // `src === shown` on the very first render, so the effect's guard
    // returns before ever calling `makeImage`.
    expect(images).toHaveLength(0)
  })

  it('omits loading=lazy while buffered, and sets it while unbuffered', () => {
    const buffered = mount(<PageView src="a.png" alt="p" buffered />)
    expect(imgOf(buffered).getAttribute('loading')).toBeNull()

    const unbuffered = mount(<PageView src="a.png" alt="p" buffered={false} />)
    expect(imgOf(unbuffered).getAttribute('loading')).toBe('lazy')
  })

  it.each([
    ['as they come near where the browser anchors its scroll', true, 'lazy'],
    ['all at once where it does not', false, 'eager'],
  ])('fetches the strip’s pages %s', (_, anchors, loading) => {
    vi.stubGlobal('CSS', { supports: () => anchors })
    onTestFinished(() => {
      vi.unstubAllGlobals()
    })
    const strip = mount(
      <PageView src="a.png" alt="p" buffered={false} reserve="1 / 2" />,
    )
    expect(imgOf(strip).getAttribute('loading')).toBe(loading)
    expect(imgOf(strip).getAttribute('fetchpriority')).toBeNull()
    // A page drawn alone moves nothing as it comes.
    const alone = mount(<PageView src="a.png" alt="p" buffered={false} />)
    expect(imgOf(alone).getAttribute('loading')).toBe('lazy')
  })

  it('takes the shape of the image that comes, and the room’s for one that fails', () => {
    const host = mount(
      <PageView src="a.png" alt="p" buffered={false} reserve="1 / 2" />,
    )
    const box = host.firstElementChild as HTMLElement
    const seen = () => [box.style.aspectRatio, imgOf(host).style.aspectRatio]
    expect(seen()).toEqual(['', 'auto 1 / 2'])
    act(() => imgOf(host).dispatchEvent(new Event('load')))
    expect(seen()).toEqual(['', 'auto 1 / 2'])
    rerender(<PageView src="b.png" alt="p" buffered={false} reserve="1 / 2" />)
    act(() => imgOf(host).dispatchEvent(new Event('error')))
    expect(seen()).toEqual(['1 / 2', 'auto 1 / 2'])
    rerender(<PageView src="c.png" alt="p" buffered={false} reserve="1 / 2" />)
    expect(seen()).toEqual(['', 'auto 1 / 2'])
  })

  it('holds the room of a page at its own size until that very page has come', () => {
    const fit = { ...fitModule.defaults, upscaleToFit: false }
    const page = (src: string) => (
      <PageView src={src} alt="p" buffered={false} reserve="1 / 2" fit={fit} />
    )
    const host = mount(page('a.png'))
    const box = host.firstElementChild as HTMLElement
    const seen = () => [box.style.aspectRatio, imgOf(host).style.opacity]
    const drawnAt = () => imgOf(host).style.width
    // Unseen while the box holds it out of its place.
    expect(seen()).toEqual(['1 / 2', '0'])
    expect(imgOf(host).style.aspectRatio).toBe('')
    expect(drawnAt()).toBe('100%')
    act(() => imgOf(host).dispatchEvent(new Event('load')))
    expect(seen()).toEqual(['', ''])
    expect(drawnAt()).toBe('auto')
    // Another edition's page on the same element, which then fails: its words
    // show, in the room it had.
    rerender(page('b.png'))
    expect(seen()).toEqual(['1 / 2', '0'])
    act(() => imgOf(host).dispatchEvent(new Event('error')))
    expect(seen()).toEqual(['1 / 2', ''])
  })

  it('keeps a page at its own size in view while another size of it comes', () => {
    const fit = { ...fitModule.defaults, upscaleToFit: false }
    const page = (src: string) => (
      <PageView src={src} alt="p" buffered={false} reserve="1 / 2" fit={fit} />
    )
    const host = mount(page('/pages/6?w=1024&v=1'))
    const box = host.firstElementChild as HTMLElement
    const seen = () => [box.style.aspectRatio, imgOf(host).style.opacity]
    act(() => imgOf(host).dispatchEvent(new Event('load')))
    rerender(page('/pages/6?w=1536&v=1'))
    expect(seen()).toEqual(['', ''])
    rerender(page('/pages/7?w=1536&v=1'))
    expect(seen()).toEqual(['1 / 2', '0'])
  })

  // The page on screen goes ahead of the prefetch window's `low` images; in
  // scroll mode every page is mounted at once, so none is put first.
  it('asks for the page on screen at high priority while buffered, and leaves scroll mode’s to the browser', () => {
    const buffered = mount(<PageView src="a.png" alt="p" buffered />)
    expect(imgOf(buffered).getAttribute('fetchpriority')).toBe('high')

    const unbuffered = mount(<PageView src="a.png" alt="p" buffered={false} />)
    expect(imgOf(unbuffered).getAttribute('fetchpriority')).toBeNull()
  })

  it('decodes a turn’s page off screen at high priority by default', async () => {
    const made: { src: string; fetchPriority?: string }[] = []
    class RecordingImage {
      src = ''
      fetchPriority?: string
      constructor() {
        made.push(this)
      }
      decode() {
        return Promise.resolve()
      }
    }
    vi.stubGlobal('Image', RecordingImage)
    onTestFinished(() => {
      vi.unstubAllGlobals()
    })
    mount(<PageView src="a.png" alt="p" buffered />)
    rerender(<PageView src="b.png" alt="p" buffered />)
    await flush()
    expect(made.map(({ src, fetchPriority }) => [src, fetchPriority])).toEqual([
      ['b.png', 'high'],
    ])
  })

  it('unbuffered: swaps the shown src immediately, with no decode gate', () => {
    const host = mount(<PageView src="a.png" alt="p" buffered={false} />)
    rerender(<PageView src="b.png" alt="p" buffered={false} />)
    expect(imgOf(host).getAttribute('src')).toBe('b.png')
  })

  it('buffered: holds the outgoing src until the fake decode resolves, then swaps and reports it', async () => {
    const { makeImage, images } = controlledImages()
    const seen: (string | undefined)[] = []
    const onShown = (s: string | undefined) => seen.push(s)
    const host = mount(
      <PageView
        src="a.png"
        alt="p"
        buffered
        makeImage={makeImage}
        onShown={onShown}
      />,
    )
    expect(seen).toEqual(['a.png'])

    rerender(
      <PageView
        src="b.png"
        alt="p"
        buffered
        makeImage={makeImage}
        onShown={onShown}
      />,
    )
    // A decode has started against the new source...
    expect(images).toHaveLength(1)
    expect(images[0]?.image.src).toBe('b.png')
    // ...but nothing is shown until it settles: the old page stays up.
    expect(imgOf(host).getAttribute('src')).toBe('a.png')
    expect(seen).toEqual(['a.png'])

    images[0]?.resolve()
    await flush()

    expect(imgOf(host).getAttribute('src')).toBe('b.png')
    expect(seen).toEqual(['a.png', 'b.png'])
  })

  it('drops an older decode that settles after a newer one already presented', async () => {
    const { makeImage, images } = controlledImages()
    const host = mount(
      <PageView src="a.png" alt="p" buffered makeImage={makeImage} />,
    )

    rerender(<PageView src="b.png" alt="p" buffered makeImage={makeImage} />)
    rerender(<PageView src="c.png" alt="p" buffered makeImage={makeImage} />)
    // One decode attempt per src change, each against its own probe image.
    expect(images).toHaveLength(2)

    // The newer attempt (c) settles first and is drawn.
    images[1]?.resolve()
    await flush()
    expect(imgOf(host).getAttribute('src')).toBe('c.png')

    // The older attempt (b) settles late. Presenting it now would regress
    // the page a reader has already moved past — the whole reason
    // `ordering.ts` exists.
    images[0]?.resolve()
    await flush()
    expect(imgOf(host).getAttribute('src')).toBe('c.png')
  })

  it('drops a decode that settles after src came back to the page already drawn', async () => {
    const { makeImage, images } = controlledImages()
    const host = mount(
      <PageView src="a.png" alt="p" buffered makeImage={makeImage} />,
    )

    rerender(<PageView src="b.png" alt="p" buffered makeImage={makeImage} />)
    // Back to what is on screen before b has decoded: a turn and a turn back.
    // a is drawn already, so no decode starts for it...
    rerender(<PageView src="a.png" alt="p" buffered makeImage={makeImage} />)
    expect(images).toHaveLength(1)

    // ...and b, settling now, is older than the return. Drawn, it would put the
    // page the reader left over the one they came back to, until their next
    // turn.
    images[0]?.resolve()
    await flush()
    expect(imgOf(host).getAttribute('src')).toBe('a.png')
  })

  it('drops a decode that settles while unbuffered, so buffering again resumes from the current src', async () => {
    const { makeImage, images } = controlledImages()
    const host = mount(
      <PageView src="a.png" alt="p" buffered makeImage={makeImage} />,
    )
    rerender(<PageView src="b.png" alt="p" buffered makeImage={makeImage} />)
    expect(images).toHaveLength(1)

    // Unbuffered while b is still decoding, and moved on to c, which is drawn
    // straight away. b settles after that.
    rerender(
      <PageView src="c.png" alt="p" buffered={false} makeImage={makeImage} />,
    )
    images[0]?.resolve()
    await flush()
    expect(imgOf(host).getAttribute('src')).toBe('c.png')

    // Buffered again on c. b is older than c, so it is not what `shown` holds:
    // c stays on screen and nothing needs decoding.
    rerender(<PageView src="c.png" alt="p" buffered makeImage={makeImage} />)
    expect(imgOf(host).getAttribute('src')).toBe('c.png')
    expect(images).toHaveLength(1)
  })

  it('re-syncs shown to src while unbuffered, so a later re-buffer does not resume a stale frame', () => {
    const host = mount(<PageView src="a.png" alt="p" buffered={false} />)
    rerender(<PageView src="b.png" alt="p" buffered={false} />)
    expect(imgOf(host).getAttribute('src')).toBe('b.png')

    // Flip buffered on with the same src: `shown` already equals `src`
    // (kept in sync by the unbuffered branch), so nothing new is drawn.
    rerender(<PageView src="b.png" alt="p" buffered />)
    expect(imgOf(host).getAttribute('src')).toBe('b.png')
  })

  it('draws with fitModule.defaults and a centred hug unless told otherwise', () => {
    const host = mount(<PageView src="a.png" alt="p" buffered={false} />)
    const img = imgOf(host)
    // `fitModule.defaults.upscaleToFit` is true, which is what makes the
    // element fill its box rather than sizing to its own content.
    expect(img.style.width).toBe(
      fitModule.defaults.upscaleToFit ? '100%' : 'auto',
    )
    expect(img.style.objectPosition).toBe('50% 50%')
  })

  it('threads fit and hug straight into the drawn style', () => {
    const host = mount(
      <PageView
        src="a.png"
        alt="p"
        buffered={false}
        fit={{ upscaleToFit: false, upscaleFilter: 'crisp', gap: 0 }}
        hug="left-edge"
      />,
    )
    const img = imgOf(host)
    expect(img.style.width).toBe('auto')
    expect(img.style.objectPosition).toBe('0% 50%')
  })

  it('accepts an explicit decodeQueue and cohort in place of the defaults', async () => {
    const { makeImage, images } = controlledImages()
    const host = mount(
      <PageView
        src="a.png"
        alt="p"
        buffered
        makeImage={makeImage}
        decodeQueue={unboundedDecodeQueue}
        cohort={noCohort}
      />,
    )
    rerender(
      <PageView
        src="b.png"
        alt="p"
        buffered
        makeImage={makeImage}
        decodeQueue={unboundedDecodeQueue}
        cohort={noCohort}
      />,
    )
    images[0]?.resolve()
    await flush()
    expect(imgOf(host).getAttribute('src')).toBe('b.png')
  })
})

describe('PageView, the first page of a pair', () => {
  /** Two held cells sharing one cohort, as `GroupView` draws a pair, and what each reported drawing. */
  function pairOf() {
    const { makeImage, images } = controlledImages()
    const cohort = createCohort()
    const seen: (string | undefined)[] = []
    const pair = (left: string, right: string) => (
      <div>
        {[left, right].map((src, cell) => (
          <PageView
            key={cell}
            src={src}
            alt={src}
            buffered
            holdFirst
            makeImage={makeImage}
            cohort={cohort}
            onShown={(shown) => seen.push(shown)}
          />
        ))}
      </div>
    )
    const host = mount(pair('a.png', 'b.png'))
    const drawn = () =>
      [...host.querySelectorAll('img')].map((img) => img.getAttribute('src'))
    const hidden = () =>
      [...host.querySelectorAll('img')].map(
        (img) => img.style.visibility === 'hidden',
      )
    return { images, seen, pair, drawn, hidden }
  }

  it.each([
    [0, 1],
    [1, 0],
  ])(
    'draws neither half until both have decoded, half %i first',
    async (fast, slow) => {
      const { images, seen, drawn, hidden } = pairOf()
      expect(images.map(({ image }) => image.src)).toEqual(['a.png', 'b.png'])
      expect(drawn()).toEqual([null, null])

      images[fast]?.resolve()
      await flush()
      expect(drawn()).toEqual([null, null])
      // Hidden, or the browser draws the alt text of an image with no source.
      expect(hidden()).toEqual([true, true])
      // Told of as drawing nothing, so a record kept from before this mounted
      // does not go on naming the pages drawn then.
      expect(seen).toEqual([undefined, undefined])

      images[slow]?.resolve()
      await flush()
      expect(drawn()).toEqual(['a.png', 'b.png'])
      expect(hidden()).toEqual([false, false])
      expect(seen).toEqual([undefined, undefined, 'a.png', 'b.png'])
    },
  )

  it('draws both once one half has failed, so a broken page holds nothing back', async () => {
    const { images, drawn, hidden } = pairOf()
    images[0]?.reject()
    await flush()
    expect(drawn()).toEqual([null, null])
    images[1]?.resolve()
    await flush()
    expect(drawn()).toEqual(['a.png', 'b.png'])
    expect(hidden()).toEqual([false, false])
  })

  it('draws the pair turned to when that decodes before the first one, and never goes back', async () => {
    const { images, pair, drawn } = pairOf()
    // A turn comes in a later task than the mount, so it is a cohort of its own.
    await flush()
    rerender(pair('c.png', 'd.png'))
    images[2]?.resolve()
    images[3]?.resolve()
    await flush()
    expect(drawn()).toEqual(['c.png', 'd.png'])
    images[0]?.resolve()
    images[1]?.resolve()
    await flush()
    expect(drawn()).toEqual(['c.png', 'd.png'])
  })

  // One decision is made for both cells, so skipping the cell that changed
  // would skip the only decode its unchanged partner will ever ask for.
  it('still draws a cell whose source stayed when its partner’s changed while both waited for the queue', async () => {
    const { makeImage, images } = controlledImages()
    const queue = createDecodeQueue(1)
    const cohort = createCohort()
    let free!: () => void
    void queue.run(
      () =>
        new Promise<void>((resolve) => {
          free = resolve
        }),
    )
    const cells = (left: string, right: string) => (
      <div>
        {[left, right].map((src, cell) => (
          <PageView
            key={cell}
            src={src}
            alt={src}
            buffered
            holdFirst
            makeImage={makeImage}
            decodeQueue={queue}
            cohort={cohort}
          />
        ))}
      </div>
    )
    const host = mount(cells('b.png', 'a.png'))
    await flush()
    rerender(cells('a.png', 'a.png'))
    await flush()
    free()
    for (let i = 0; i < 4; i++) {
      await flush()
      for (const image of images) image.resolve()
    }
    await flush()
    expect(
      [...host.querySelectorAll('img')].map((img) => img.getAttribute('src')),
    ).toEqual(['a.png', 'a.png'])
  })

  it('skips a pair turned past in the queue, once the first has been drawn', async () => {
    const { makeImage, images } = controlledImages()
    const queue = createDecodeQueue(1)
    const cohort = createCohort()
    const pair = (left: string, right: string) => (
      <div>
        {[left, right].map((src, cell) => (
          <PageView
            key={cell}
            src={src}
            alt={src}
            buffered
            holdFirst
            makeImage={makeImage}
            decodeQueue={queue}
            cohort={cohort}
          />
        ))}
      </div>
    )
    const settleAll = async () => {
      for (let i = 0; i < 4; i++) {
        await flush()
        for (const image of images) image.resolve()
      }
      await flush()
    }
    mount(pair('a.png', 'b.png'))
    await settleAll()

    let free!: () => void
    void queue.run(
      () =>
        new Promise<void>((resolve) => {
          free = resolve
        }),
    )
    rerender(pair('c.png', 'd.png'))
    await flush()
    rerender(pair('e.png', 'f.png'))
    await flush()
    free()
    await settleAll()
    expect(images.map(({ image }) => image.src)).toEqual([
      'a.png',
      'b.png',
      'e.png',
      'f.png',
    ])
  })

  it('holds nothing while unbuffered', () => {
    const { makeImage, images } = controlledImages()
    const host = mount(
      <PageView
        src="a.png"
        alt="p"
        buffered={false}
        holdFirst
        makeImage={makeImage}
      />,
    )
    expect(imgOf(host).getAttribute('src')).toBe('a.png')
    expect(images).toHaveLength(0)
  })
})
