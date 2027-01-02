import { act } from 'react'
import { MemoryRouter } from 'react-router'
import { beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { page, server, userEvent } from 'vitest/browser'
import '../src/index.css'
import type { ServerPosition } from '../src/api'
import { deferred } from './support/async'
import { fakeResolver, whole } from './support/fixtures'
import { frames, scrollNeverEnds, sizeFrame } from './support/motion'
import { mount, unmount } from './support/mount'
import { ON_MAC } from './support/platform'
import { ASKED_WITHIN, servedImages } from './support/servedImages'

/**
 * What each engine makes of the reader's own scroll while the strip's pages
 * load (O136): when it says a scroll has ended, whether it goes on with one
 * as the strip changes size, and which page it holds on to are its own.
 */

const PAGES = 24

const ports = vi.hoisted(() => ({
  getProgressPositions: vi.fn(),
  putProgress: vi.fn(),
  next: false,
  /** The served images of the case under way, and each page's size. */
  served: { run: '', size: (_page: number): [number, number] => [600, 900] },
}))

vi.mock('../src/resolver', () => ({
  ensureWasmInit: async () => undefined,
  wasmResolver: async () => {
    const pairs: Record<string, number> = {}
    for (let i = 0; i < PAGES; i++) {
      pairs[`raw|en|${i}`] = i
      pairs[`en|raw|${i}`] = i
    }
    return fakeResolver({ raw: whole(PAGES), en: whole(PAGES) }, pairs)
  },
}))

vi.mock('../src/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/api')>()),
  pageUrl: (_work: string, _edition: string, index: number, edge?: number) => {
    const { run, size } = ports.served
    const [w, h] = size(index)
    return `/served-image.svg?run=${run}&image=${index}&width=${w}&height=${h}${edge ? `&w=${edge}` : ''}`
  },
  putProgress: ports.putProgress,
  getProgressState: async (work: string) => ({
    positions: await ports.getProgressPositions(work),
  }),
  getProgressPositions: ports.getProgressPositions,
  getSidecarWithEtag: async () => ({
    json: JSON.stringify({
      work: { reading: 'ltr' },
      editions: { raw: {}, en: {} },
      hub: 'raw',
      alignments: [{ from: 'raw', to: 'en', quality: { verdict: 'sound' } }],
    }),
    etag: 's1',
  }),
  getNotes: async (work: string) => ({ doc: { work, notes: [] }, etag: 'n1' }),
}))

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  // What says that an edition asked for is no book, and may open at its place.
  work: async (slug: string) => ({
    id: 1,
    slug,
    title: 'Volume One',
    volume: 1,
    series: ports.next ? { id: 41, title: 'Volumes' } : undefined,
    aligned: true,
    pages: PAGES,
    editions: ['raw', 'en'].map((key) => ({
      key,
      label: key,
      members: 1,
      pages: PAGES,
      missing: 0,
      cover: '/served-image.svg?run=none&image=0&width=60&height=90',
    })),
    opens: 'raw',
    unread: false,
    alignments: [],
  }),
  oneSeries: async () => ({
    works: [
      { slug: ports.served.run, volume: 1, title: 'Volume One' },
      {
        slug: 'vol-2',
        volume: 2,
        title: 'Volume Two',
        editions: [{ key: 'raw' }],
      },
    ],
  }),
}))

const { default: App } = await import('../src/App')

let cases = 0

beforeEach(() => {
  vi.resetAllMocks()
  localStorage.clear()
  localStorage.setItem('taiyaku.prefs.layout', '{"mode":"scroll"}')
  ports.putProgress.mockResolvedValue({ kind: 'saved' })
})

interface Opening {
  slot?: number
  next?: boolean
  places?: ServerPosition[]
  edition?: string
  width?: number
  height?: number
  size?: (page: number) => [number, number]
  /** The pages held back until `release`. */
  held?: number[]
}

async function open({
  slot = 6,
  next = false,
  places = [{ edition: 'raw', slot, updated: 'now' }],
  edition,
  width = 400,
  height = 800,
  size = () => [600, 860],
  held = [],
}: Opening = {}) {
  // The runner keeps the engines' runs together, and they run side by side.
  const run = `strip-${server.browser}-${++cases}`
  ports.next = next
  ports.served = { run, size }
  await servedImages.serve(run, held)
  onTestFinished(() => servedImages.stop(run))
  ports.getProgressPositions.mockResolvedValue(places)
  await page.viewport(width, height)
  const host = mount(
    <MemoryRouter>
      <div style={{ position: 'fixed', inset: 0 }}>
        <App
          work={run}
          onVolumeTransition={next ? vi.fn() : undefined}
          handoff={edition ? { startEdition: edition } : undefined}
          onLeave={() => {}}
        />
      </div>
    </MemoryRouter>,
  )
  await expect.poll(() => images().length, ASKED_WITHIN).toBe(PAGES)
  return {
    run,
    leave: () => unmount(host),
    release: (...pages: number[]) =>
      Promise.all(pages.map((at) => servedImages.release(run, at))),
  }
}

const area = () => document.querySelector<HTMLElement>('.page-area')!
const groups = () => [
  ...document.querySelectorAll<HTMLElement>(
    '[data-comic-scroll-slot], [data-comic-scroll-final]',
  ),
]
const images = () => groups().map((group) => group.querySelector('img')!)
/** How far the page of `slot` starts below the top of the strip's box. */
const below = (slot: number) =>
  groups()[slot].getBoundingClientRect().top -
  area().getBoundingClientRect().top
const came = (slot: number) => images()[slot].naturalWidth > 0
const comes = (...slots: number[]) =>
  expect
    .poll(() => slots.filter((slot) => !came(slot)), ASKED_WITHIN)
    .toEqual([])
const wait = (ms: number) =>
  act(async () => {
    await new Promise((r) => setTimeout(r, ms))
  })
const saved = () => ports.putProgress.mock.calls.map(([, at]) => at)
const from = (first: number, last = PAGES - 1) =>
  Array.from({ length: last - first + 1 }, (_, i) => first + i)
const toEnd = () => area().scrollHeight - area().clientHeight - area().scrollTop

/** Said of a finger by script, since only Chromium can be given a real one. */
const finger = (type: 'touchstart' | 'touchend', on: Element = area()) =>
  on.dispatchEvent(
    Object.assign(new Event(type, { bubbles: true }), {
      touches: type === 'touchend' ? [] : [{ clientY: 100, target: on }],
      changedTouches: [],
    }),
  )
/** By `by` pixels in each of `steps` frames. */
async function steps(count: number, by: number) {
  for (let step = 0; step < count; step += 1) {
    area().scrollTop += by
    await frames(1)
  }
}

const press = async (key: string) => {
  area().focus({ preventScroll: true })
  await userEvent.keyboard(key)
}
const wheel = (y: number, x = 0) => userEvent.wheel(area(), { delta: { x, y } })

async function wheelAsPageComes(slot: number, y: number, x = 0, height = 460) {
  await comes(slot, slot + 1)
  await wait(300)
  const at = below(slot)
  let waits = false
  // Ahead of the strip's own listeners, which put it back for that page.
  window.addEventListener(
    'wheel',
    (event) => {
      waits = event.cancelable
      groups()[3].style.height = `${height}px`
    },
    { capture: true, once: true, passive: true },
  )
  await wheel(y, x)
  await wait(600)
  // Chromium begins a wheel's scroll without waiting for the page where no
  // listener could stop it, and then the strip put back can end that scroll.
  if (server.browser === 'chromium') expect(waits).toBe(true)
  return at - below(slot)
}

describe('a scroll of the reader’s while pages come', () => {
  it('finishes by a wheel in whose frame a page above came and shortened the strip past the reader', async () => {
    await open({
      slot: 22,
      next: true,
      held: from(0, 21),
      size: () => [600, 900],
    })
    await wheelAsPageComes(22, 700, 0, 120)
    expect(toEnd()).toBeLessThan(2)
    await expect.poll(() => saved().length, ASKED_WITHIN).toBe(1)
    expect(saved()[0].end).toBeDefined()
    const offer = page.getByRole('button', {
      name: 'End of Vol. 1. Next volume: Volume Two. Activate to open.',
    })
    // Check at once: polling for absence could outlast an unwanted offer.
    expect(offer.query()).toBeNull()
    await wheel(700)
    await expect.element(offer).toBeVisible()
  })

  it.each([
    ['End', 21, () => press('{End}')],
    ['Page Down', 22, () => press('{PageDown}')],
    ['a wheel', 22, () => wheel(700)],
  ] as const)(
    'takes %s for a finish where the browser’s own move ends just after it',
    async (_, slot, move) => {
      await open({ slot })
      await comes(...from(0))
      await wait(400)
      expect(saved()).toEqual([])
      // What an engine says of the move it made as a page above came, heard
      // after the reader's input, whose listeners have run by the time it is
      // at the window, and before their scroll has begun.
      const stray = () => area().dispatchEvent(new Event('scrollend'))
      window.addEventListener('keydown', stray, { once: true })
      window.addEventListener('wheel', stray, { once: true })
      await move()
      await expect.poll(() => saved().length, ASKED_WITHIN).toBe(1)
      expect(saved()[0].end).toBeDefined()
    },
  )

  /** Every page that is left, one after another, each a trip to the runner. */
  async function rest(release: (...pages: number[]) => Promise<unknown>) {
    for (const at of from(0)) await release(at)
  }

  it.each([3, 12, 20])(
    'gets to the end by End from page %i and finishes, as pages come all the way',
    async (slot) => {
      const { release } = await open({ slot, held: from(0) })
      await release(slot, slot + 1)
      await comes(slot, slot + 1)
      const coming = rest(release)
      await press('{End}')
      await coming
      await comes(...from(0))
      await expect.poll(() => saved().length, ASKED_WITHIN).toBe(1)
      expect(saved()[0].end).toBeDefined()
      expect(toEnd()).toBeLessThan(2)
    },
  )

  it('finishes by End where its scroll is cut short and pages go on coming for a while', async () => {
    await open({ slot: 12 })
    await comes(...from(0))
    await wait(400)
    // Longer than a key counts for with nothing moving.
    const until = performance.now() + 900
    let height = groups()[0].offsetHeight
    let next = 0
    const come = () => {
      groups()[0].style.height = `${--height}px`
      if (performance.now() < until) next = requestAnimationFrame(come)
    }
    area().addEventListener(
      'scroll',
      () => {
        area().scrollTo({ top: area().scrollTop, behavior: 'instant' })
        come()
      },
      { once: true },
    )
    try {
      await press('{End}')
      await expect.poll(() => saved().length, ASKED_WITHIN).toBe(1)
      expect(saved()[0].end).toBeDefined()
      expect(toEnd()).toBeLessThan(2)
    } finally {
      // The strip is gone once the test ends, and a frame after that throws.
      cancelAnimationFrame(next)
    }
  })

  it.each([
    ['Page Down', () => press('{PageDown}'), 300],
    ['a wheel', () => wheel(400), 399],
  ] as const)(
    'goes all the way %s takes it as pages above come, and puts them right after',
    async (_, move, atLeast) => {
      const { release } = await open({
        slot: 12,
        height: 600,
        size: (page) => (page < 12 ? [600, 700] : [600, 900]),
        held: from(0, 11),
      })
      await comes(12, 13)
      await wait(300)
      const at = below(12)
      const above = groups()[11].offsetHeight
      const done = new Promise<void>((resolve) => {
        area().addEventListener('scroll', () => resolve(), { once: true })
      })
      const coming = done.then(() => release(11, 10, 9))
      await move()
      await coming
      await comes(9, 10, 11)
      await wait(400)
      expect(at - below(12)).toBeGreaterThan(atLeast)
      expect(at - below(12)).toBeLessThan(600)
      // Its room is held for the scroll alone.
      expect(groups()[11].style.height).toBe('')
      expect(groups()[11].offsetHeight).toBeLessThan(above - 100)
    },
  )

  it('gets to the start by Home as pages come all the way', async () => {
    const { release } = await open({ slot: 14, held: from(0) })
    await release(14, 15)
    await comes(14, 15)
    const coming = rest(release)
    await press('{Home}')
    await coming
    await comes(...from(0))
    await expect.poll(() => area().scrollTop).toBe(0)
  })
})

describe('a finish by an input of the reader’s', () => {
  /** Longer than an input counts for with nothing moving. */
  const LONG = 400
  const busy = (ms: number) => {
    const until = performance.now() + ms
    while (performance.now() < until);
  }
  const once = (type: string, run: () => void, capture = false) => {
    window.addEventListener(type, run, { once: true, capture })
    onTestFinished(() => window.removeEventListener(type, run, capture))
  }
  const inputs = {
    'Page Down': () => press('{PageDown}'),
    'a wheel': () => wheel(450),
  }
  const inView = () => below(PAGES - 1) < area().clientHeight - 1

  /** The page before the last on screen, and none of the last. */
  async function openShort() {
    await open({ slot: PAGES - 2, height: 500 })
    await comes(...from(0))
    await wait(400)
    expect(inView()).toBe(false)
  }

  const stalls = {
    // At the window the reader's own listeners have run.
    'right after it': () => {
      once('keydown', () => busy(LONG))
      once('wheel', () => busy(LONG))
    },
    'as its scroll begins': () => once('scroll', () => busy(LONG), true),
    'in every frame': () => {
      let on = true
      const frame = () => {
        if (!on) return
        busy(LONG)
        requestAnimationFrame(frame)
      }
      const begin = () => requestAnimationFrame(frame)
      once('keydown', begin)
      once('wheel', begin)
      onTestFinished(() => {
        on = false
      })
    },
  }
  /**
   * Chromium drops the smooth scroll of a key where every frame takes 200 ms or
   * more, on a plain page too. On macOS the strip then never moves, so there is
   * no finish to save; on Linux it still gets to its end.
   */
  const dropped = (input: string, stall: string) =>
    server.browser === 'chromium' &&
    ON_MAC &&
    input === 'Page Down' &&
    stall === 'in every frame'
  it.each(
    Object.keys(inputs).flatMap((input) =>
      Object.keys(stalls)
        .filter((stall) => !dropped(input, stall))
        .map((stall) => [input, stall]),
    ) as [keyof typeof inputs, keyof typeof stalls][],
  )('is saved after %s where the page is busy %s', async (input, stall) => {
    await openShort()
    stalls[stall]()
    await inputs[input]()
    await expect.poll(inView, ASKED_WITHIN).toBe(true)
    await expect.poll(() => saved().length, ASKED_WITHIN).toBe(1)
    expect(saved()[0].end).toBeDefined()
  })

  it.each(
    Object.keys(inputs).flatMap((input) => [
      [input, 'at once', 0],
      [input, 'after a busy moment', LONG],
    ]) as [keyof typeof inputs, string, number][],
  )(
    'is not saved where script moves the strip well after %s that scrolled nothing, its frames drawn %s',
    async (input, _, ms) => {
      await openShort()
      const { style, scrollTop } = area()
      // Script still scrolls it, and with no bar its size stays the same.
      style.scrollbarWidth = 'none'
      style.overflow = 'hidden'
      await frames(2)
      let heard = false
      for (const type of ['keydown', 'wheel'])
        once(type, () => {
          heard = true
          busy(ms)
        })
      await inputs[input]()
      await expect.poll(() => heard).toBe(true)
      await wait(LONG)
      await frames(10)
      expect(area().scrollTop).toBe(scrollTop)
      area().scrollTop += 450
      await expect.poll(inView).toBe(true)
      // Past the wait before a place is written.
      await wait(700)
      expect(saved()).toEqual([])
    },
  )
})

describe('a finish taken back by a scroll', () => {
  /** The first page on screen, less than a pixel of one not counted. */
  const shown = () =>
    groups().findIndex(
      (group, slot) => below(slot) + group.getBoundingClientRect().height > 1,
    )
  const lastGone = () => below(PAGES - 1) >= area().clientHeight
  const stands = async () => {
    for (let still = 0, was = -1; still < 20; ) {
      await frames(1)
      still = area().scrollTop === was ? still + 1 : 0
      was = area().scrollTop
    }
  }
  /** Longer than a scroll is followed at rest, and a save then waits. */
  const settled = async () => {
    await stands()
    await wait(700)
  }

  /** Ended by End and saved so, all but `held` there. Four pages fill the view. */
  async function finished(held: number[] = [], opening: Opening = {}) {
    const strip = await open({
      slot: 12,
      size: () => [600, 300],
      held,
      ...opening,
    })
    await comes(...from(0).filter((slot) => !held.includes(slot)))
    await wait(400)
    await press('{End}')
    await expect.poll(() => saved().at(-1)?.end, ASKED_WITHIN).toBeDefined()
    await stands()
    expect(toEnd()).toBeLessThan(2)
    expect(saved()).toHaveLength(1)
    return strip
  }

  it.each([
    ['Home', () => press('{Home}'), 0, 0],
    ['Page Up', () => press('{PageUp}'), 15, 17],
    ['a wheel', () => wheel(-700), 16, 17],
  ] as const)(
    'saves the page %s comes to rest at, and none for the next scroll',
    async (_, scroll, first, last) => {
      await finished()
      await scroll()
      await expect.poll(lastGone).toBe(true)
      await settled()
      expect(shown()).toBeGreaterThanOrEqual(first)
      expect(shown()).toBeLessThanOrEqual(last)
      expect(saved().at(-1)).toMatchObject({ edition: 'raw', slot: shown() })
      expect(saved().at(-1).end).toBeUndefined()
      const before = saved().length
      const at = shown()
      await wheel(at > 4 ? -900 : 900)
      await expect.poll(shown).not.toBe(at)
      await settled()
      expect(saved()).toHaveLength(before)
    },
  )

  it('saves the page Home comes to rest at while pages above come', async () => {
    const { release } = await finished(from(0, 11))
    const begun = new Promise<void>((resolve) => {
      area().addEventListener('scroll', () => resolve(), { once: true })
    })
    const coming = begun.then(async () => {
      for (const slot of from(0, 11).reverse()) await release(slot)
    })
    await press('{Home}')
    await coming
    await comes(...from(0))
    await settled()
    expect(area().scrollTop).toBe(0)
    expect(saved().at(-1)).toMatchObject({ edition: 'raw', slot: 0 })
  })

  /**
   * Back by a wheel, on for `steps` frames more once the last page is out of
   * view, as a long glide goes, and `each` in every one of them.
   */
  async function glide(steps: number, each: (step: number) => void = () => {}) {
    // A step by script ends in a `scrollend`, and a glide does not till it is over.
    scrollNeverEnds()
    await wheel(-300)
    await expect.poll(lastGone).toBe(true)
    for (let step = 0; step < steps; step += 1) {
      each(step)
      area().scrollTop -= 20
      await frames(1)
    }
  }

  it('saves it taken back while the scroll goes on, and then the page it rests at', async () => {
    await finished()
    let going = false
    ports.putProgress.mockImplementationOnce(async () => {
      going = true
      return { kind: 'saved' }
    })
    let meanwhile = 0
    await glide(150, () => {
      if (going) meanwhile += 1
    })
    expect(meanwhile).toBeGreaterThan(20)
    expect(saved()[1].end).toBeUndefined()
    await settled()
    expect(saved().at(-1)).toMatchObject({ edition: 'raw', slot: shown() })
    expect(saved().at(-1).slot).toBeLessThan(10)
  })

  it.each([
    ['opens the banner', 'raw', 2, true],
    ['was on screen', 'en', undefined, false],
  ] as const)(
    'leaves another device’s place that %s on the way',
    async (_, edition, slot, offered) => {
      const own = { edition: 'en', slot: 12, updated: 't1', save: 's-en' }
      await finished([], { places: [own], edition: 'en' })
      let refused = -1
      ports.putProgress.mockImplementationOnce(async () => {
        refused = shown()
        return {
          kind: 'conflict',
          positions: [
            {
              edition,
              slot: slot ?? refused + 1,
              updated: 't2',
              save: 's-other',
            },
            ...(edition === 'raw' ? [own] : []),
          ],
        }
      })
      await glide(150)
      await settled()
      expect(refused).toBeGreaterThan(shown() + 2)
      expect(document.querySelector('.position-conflict-banner') !== null).toBe(
        offered,
      )
      expect(saved()).toHaveLength(2)
    },
  )

  it('leaves another device’s place on screen as it came to rest', async () => {
    const own = { edition: 'en', slot: 12, updated: 't1', save: 's-en' }
    await finished([], { places: [own], edition: 'en' })
    const asked = deferred<void>()
    const stored: unknown[] = []
    // As the server does: a save that knows nothing of the other is refused.
    ports.putProgress.mockImplementation(async (_, body) => {
      const first = saved().length === 2
      if (first) await asked.promise
      if (!first && body.knew?.en?.includes('s-other')) {
        stored.push(body)
        return { kind: 'saved' }
      }
      const place = { edition: 'en', updated: 't2', save: 's-other' }
      return {
        kind: 'conflict',
        positions: [{ ...place, slot: shown() + 1 }],
      }
    })
    await glide(40)
    // At rest, and its page not yet sent.
    await wait(260)
    asked.resolve()
    await settled()
    expect(saved().length).toBeGreaterThan(1)
    expect(stored).toEqual([])
    expect(document.querySelector('.position-conflict-banner')).toBeNull()
  })

  it('saves the page it rests at where a finger held it still on the way', async () => {
    await finished()
    finger('touchstart')
    await glide(20)
    await wait(600)
    const held = shown()
    await steps(40, -20)
    finger('touchend')
    await settled()
    expect(shown()).toBeLessThan(held - 2)
    expect(saved().at(-1)).toMatchObject({ edition: 'raw', slot: shown() })
    const before = saved().length
    await wheel(900)
    await settled()
    expect(saved()).toHaveLength(before)
  })

  it('saves the page of a turn on the way', async () => {
    await finished()
    await glide(30)
    area().dispatchEvent(
      new KeyboardEvent('keydown', { key: 'ArrowLeft', bubbles: true }),
    )
    await wait(1200)
    expect(Math.abs(below(11))).toBeLessThan(2)
    expect(saved().at(-1)).toMatchObject({ edition: 'raw', slot: 11 })
  })

  it('is a finish again where End goes back to it on the way', async () => {
    await finished()
    await press('{Home}')
    await expect.poll(lastGone).toBe(true)
    await press('{End}')
    await expect.poll(toEnd).toBeLessThan(2)
    await settled()
    expect(saved().at(-1)?.end).toBeDefined()
  })

  it.each([
    ['hides the tab', () => window.dispatchEvent(new Event('pagehide'))],
    ['leaves the volume', undefined],
  ] as const)('is saved where the reader %s on the way', async (_, go) => {
    const { leave } = await finished()
    const left = new Promise<unknown[]>((resolve) => {
      const onScroll = async () => {
        if (!lastGone()) return
        area().removeEventListener('scroll', onScroll)
        // Judged in the next frame.
        await frames(2)
        ;(go ?? leave)()
        resolve(saved().slice(1))
      }
      area().addEventListener('scroll', onScroll)
    })
    await press('{Home}')
    const saves = await left
    expect(saves).toHaveLength(1)
    expect(saves[0]).not.toHaveProperty('end')
    await wait(700)
    if (!go) expect(saved()).toHaveLength(2)
  })
})

describe('the strip near its end as pages above come shorter', () => {
  /** Slot 21 of 24, with every page above still to come, and half as tall. */
  const near = async () => {
    const strip = await open({
      slot: 21,
      size: (page) => (page < 21 ? [600, 450] : [600, 900]),
      held: from(0, 20),
    })
    await comes(...from(21))
    await wait(400)
    return { ...strip, at: below(21) }
  }

  it('stays where Page Down took it, in every frame', async () => {
    const { release, at } = await near()
    let furthest = 0
    const shown = groups()[21]
    const box = area()
    // Told of as a frame is painted, once all that places it has run, till the
    // reader is taken down.
    const watch = () => {
      const frame = new IntersectionObserver(
        ([page]) => {
          frame.disconnect()
          if (!shown.isConnected || !page.rootBounds) return
          const top = page.boundingClientRect.top - page.rootBounds.top
          furthest = Math.max(furthest, at - top)
          watch()
        },
        { root: box },
      )
      frame.observe(shown)
    }
    watch()
    await press('{PageDown}')
    await expect.poll(() => at - below(21)).toBeGreaterThan(300)
    await release(...from(0, 20))
    await comes(...from(0))
    await wait(600)
    // As far as the key goes, and no page more.
    expect(furthest).toBeLessThan(800)
    expect(furthest).toBeGreaterThan(300)
    expect(at - below(21)).toBeGreaterThan(300)
    expect(toEnd()).toBeGreaterThan(100)
  })

  /** On by a wheel and, once it has ended, back by one as `come` come. */
  async function onAndBack(come: number[]) {
    const { release, at } = await near()
    await release(...from(0, 20).filter((slot) => !come.includes(slot)))
    await comes(...from(0).filter((slot) => !come.includes(slot)))
    await wait(400)
    await wheel(700)
    await expect.poll(() => at - below(21)).toBeGreaterThan(690)
    await wait(600)
    expect(saved().at(-1)?.end).toBeDefined()
    const begun = new Promise<void>((resolve) => {
      area().addEventListener('scroll', () => resolve(), { once: true })
    })
    const coming = begun.then(() => release(...come))
    await wheel(-700)
    await coming
    await comes(...from(0))
    await wait(600)
    return at - below(21)
  }

  it('comes back by a wheel as far as one took it on, and takes back the finish', async () => {
    expect(Math.abs(await onAndBack(from(0, 17)))).toBeLessThan(3)
    expect(saved().at(-1)?.end).toBeUndefined()
  })

  it('is taken no further on by a wheel back, where the pages next to the reader’s come too', async () => {
    const past = await onAndBack(from(0, 20))
    // WebKit gives up the rest of that wheel (O1078).
    if (server.browser !== 'webkit') expect(Math.abs(past)).toBeLessThan(3)
    expect(past).toBeLessThan(701)
  })
})

describe('a scroll with the position banner up', () => {
  const banner = () => document.querySelector('.position-conflict-banner')
  const places = (slot: number) =>
    [
      { edition: 'raw', slot: 2, updated: 't2', save: 's-raw-2' },
      { edition: 'en', slot, updated: 't1', save: 's-en' },
    ] satisfies ServerPosition[]

  /** Opened a page before `slot`, turned to it, and the turn's save refused. */
  async function refused(slot: number, opening: Opening) {
    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: places(slot - 1),
    })
    const strip = await open({
      places: places(slot - 1),
      edition: 'en',
      ...opening,
    })
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(banner, ASKED_WITHIN).not.toBeNull()
    return strip
  }

  it.each([
    ['End', 13, () => press('{End}')],
    ['Page Down', 22, () => press('{PageDown}')],
    ['a wheel', 22, () => wheel(700)],
  ] as const)(
    'answers it by %s, and finishes once the last page has come',
    async (_, slot, move) => {
      const { release } = await refused(slot, { held: from(0) })
      await release(slot)
      await comes(slot)
      await wait(300)
      const coming = release(...from(0, PAGES - 2))
      await move()
      await coming
      await expect.poll(toEnd, ASKED_WITHIN).toBeLessThan(2)
      await wait(600)
      // Till the last page is seen the volume is not read to its end.
      expect(banner()).toBeNull()
      expect(saved().at(-1)?.end).toBeUndefined()
      await release(PAGES - 1)
      await expect.poll(() => saved().at(-1)?.end, ASKED_WITHIN).toBeDefined()
      expect(toEnd()).toBeLessThan(2)
    },
  )

  it.each([
    ['a wheel back', () => wheel(-100)],
    [
      'Close',
      () => userEvent.click(page.getByRole('button', { name: 'Close' })),
    ],
  ])(
    'is not one where End still takes the strip on from before it opened, and %s then saves the finish once',
    async (_, answer) => {
      const refusal = deferred<unknown>()
      ports.putProgress.mockReturnValueOnce(refusal.promise)
      const { release } = await open({
        places: places(15),
        edition: 'en',
        size: (page) => (page === PAGES - 1 ? [600, 2600] : [600, 860]),
        held: [PAGES - 1],
      })
      await comes(...from(0, PAGES - 2))
      await userEvent.keyboard('{ArrowRight}')
      await expect.poll(() => saved().length, ASKED_WITHIN).toBe(1)
      await press('{End}')
      await expect.poll(toEnd).toBeLessThan(2)
      await wait(600)
      refusal.resolve({ kind: 'conflict', positions: places(15) })
      await expect.poll(banner).not.toBeNull()
      const at = below(PAGES - 1)
      await release(PAGES - 1)
      await comes(PAGES - 1)
      await expect.poll(() => at - below(PAGES - 1)).toBeGreaterThan(1000)
      await wait(700)
      expect(banner()).not.toBeNull()
      expect(saved()).toHaveLength(1)
      await answer()
      await wait(700)
      expect(banner()).toBeNull()
      expect(
        saved()
          .slice(1)
          .filter(({ end }) => end),
      ).toHaveLength(1)
      expect(saved().at(-1)?.end).toBeDefined()
    },
  )

  it('saves the page a drag that answers it rests at, held still on the way', async () => {
    await refused(12, { size: () => [600, 300] })
    await comes(...from(0))
    await wait(400)
    finger('touchstart')
    await steps(10, 20)
    expect(banner()).toBeNull()
    await wait(600)
    const { scrollTop } = area()
    await steps(40, 20)
    finger('touchend')
    await wait(700)
    expect(area().scrollTop).toBeGreaterThan(scrollTop + 700)
    const top = from(0).find(
      (slot) => below(slot) + groups()[slot].offsetHeight > 1,
    )
    expect(saved().at(-1)).toMatchObject({ edition: 'en', slot: top })
  })

  it.each([0, 5])(
    'goes the whole way of a wheel in whose frame a page above came (%i px across)',
    async (x) => {
      await refused(12, {
        size: (page) => (page < 12 ? [600, 700] : [600, 900]),
        held: from(0, 11),
      })
      const moved = await wheelAsPageComes(12, 300, x)
      expect(moved).toBeGreaterThan(290)
      expect(moved).toBeLessThan(310)
      expect(banner()).toBeNull()
      await expect.poll(() => saved().length, ASKED_WITHIN).toBe(2)
      expect(saved()[1]).toMatchObject({ edition: 'en', slot: 12 })
      expect(saved()[1].end).toBeUndefined()
    },
  )

  it('answers by a wheel in whose frame a page above came and took as much off the offset', async () => {
    // A loaded page keeps its height when the strip lets go of the rest.
    await refused(12, { size: () => [600, 900] })
    await comes(...from(0))
    const top = area().scrollTop
    const moved = await wheelAsPageComes(12, 140)
    expect(area().scrollTop).toBe(top)
    expect(moved).toBeCloseTo(140, 0)
    expect(banner()).toBeNull()
    await expect.poll(() => saved().length, ASKED_WITHIN).toBe(2)
    expect(saved()[1]).toMatchObject({ edition: 'en', slot: 12 })
  })

  // As a screen reader scrolls: by no input, and here told of by no event yet.
  it('answers by what was scrolled before a wheel at the end, in whose frame a page above came', async () => {
    await refused(22, { next: true, size: () => [600, 900] })
    await comes(...from(0))
    window.addEventListener(
      'wheel',
      () => {
        area().scrollTop += toEnd()
      },
      { capture: true, once: true },
    )
    const moved = await wheelAsPageComes(22, 300, 0, 740)
    expect(moved).toBeGreaterThan(100)
    expect(toEnd()).toBeLessThan(2)
    expect(banner()).toBeNull()
  })

  it('saves the page a scroll comes to that goes on from a wheel in whose frame a page above came', async () => {
    await refused(8, { size: () => [600, 900] })
    await comes(...from(0))
    area().addEventListener(
      'scroll',
      async () => {
        // Of the strip put back for that page.
        area().dispatchEvent(new Event('scrollend'))
        for (let i = 0; i < 10; i += 1) {
          await frames(1)
          area().scrollTop += 100
        }
      },
      { once: true },
    )
    await wheelAsPageComes(8, 300)
    await expect.poll(() => saved().at(-1)?.slot, ASKED_WITHIN).toBe(10)
  })
})

it('takes End for a finish in a window turned on the way', async () => {
  await open({ slot: 5 })
  await comes(...from(0))
  await wait(400)
  // Asked of the runner, the turn could come once the strip is at its end.
  area().addEventListener(
    'scroll',
    () => sizeFrame({ width: 800, height: 400 }),
    { once: true },
  )
  await press('{End}')
  await expect.poll(() => saved().at(-1)?.end, ASKED_WITHIN).toBeDefined()
  expect([innerWidth, innerHeight]).toEqual([800, 400])
  expect(toEnd()).toBeLessThan(2)
})

it('takes End for a finish in a window that loses the focus on the way', async () => {
  await open({ slot: 5 })
  await comes(...from(0))
  await wait(400)
  area().addEventListener(
    'scroll',
    () => window.dispatchEvent(new Event('blur')),
    { once: true },
  )
  await press('{End}')
  await expect.poll(() => saved().at(-1)?.end, ASKED_WITHIN).toBeDefined()
  expect(toEnd()).toBeLessThan(2)
})

describe('an input that scrolls nothing', () => {
  const banner = () => document.querySelector('.position-conflict-banner')
  const inputs = {
    'a sideways wheel': () => wheel(0, 60),
    'a finger': async (read: number) => {
      images()[read].dispatchEvent(new Event('touchmove', { bubbles: true }))
    },
    'a press on the scrollbar': async () => {
      area().dispatchEvent(
        new PointerEvent('pointerdown', {
          bubbles: true,
          pointerType: 'mouse',
        }),
      )
    },
  }

  // Each engine rounds the strip's place in its own way, so which of these
  // would leave a part of the page before in view is its own too.
  it.each([
    [390, 844, 7, 'a sideways wheel'],
    [393, 852, 8, 'a finger'],
    [411, 731, 7, 'a sideways wheel'],
    [411, 731, 7, 'a finger'],
    [411, 731, 7, 'a press on the scrollbar'],
    [430, 932, 7, 'a sideways wheel'],
    [430, 932, 7, 'a finger'],
    [820, 1180, 8, 'a press on the scrollbar'],
    [1280, 720, 10, 'a finger'],
    [1440, 900, 8, 'a sideways wheel'],
  ] as const)(
    'keeps the page, the banner and the place as the page above comes, %i by %i, page %i, after %s',
    async (width, height, read, input) => {
      const places = [
        { edition: 'raw', slot: 2, updated: 't2', save: 's-raw-2' },
        { edition: 'en', slot: read - 1, updated: 't1', save: 's-en' },
      ] satisfies ServerPosition[]
      ports.putProgress.mockResolvedValueOnce({
        kind: 'conflict',
        positions: places,
      })
      const { release } = await open({
        places,
        edition: 'en',
        width,
        height,
        size: (page) => (page === read - 1 ? [1200, 2600] : [1115, 1600]),
        held: [read - 1],
      })
      await userEvent.keyboard('{ArrowRight}')
      await expect.poll(banner, ASKED_WITHIN).not.toBeNull()
      // A page above moves this one till the strip is put back, later in the
      // same frame: read in between, it stands where it is never drawn.
      await comes(...from(0).filter((slot) => slot !== read - 1))
      await wait(500)
      await frames(2)
      // Never short of it, not by a part of a pixel.
      expect(below(read)).toBeLessThan(0.01)
      expect(below(read)).toBeGreaterThan(-1.01)
      await inputs[input](read)
      await wait(200)
      await release(read - 1)
      await comes(read - 1)
      await wait(400)
      expect(Math.abs(below(read))).toBeLessThan(2)
      expect(banner()).not.toBeNull()
      expect(saved()).toHaveLength(1)
    },
  )
})

describe('a page above that comes just before the next frame', () => {
  const READ = 8
  const banner = () => document.querySelector('.position-conflict-banner')
  const place = (edition: string, slot: number, save: string) =>
    ({ edition, slot, updated: save, save }) satisfies ServerPosition

  const raw = place('raw', 2, 's-raw')

  /** Turned to the page `READ`, every page but `held` there and the turn's save not yet answered. */
  async function turned(other: ServerPosition, held: number[] = []) {
    const own = place('en', READ - 1, 's-en')
    const positions = [other, own]
    const answer = deferred<unknown>()
    ports.putProgress.mockReturnValueOnce(answer.promise)
    const { leave } = await open({ places: [own], edition: 'en', held })
    await comes(...from(0).filter((slot) => !held.includes(slot)))
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(saved, ASKED_WITHIN).toHaveLength(1)
    await frames(2)
    return {
      leave,
      /** The answer, all that follows from it done before another frame. */
      refuse: async (told = positions) => {
        answer.resolve({ kind: 'conflict', positions: told })
        for (let i = 0; i < 50; i += 1) await Promise.resolve()
      },
    }
  }

  /** What a page above does to the strip as it comes, not laid out yet. */
  const grows = (slot: number, by = 260) => {
    const { height } = groups()[slot].getBoundingClientRect()
    return () => {
      groups()[slot].style.height = `${height + by}px`
    }
  }

  const finger = () =>
    images()[READ].dispatchEvent(new Event('touchmove', { bubbles: true }))

  /** One more page above, once the hold has ended: the browser makes up for it. */
  async function another() {
    const moved = new Promise<void>((resolve) => {
      area().addEventListener('scroll', () => resolve(), { once: true })
    })
    grows(1)()
    await moved
    await frames(5)
  }

  const close = () =>
    page.getByRole('button', { name: 'Close' }).element() as HTMLElement

  it.each([
    ['a sideways wheel', 'wheel', () => wheel(0, 60)],
    ['a finger', 'touchmove', async () => finger()],
  ] as const)(
    'leaves the reader’s page where it is after %s, and Close saves it',
    async (_, type, input) => {
      const { refuse } = await turned(raw)
      await refuse()
      await expect.poll(banner).not.toBeNull()
      const comesNow = grows(3)
      // Heard at the window after the strip's own listeners.
      window.addEventListener(type, comesNow, { once: true, passive: true })
      await input()
      await expect.poll(() => groups()[3].style.height).not.toBe('')
      await frames(3)
      expect(Math.abs(below(READ))).toBeLessThan(2)
      expect(banner()).not.toBeNull()
      close().click()
      await expect.poll(saved, ASKED_WITHIN).toHaveLength(2)
      expect(saved()[1].slot).toBe(READ)
    },
  )

  it.each([
    ['later', () => frames(3)],
    ['in the same frame', async () => {}],
  ] as const)(
    'answers no banner that opens then, with an input that scrolls nothing %s',
    async (_, between) => {
      const { refuse } = await turned(raw)
      grows(3)()
      // No place of the edition read, so nothing asks what is on screen.
      await refuse([raw])
      await between()
      finger()
      await expect.poll(banner).not.toBeNull()
      await frames(3)
      await another()
      expect(Math.abs(below(READ))).toBeLessThan(2)
      expect(banner()).not.toBeNull()
      expect(saved()).toHaveLength(1)
    },
  )

  it('hides no scroll of the reader’s own from the banner', async () => {
    const { refuse } = await turned(raw)
    await refuse()
    await expect.poll(banner).not.toBeNull()
    grows(3)()
    area().scrollTop += 40
    finger()
    await expect.poll(banner).toBeNull()
    expect(below(READ)).toBeGreaterThan(-42)
    expect(below(READ)).toBeLessThan(-39)
    await expect.poll(saved, ASKED_WITHIN).toHaveLength(2)
    expect(saved()[1].slot).toBe(READ)
  })

  it('is not saved by Close for the page being read', async () => {
    const { refuse } = await turned(raw)
    await refuse()
    await expect.poll(banner).not.toBeNull()
    const button = close()
    grows(3, 900)()
    button.click()
    await expect.poll(saved, ASKED_WITHIN).toHaveLength(2)
    expect(saved()[1].slot).toBe(READ)
  })

  it('is not taken for the page on screen as another device’s place is offered', async () => {
    const { refuse } = await turned(place('en', READ - 2, 's-other'))
    grows(3, 900)()
    await refuse()
    await expect.poll(banner).not.toBeNull()
  })

  it('counts for no scroll of the reader’s once the strip was put back for that offer', async () => {
    const { refuse } = await turned(place('en', READ - 2, 's-other'))
    grows(3)()
    await refuse()
    finger()
    await expect.poll(banner).not.toBeNull()
    await frames(4)
    expect(Math.abs(below(READ))).toBeLessThan(2)
    expect(banner()).not.toBeNull()
  })

  // By script, so with no input: as a screen reader scrolls.
  it.each([
    ['', () => {}],
    [', with a page above come too', () => grows(3)()],
  ] as const)(
    'leaves a scroll with no event yet to the reader as they close the banner%s',
    async (_, comesNow) => {
      const { refuse } = await turned(raw)
      await refuse()
      await expect.poll(banner).not.toBeNull()
      const button = close()
      comesNow()
      area().scrollTop += 900
      button.click()
      await expect.poll(saved, ASKED_WITHIN).toHaveLength(2)
      expect(saved()[1].slot).toBe(READ + 1)
      await frames(3)
      expect(Math.abs(below(READ) + 900)).toBeLessThan(2)
    },
  )

  it('leaves a scroll with no event yet to the reader as a save is answered', async () => {
    const { refuse } = await turned(place('en', READ - 2, 's-other'))
    area().scrollTop += 300
    await refuse()
    await expect.poll(banner).not.toBeNull()
    await frames(3)
    expect(Math.abs(below(READ) + 300)).toBeLessThan(2)
  })

  describe('and a scroll that answers the banner', () => {
    /** The banner up, over the page `READ`. */
    async function asked(...held: number[]) {
      const { refuse, leave } = await turned(raw, held)
      await refuse()
      await expect.poll(banner).not.toBeNull()
      return { leave }
    }
    /** 900 pixels on, a tenth in each frame. */
    const steps = async () => {
      for (let i = 0; i < 10; i += 1) {
        area().scrollTop += 90
        await frames(1)
      }
    }
    const drag = async () => {
      finger()
      await steps()
    }
    /** `run` once the reader's own listeners have heard the next scroll. */
    const onceScrolled = (run: () => void) =>
      area().addEventListener('scroll', run, { once: true })
    const lastSaved = () =>
      expect.poll(() => saved().slice(1).at(-1)?.slot, ASKED_WITHIN)

    const scrolls = [
      ['Home', 'keydown', () => press('{Home}'), 0],
      ['Page Up', 'keydown', () => press('{PageUp}'), 6],
      ['Page Down', 'keydown', () => press('{PageDown}'), 9],
      ['a wheel', 'wheel', () => wheel(900), 9],
      ['a wheel back', 'wheel', () => wheel(-900), 6],
      ['a drag', 'touchmove', drag, 9],
    ] as const

    it.each(scrolls)(
      'saves the page %s comes to, from the frame of that page on',
      async (_, type, scroll, slot) => {
        await asked()
        // Ahead of the strip's own listeners.
        window.addEventListener(type, grows(3), { capture: true, once: true })
        await scroll()
        await lastSaved().toBe(slot)
      },
    )

    it.each(scrolls)(
      'saves the page %s comes to, with moves of the browser’s own ending all the way',
      async (_type, _name, scroll, slot) => {
        await asked()
        area().addEventListener('scroll', () => {
          area().dispatchEvent(new Event('scrollend'))
        })
        await scroll()
        await lastSaved().toBe(slot)
      },
    )

    it.each([0, 2])(
      'follows it on where its next steps are late by its timer and %i frames',
      async (late) => {
        await asked()
        // In the timer's own task, or a frame between could tell of the step.
        const timer = window.setTimeout
        const timers = vi.spyOn(window, 'setTimeout')
        const ran = new Promise<void>((resolve) => {
          timers.mockImplementation(((run: () => void, ms?: number) =>
            timer(() => {
              run()
              if (ms !== 150) return
              timers.mockRestore()
              void frames(late).then(steps)
              resolve()
            }, ms)) as typeof setTimeout)
        })
        finger()
        area().scrollTop += 40
        await ran
        await lastSaved().toBe(9)
      },
    )

    /**
     * A page below grows for `ms` or till told to stop, which makes no scroll:
     * in every frame, and before the reader hears of a scroll.
     */
    const growBelow = (ms: number) => {
      let until = performance.now() + ms
      const below = groups()[20]
      let { height } = below.getBoundingClientRect()
      const grow = () => {
        below.style.height = `${++height}px`
      }
      const each = () => {
        grow()
        if (performance.now() < until) requestAnimationFrame(each)
        else window.removeEventListener('scroll', grow, true)
      }
      window.addEventListener('scroll', grow, true)
      each()
      return () => {
        until = 0
      }
    }

    it('answers no banner that opens during it, and the next scroll does', async () => {
      // A step by script ends in a `scrollend`, and a hand's scroll does not
      // till it is over.
      scrollNeverEnds()
      await asked()
      const second = deferred<unknown>()
      ports.putProgress.mockReturnValueOnce(second.promise)
      finger()
      area().scrollTop += 40
      await expect.poll(banner).toBeNull()
      const step = async () => {
        area().scrollTop += 20
        await frames(1)
      }
      // Followed for as long as this goes on, past the save of the first step.
      const stop = growBelow(30_000)
      await step()
      await expect.poll(saved, ASKED_WITHIN).toHaveLength(2)
      await step()
      second.resolve({
        kind: 'conflict',
        positions: [place('raw', 4, 's-raw-4'), place('en', READ - 1, 's-en')],
      })
      for (let i = 0; i < 50; i += 1) await Promise.resolve()
      await step()
      stop()
      for (let i = 0; i < 10; i += 1) await step()
      expect(banner()).not.toBeNull()
      await wait(600)
      expect(banner()).not.toBeNull()
      expect(saved()).toHaveLength(2)
      finger()
      area().scrollTop += 900
      await expect.poll(banner).toBeNull()
      await lastSaved().toBe(10)
    })

    it('follows it on past its end where pages come all the while', async () => {
      await asked()
      onceScrolled(() => growBelow(1000))
      await drag()
      await lastSaved().toBe(9)
    })

    // The other engines take a key's scroll on through this.
    it.runIf(server.browser === 'webkit')(
      'follows Home on where it stops on the way until pages have come',
      async () => {
        await asked()
        onceScrolled(() => {
          area().scrollTo({ top: area().scrollTop, behavior: 'instant' })
          // Once the scroll event of that has been heard.
          void frames(2).then(() => growBelow(700))
        })
        await press('{Home}')
        await lastSaved().toBe(0)
        expect(area().scrollTop).toBe(0)
      },
    )

    it.each([
      ['Home', 0, () => press('{Home}'), () => area().scrollTop, 900],
      ['End', PAGES - 1, () => press('{End}'), toEnd, -1500],
    ] as const)(
      'saves nothing more once %s is where it goes, though the page there is out',
      async (_, out, go, left, back) => {
        await asked(out)
        await go()
        await expect.poll(left, ASKED_WITHIN).toBeLessThan(2)
        await wait(600)
        await frames(10)
        const before = saved().length
        expect(before).toBeGreaterThan(1)
        await wheel(back)
        await expect.poll(left).toBeGreaterThan(500)
        // Longer than the rest of the wheel and the wait before a save.
        await wait(1200)
        expect(came(out)).toBe(false)
        expect(saved()).toHaveLength(before)
      },
    )

    it('saves no finish as the browser moves the strip just after it', async () => {
      await asked()
      onceScrolled(() => {
        grows(3)()
        for (const slot of from(9, 22)) groups()[slot].style.height = '10px'
      })
      finger()
      area().scrollTop += 40
      await expect.poll(saved, ASKED_WITHIN).toHaveLength(2)
      expect(below(PAGES - 1)).toBeLessThan(800)
      expect(saved()[1].slot).toBe(READ)
      expect(saved()[1].end).toBeUndefined()
    })

    it.each([
      ['hides the tab', () => window.dispatchEvent(new Event('pagehide'))],
      ['leaves the volume', undefined],
    ] as const)('saves the place where the reader %s in it', async (_, go) => {
      const { leave } = await asked()
      const left = new Promise<unknown[]>((resolve) => {
        onceScrolled(() => {
          ;(go ?? leave)()
          resolve(saved().slice(1))
        })
      })
      finger()
      area().scrollTop += 900
      expect(await left).toMatchObject([{ slot: 9 }])
    })

    it.each([
      ['', 0],
      [', where pages came till after its end', 1000],
    ])('saves nothing more once it has come to rest%s', async (_, ms) => {
      await asked()
      if (ms) growBelow(ms)
      await drag()
      await lastSaved().toBe(9)
      await frames(10)
      const before = saved().length
      // After the other case WebKit makes up for no page above, by no scroll.
      if (!ms) await another()
      area().dispatchEvent(new Event('scrollend'))
      area().scrollTop -= 900
      await wait(700)
      expect(saved()).toHaveLength(before)
    })
  })
})

// The strip rests on whole pixels, and so on another part of one each time.
it.each([
  [0.713, 0.813],
  [0.013, 0.513],
])(
  'answers no banner as the strip is put back from a part of %f to one of %f of a pixel',
  async (first, then) => {
    const places = [
      { edition: 'raw', slot: 2, updated: 't2', save: 's-raw' },
      { edition: 'en', slot: 7, updated: 't1', save: 's-en' },
    ] satisfies ServerPosition[]
    const answer = deferred<unknown>()
    ports.putProgress.mockReturnValueOnce(answer.promise)
    await open({ slot: 7, places, edition: 'en' })
    await comes(...from(0))
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(saved, ASKED_WITHIN).toHaveLength(1)
    const banner = () => document.querySelector('.position-conflict-banner')
    groups()[3].style.height = `${600 + first}px`
    await frames(3)
    answer.resolve({ kind: 'conflict', positions: places })
    await expect.poll(banner).not.toBeNull()
    groups()[3].style.height = `${700 + then}px`
    await frames(3)
    images()[8].dispatchEvent(new Event('touchmove', { bubbles: true }))
    await frames(2)
    groups()[2].style.height = '900px'
    await frames(6)
    expect(banner()).not.toBeNull()
  },
)

// What the strip is put back by is seldom a whole number of pixels.
it.each([500.2, 500.4, 500.6, 500.8])(
  'rests on the reader’s page and on none before it where one of %f comes in the frame of an input',
  async (height) => {
    const { release } = await open({
      slot: 8,
      size: (page) => (page === 7 ? [1200, 2600] : [600, 860]),
      held: [7],
    })
    await comes(8, 9)
    await wait(500)
    groups()[3].style.height = `${height}px`
    // Before the strip hears of the page's new height.
    images()[8].dispatchEvent(new Event('touchmove', { bubbles: true }))
    await release(7)
    await comes(7)
    await wait(400)
    expect(Math.abs(below(8))).toBeLessThan(2)
  },
)

// The browser's own rule for a lazy image decides how far off a page is still
// fetched. Firefox alone keeps it for one whose address changes.
describe.runIf(server.browser === 'firefox')(
  'another size of the pages',
  () => {
    it('is asked for near the reader and not for every page at once', async () => {
      const { run } = await open({ slot: 12, width: 800, height: 600 })
      await comes(...from(0))
      await wait(300)
      // Held from here, or each that came would let the next be asked for.
      await servedImages.stop(run)
      await servedImages.serve(run, from(0))
      const src = images()[12].getAttribute('src')
      await page.viewport(1100, 700)
      await expect.poll(() => images()[12].getAttribute('src')).not.toBe(src)
      await wait(600)
      const asked = await servedImages.asked(run)
      expect(asked).toContain(12)
      expect(asked).not.toContain(0)
      expect(asked).not.toContain(23)
    })
  },
)
