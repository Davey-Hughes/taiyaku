import { act } from 'react'
import { MemoryRouter } from 'react-router'
import { beforeEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { cdp, page, userEvent } from 'vitest/browser'
import '../src/index.css'
import type { ServerPosition } from '../src/api'
import { deferred } from './support/async'
import { ARTWORK_WITHIN, serveComicArtwork } from './support/comicArtwork'
import { fakeResolver, whole } from './support/fixtures'
import { mount, unmount } from './support/mount'
import { mouse } from './support/mouse'

/**
 * Where the strip stands while its pages load (O136), laid out by a real
 * browser: jsdom gives no element a height, so nothing there can move.
 *
 * Pages are served in shapes other than the one the strip holds for them, or
 * nothing would move as they come and a strip never put back would pass.
 */

const PAGES = 12

const ports = vi.hoisted(() => ({
  getProgressPositions: vi.fn(),
  putProgress: vi.fn(),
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
  ...ports,
  getProgressState: async (work: string) => ({
    positions: await ports.getProgressPositions(work),
  }),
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
    aligned: true,
    pages: PAGES,
    editions: ['raw', 'en'].map((key) => ({
      key,
      label: key,
      members: 1,
      pages: PAGES,
      missing: 0,
      cover: `/api/works/${slug}/${key}/pages/0/thumb?v=c0ffee-0-1`,
    })),
    opens: 'raw',
    unread: false,
    alignments: [],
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
  /** The places kept, newest first. */
  places?: ServerPosition[]
  /** The edition asked for, where it is not the one read last. */
  edition?: string
  width?: number
  height?: number
  /** Drawn at its own size, not enlarged to the strip's width. */
  ownSize?: boolean
  /** How many pages the strip has, or none where it opens in another layout. */
  pages?: number
}

/** Opens the strip, on addresses no case before this one has loaded. */
async function open({
  places = [{ edition: 'raw', slot: 6, updated: 'now' }],
  edition,
  width = 800,
  height = 600,
  ownSize = false,
  pages = PAGES,
}: Opening = {}) {
  if (ownSize)
    localStorage.setItem('taiyaku.prefs.fit', '{"upscaleToFit":false}')
  ports.getProgressPositions.mockResolvedValue(places)
  await page.viewport(width, height)
  const host = mount(
    <MemoryRouter>
      <div style={{ position: 'fixed', inset: 0 }}>
        <App
          work={`strip-${++cases}`}
          handoff={edition ? { startEdition: edition } : undefined}
          onLeave={() => {}}
        />
      </div>
    </MemoryRouter>,
  )
  await expect
    .poll(() => document.querySelector('.page-area img'))
    .not.toBeNull()
  await expect.poll(() => images().length).toBe(pages)
  return host
}

const area = () => document.querySelector<HTMLElement>('.page-area')!
const images = () => [
  ...document.querySelectorAll<HTMLImageElement>(
    '[data-comic-scroll-slot] img, [data-comic-scroll-final] img',
  ),
]
const group = (slot: number) =>
  area().querySelectorAll<HTMLElement>(
    '[data-comic-scroll-slot], [data-comic-scroll-final]',
  )[slot]
/** How far the page of `slot` starts below the top of the strip's box. */
const below = (slot: number) =>
  group(slot).getBoundingClientRect().top - area().getBoundingClientRect().top
/** The first page with a pixel on screen. */
const onTop = () =>
  images().findIndex((_, slot) => {
    const bottom = below(slot) + group(slot).offsetHeight
    return bottom > 1
  })
const came = (slot: number) => images()[slot].naturalWidth > 0
const wait = (ms: number) =>
  act(async () => {
    await new Promise((r) => setTimeout(r, ms))
  })
const comes = (...slots: number[]) =>
  expect.poll(() => slots.every(came), ARTWORK_WITHIN).toBe(true)

/**
 * That the strip stands within `px` of where `off` says. Asked again: with
 * pages still coming, a reading can fall between one and its correction.
 */
const rests = (off: () => number, px: number) =>
  expect.poll(() => Math.abs(off())).toBeLessThan(px)

async function wheel(deltaY: number) {
  await mouse.moveTo(area().clientWidth / 2, area().clientHeight / 2)
  await mouse.wheel(deltaY)
}

/**
 * Notes what `look` finds wrong each time the strip has changed size, in the
 * same frame and just before it is painted: observers answer in the order
 * they were made, so this one after the strip's own. Any later or earlier, a
 * change could be seen that no reader sees.
 */
function watchSizes(look: () => string | undefined) {
  const found: string[] = []
  let sizes = 0
  const observer = new ResizeObserver(() => {
    sizes++
    const wrong = look()
    if (wrong) found.push(wrong)
  })
  observer.observe(group(0).parentElement!)
  return () => {
    observer.disconnect()
    // Once at first, and then for the pages that came.
    expect(sizes).toBeGreaterThan(1)
    return found
  }
}

const TALL: [number, number] = [600, 1300]
const WIDE: [number, number] = [600, 420]
const mixed = (slot: number) => (slot % 2 ? TALL : WIDE)

describe('the strip while its pages load', () => {
  it.each([
    ['enlarged to the width', false],
    ['at its own size', true],
  ])(
    'opens at the reader’s page before any has come and stays, %s',
    async (_, ownSize) => {
      const held = deferred<void>()
      const asked = new Set<number>()
      await serveComicArtwork(async (slot) => {
        asked.add(slot)
        await held.promise
        return 200
      }, mixed)
      await open({ ownSize })
      expect(images().some((image) => image.naturalWidth > 0)).toBe(false)
      expect(Math.abs(below(6))).toBeLessThan(1)
      // Those near the reader first, for the page to be read sooner.
      await wait(300)
      expect(asked).toContain(6)
      expect(asked).not.toContain(0)
      expect(asked).not.toContain(11)

      const strays = watchSizes(() => {
        const art = images()[6]
        const top =
          art.getBoundingClientRect().top - area().getBoundingClientRect().top
        if (Math.abs(below(6)) >= 1) return `page at ${below(6)}`
        if (came(6) && art.style.opacity !== '0' && Math.abs(top) >= 1)
          return `art at ${top}`
      })
      held.resolve()
      await comes(...images().keys())
      await wait(200)
      expect(strays()).toEqual([])
      expect(Math.abs(below(6))).toBeLessThan(1)
      expect(images()[6].style.opacity).not.toBe('0')
    },
  )

  it('goes to the page of a filmstrip tile while the pages are still to come', async () => {
    const held = deferred<void>()
    await serveComicArtwork(async (slot) => {
      if (slot > 2) await held.promise
      return 200
    }, mixed)
    await open({ places: [{ edition: 'raw', slot: 0, updated: 'now' }] })
    await userEvent.keyboard('{Tab}')
    await expect
      .poll(() => document.querySelector('button[data-group="7"]'))
      .not.toBeNull()
    act(() =>
      document
        .querySelector<HTMLButtonElement>('button[data-group="7"]')!
        .click(),
    )
    const bar = Number.parseFloat(getComputedStyle(area()).scrollPaddingTop)
    expect(bar).toBeGreaterThan(0)
    expect(Math.abs(below(7) - bar)).toBeLessThan(1)
    held.resolve()
    await comes(6, 7)
    await wait(100)
    await rests(() => below(7) - bar, 1)
  })

  it('stays where it is as the bars go and a page above comes', async () => {
    const held = deferred<void>()
    await serveComicArtwork(async () => {
      await held.promise
      return 200
    }, mixed)
    await open()
    await userEvent.keyboard('{Tab}')
    await expect
      .poll(() => document.querySelector('button[data-group="7"]'))
      .not.toBeNull()
    await rests(() => below(6), 1)
    held.resolve()
    await comes(5, 6)
    await wait(100)
    await rests(() => below(6), 1)
  })

  it('keeps the room of a page that fails, and the reader’s page with it', async () => {
    await serveComicArtwork(
      (slot) => (slot === 5 || slot === 7 ? 404 : 200),
      mixed,
    )
    await open()
    await expect
      .poll(() => images()[5].complete && images()[7].complete, ARTWORK_WITHIN)
      .toBe(true)
    await comes(4, 6)
    await wait(100)
    expect(came(5)).toBe(false)
    expect(group(5).offsetHeight).toBe(1200)
    expect(group(7).offsetHeight).toBe(1200)
    await rests(() => below(6), 1)
  })

  it('keeps the room of a page that fails at its own size, and shows its words', async () => {
    await serveComicArtwork(
      (slot) => (slot === 5 || slot === 7 ? 404 : 200),
      mixed,
    )
    await open({ ownSize: true })
    await expect
      .poll(() => images()[5].complete && images()[7].complete, ARTWORK_WITHIN)
      .toBe(true)
    await comes(4, 6)
    await expect.poll(() => images()[7].style.opacity).toBe('')
    expect(group(5).offsetHeight).toBe(1200)
    expect(group(7).offsetHeight).toBe(1200)
    await rests(() => below(6), 1)
  })

  it.each([
    ['enlarged to the width', false],
    ['at its own size', true],
  ])(
    'stays at the reader’s page as another edition is swapped in, %s',
    async (_, ownSize) => {
      const held = deferred<void>()
      await serveComicArtwork(
        async (_, url) => {
          if (url.includes('/en/')) await held.promise
          return 200
        },
        (slot, url) => mixed(url.includes('/en/') ? slot + 1 : slot),
      )
      await open({ ownSize })
      await comes(5, 6, 7)
      await userEvent.keyboard(' ')
      await expect
        .poll(() => images()[6].getAttribute('src'))
        .toContain('/en/pages/6')
      await wait(100)
      await rests(() => below(6), 1)
      held.resolve()
      await comes(5, 6, 7)
      await wait(200)
      await rests(() => below(6), 1)
    },
  )
})

describe('the pages of the strip that are not near the reader', () => {
  const all = () => comes(...images().keys())

  /**
   * Opens at slot 5 in a low window, where the browser itself fetches little,
   * with each page held until it is let go. `asked` is in the order asked.
   */
  async function openHeld(answer: (slot: number) => number = () => 200) {
    const asked: number[] = []
    const gates = Array.from({ length: PAGES }, () => deferred<void>())
    await serveComicArtwork(async (slot) => {
      asked.push(slot)
      await gates[slot].promise
      return answer(slot)
    }, mixed)
    const host = await open({
      places: [{ edition: 'raw', slot: 5, updated: 'now' }],
      width: 1600,
      height: 600,
    })
    await expect.poll(() => asked).toContain(5)
    await wait(300)
    const near = [...asked]
    const letGo = (...slots: number[]) =>
      act(async () => {
        for (const slot of slots) gates[slot].resolve()
      })
    return { host, asked, near, letGo }
  }

  it('are fetched after the near ones, three at a time, those ahead first', async () => {
    const { asked, near, letGo } = await openHeld()
    // 2,400 px a page, and no browser fetches 5,000 px off by itself.
    expect(near.every((slot) => slot >= 3 && slot <= 7)).toBe(true)
    const rest = () => asked.filter((slot) => !near.includes(slot))
    expect(near).toContain(4)
    await letGo(...near.slice(3))
    await wait(300)
    // Three of the near ones are still to come.
    expect(rest()).toEqual([])
    await letGo(...near)
    const order = [6, 7, 8, 9, 10, 11, 4, 3, 2, 1, 0].filter(
      (slot) => !near.includes(slot),
    )
    await expect.poll(rest).toHaveLength(3)
    await wait(300)
    expect(rest()).toEqual(order.slice(0, 3))
    for (let done = 0; done < order.length; done++) {
      await letGo(order[done])
      await comes(order[done])
      await expect
        .poll(rest, ARTWORK_WITHIN)
        .toHaveLength(Math.min(done + 4, order.length))
    }
    expect(rest()).toEqual(order)
    await all()
    expect(Math.abs(below(5))).toBeLessThan(1)
  })

  it('are fetched past a near one that never answers', async () => {
    const { letGo } = await openHeld()
    const others = [...images().keys()].filter((slot) => slot !== 4)
    await letGo(...others)
    await comes(...others)
    expect(images()[4].complete).toBe(false)
  })

  it('are fetched past those that fail, near and far', async () => {
    const failed = [5, 8, 9, 10]
    const { letGo } = await openHeld((slot) =>
      failed.includes(slot) ? 500 : 200,
    )
    await letGo(...images().keys())
    await comes(
      ...[...images().keys()].filter((slot) => !failed.includes(slot)),
    )
  })

  it('do not keep a page the reader goes to waiting', async () => {
    const { asked, near, letGo } = await openHeld()
    await letGo(...near)
    await expect.poll(() => asked.length).toBe(near.length + 3)
    await userEvent.keyboard('{Tab}')
    await expect
      .poll(() => document.querySelector('button[data-group="1"]'))
      .not.toBeNull()
    act(() =>
      document
        .querySelector<HTMLButtonElement>('button[data-group="1"]')!
        .click(),
    )
    await letGo(1)
    await comes(1)
    // And the pages by it are the next.
    const before = asked.length
    await letGo(7)
    await comes(7)
    await wait(300)
    expect(asked.slice(before).every((slot) => slot <= 2)).toBe(true)
  })

  it('are no longer fetched once the reader has left', async () => {
    const { host, asked, near, letGo } = await openHeld()
    await letGo(...near)
    await expect.poll(() => asked.length).toBe(near.length + 3)
    unmount(host)
    await letGo(...Array(PAGES).keys())
    await wait(600)
    expect(asked).toHaveLength(near.length + 3)
  })
})

describe('the strip once the reader moves it', () => {
  /** Opened with the page above still to come, in another shape. */
  async function openHeld(opening: Opening = {}) {
    const held = deferred<void>()
    await serveComicArtwork(async (slot) => {
      if (slot < 6) await held.promise
      return 200
    }, mixed)
    await open(opening)
    await comes(6, 7)
    await wait(50)
    await rests(() => below(6), 1)
    return held
  }

  const moves: [string, () => Promise<unknown>][] = [
    ['the wheel', () => wheel(120)],
    [
      'a key',
      async () => {
        area().focus()
        await userEvent.keyboard('{ArrowDown}')
      },
    ],
  ]
  it.each(moves)('is left where %s put it as pages come', async (_, move) => {
    const held = await openHeld()
    await move()
    await expect.poll(() => below(6)).toBeLessThan(-20)
    await wait(400)
    const from = below(6)
    held.resolve()
    await comes(5)
    await wait(100)
    await rests(() => below(6) - from, 2)
  })

  it.each([
    ['together', 'enlarged to the width', false],
    ['together', 'at its own size', true],
    ['those above first', 'enlarged to the width', false],
    ['those above first', 'at its own size', true],
  ])(
    'is left where the wheel put it before any page had come, %s, %s',
    async (order, _, ownSize) => {
      const above = deferred<void>()
      const rest = deferred<void>()
      await serveComicArtwork(
        async (slot) => {
          await (slot < 6 ? above : rest).promise
          return 200
        },
        () => [600, 860],
      )
      await open({ ownSize })
      await wheel(100)
      await expect.poll(() => below(6)).toBeLessThan(-99)
      const from = below(6)
      if (order === 'together') rest.resolve()
      above.resolve()
      await comes(4, 5)
      await wait(200)
      await rests(() => below(6) - from, 2)
      rest.resolve()
      await comes(6, 7)
      await wait(200)
      await rests(() => below(6) - from, 2)
    },
  )

  it.each([
    ['enlarged to the width', false],
    ['at its own size', true],
  ])(
    'keeps its pictures and its place while another size of them comes, %s',
    async (_, ownSize) => {
      const held = deferred<void>()
      let hold = false
      await serveComicArtwork(async () => {
        if (hold) await held.promise
        return 200
      }, mixed)
      await open({ ownSize })
      await comes(5, 6, 7)
      await wheel(150)
      await expect.poll(() => below(6)).toBeLessThan(-149)
      await wait(300)
      const from = below(6)
      const src = images()[6].getAttribute('src')
      hold = true
      await page.viewport(1100, 700)
      await expect.poll(() => images()[6].getAttribute('src')).not.toBe(src)
      await wait(300)
      const drawn = () =>
        [5, 6, 7].map((slot) => {
          const { style, offsetWidth, offsetHeight } = images()[slot]
          return [style.opacity, Math.round((offsetWidth / offsetHeight) * 100)]
        })
      const shapes = [5, 6, 7].map((slot) => {
        const [w, h] = mixed(slot)
        return ['', Math.round((w / h) * 100)]
      })
      expect(drawn()).toEqual(shapes)
      await rests(() => below(6) - from, 2)
      await wheel(100)
      await expect.poll(() => below(6)).toBeLessThan(from - 99)
      const on = below(6)
      held.resolve()
      await expect
        .poll(
          () => [5, 6, 7].every((slot) => images()[slot].complete),
          ARTWORK_WITHIN,
        )
        .toBe(true)
      await wait(300)
      expect(drawn()).toEqual(shapes)
      await rests(() => below(6) - on, 2)
    },
  )

  it('goes on to where a key was taking it when a page comes on the way', async () => {
    const held = await openHeld()
    area().focus()
    held.resolve()
    await userEvent.keyboard('{PageDown}')
    await comes(5)
    await wait(600)
    // Most of a window's height, as it goes where nothing comes.
    expect(below(6)).toBeLessThan(-500)
    expect(below(6)).toBeGreaterThan(-600)
  })

  it('keeps the reader’s page through a resize before they move', async () => {
    await openHeld()
    await page.viewport(500, 700)
    await wait(200)
    await rests(() => below(6), 1)
  })

  it('does not go back to the old page at a resize after they have moved', async () => {
    const held = await openHeld()
    held.resolve()
    await comes(5)
    for (let i = 0; i < 20 && onTop() !== 8; i++) {
      await wheel(300)
      await wait(150)
    }
    expect(onTop()).toBe(8)
    await comes(8, 9)
    await wait(200)
    await page.viewport(500, 700)
    await wait(300)
    expect(onTop()).toBe(8)
  })
})

describe('what a strip whose pages are still to come saves', () => {
  const banner = () => document.querySelector('.position-conflict-banner')
  const NEWER = { edition: 'raw', slot: 2, updated: 't2', save: 's-raw-2' }
  const saved = () => ports.putProgress.mock.calls.map(([, at]) => at)

  /** Another edition read since: the first turn is refused, and says so. */
  async function openRefused(
    slot: number,
    {
      cached,
      size = [600, 900],
      ...opening
    }: Opening & { cached?: number; size?: [number, number] } = {},
  ) {
    const held = deferred<void>()
    await serveComicArtwork(
      async (asked) => {
        if (asked !== cached) await held.promise
        return 200
      },
      () => size,
    )
    const places = [
      NEWER,
      { edition: 'en', slot, updated: 't1', save: 's-en' },
    ] satisfies ServerPosition[]
    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: places,
    })
    await open({ places, edition: 'en', ...opening })
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(banner).not.toBeNull()
    // Past the turn's own scroll, for the next to be a fresh one.
    await wait(300)
    expect(saved()).toHaveLength(1)
    return held
  }
  const close = () =>
    act(() =>
      document
        .querySelector<HTMLButtonElement>(
          '.position-conflict-banner button[aria-label="Close"]',
        )!
        .click(),
    )

  it('saves the page being read on a wheel past the banner', async () => {
    const held = await openRefused(6)
    await wheel(100)
    await expect.poll(() => saved().length).toBe(2)
    expect(saved()[1]).toMatchObject({ edition: 'en', slot: 7 })
    held.resolve()
  })

  it('saves the page being read where one further on comes in the frame of the wheel', async () => {
    const held = await openRefused(6)
    // Below the view, so it moves nothing and no other scroll is heard.
    const grow = () => {
      group(PAGES - 1).style.height = '1900px'
    }
    // Ahead of the reader’s own listener.
    window.addEventListener('scroll', grow, { capture: true, once: true })
    await wheel(100)
    await expect.poll(() => saved().length).toBe(2)
    expect(saved()[1]).toMatchObject({ edition: 'en', slot: 7 })
    held.resolve()
  })

  it('saves the page being read when the banner is closed', async () => {
    const held = await openRefused(6)
    close()
    await expect.poll(() => saved().length).toBe(2)
    expect(saved()[1]).toMatchObject({ edition: 'en', slot: 7 })
    held.resolve()
  })

  it('takes a part of a pixel of the page before for none of it', async () => {
    const held = await openRefused(6, { cached: 6, size: [600, 901] })
    await comes(6)
    await wait(100)
    // The page above is 1201.33 tall, so with the strip on whole pixels it is
    // no whole one short.
    area().scrollTop -= 1
    expect(below(7)).toBeGreaterThan(0.1)
    expect(below(7)).toBeLessThan(1)
    close()
    await expect.poll(() => saved().length).toBe(2)
    expect(saved()[1]).toMatchObject({ edition: 'en', slot: 7 })
    held.resolve()
  })

  it('saves the page being read when the banner is closed near the end, where it cannot reach the top', async () => {
    const held = await openRefused(9, { width: 400, height: 1300 })
    expect(Math.round(below(10))).toBe(100)
    expect(onTop()).toBe(9)
    close()
    await expect.poll(() => saved().length).toBe(2)
    expect(saved()[1]).toMatchObject({ edition: 'en', slot: 10 })
    held.resolve()
  })

  it('saves no finish when the banner is closed with the last page in view under one still to come', async () => {
    const held = await openRefused(9, { width: 400, height: 800, cached: 11 })
    await comes(11)
    expect(below(11)).toBeLessThan(700)
    close()
    await expect.poll(() => saved().length).toBe(2)
    expect(saved()[1]).toMatchObject({ edition: 'en', slot: 10 })
    expect(saved()[1].end).toBeUndefined()
    held.resolve()
  })

  it('keeps the banner as pages come and the strip gets shorter', async () => {
    const held = deferred<void>()
    await serveComicArtwork(
      async () => {
        await held.promise
        return 200
      },
      () => WIDE,
    )
    const places = [
      NEWER,
      { edition: 'en', slot: 9, updated: 't1', save: 's-en' },
    ] satisfies ServerPosition[]
    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: places,
    })
    await open({ places, edition: 'en' })
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(banner).not.toBeNull()
    await wait(300)
    held.resolve()
    await comes(9, 10, 11)
    await wait(300)
    expect(banner()).not.toBeNull()
    expect(saved()).toHaveLength(1)
  })

  it.each([
    ['enlarged to the width', false],
    ['at its own size', true],
  ])(
    'moves nothing, saves nothing and keeps the banner as the rest of the strip comes, %s',
    async (_, ownSize) => {
      const held = deferred<void>()
      const refusal = deferred<unknown>()
      await serveComicArtwork(async (slot) => {
        if (Math.abs(slot - 6) > 1) await held.promise
        return 200
      }, mixed)
      const places = [
        NEWER,
        { edition: 'en', slot: 5, updated: 't1', save: 's-en' },
      ] satisfies ServerPosition[]
      ports.putProgress.mockReturnValueOnce(refusal.promise)
      await open({ places, edition: 'en', ownSize })
      await userEvent.keyboard('{ArrowRight}')
      await comes(5, 6, 7)
      await wait(300)
      // The reader’s own hand on it, so nothing puts the strip back.
      await wheel(60)
      await expect.poll(() => below(6)).toBeLessThan(-59)
      await wait(400)
      await act(async () =>
        refusal.resolve({ kind: 'conflict', positions: places }),
      )
      await expect.poll(banner).not.toBeNull()
      const at = below(6)
      held.resolve()
      await comes(...images().keys())
      await wait(600)
      expect(Math.abs(below(6) - at)).toBeLessThan(2)
      expect(banner()).not.toBeNull()
      expect(saved()).toHaveLength(1)
    },
  )

  it('takes one wheel for the answer to a banner that opened in another layout', async () => {
    localStorage.setItem('taiyaku.prefs.layout', '{"mode":"single"}')
    await serveComicArtwork()
    const places = [
      NEWER,
      { edition: 'en', slot: 5, updated: 't1', save: 's-en' },
    ] satisfies ServerPosition[]
    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: places,
    })
    await open({ places, edition: 'en', pages: 0 })
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(banner).not.toBeNull()
    await userEvent.keyboard('{Tab}')
    await userEvent.click(
      page.getByRole('button', { name: 'Scroll through the pages' }),
    )
    await expect.poll(() => images().length).toBe(PAGES)
    await comes(6, 7)
    await wait(400)
    expect(banner()).not.toBeNull()
    expect(saved()).toHaveLength(1)
    // All of it in one step, as where the reader has turned motion down.
    area().addEventListener('wheel', (event) => event.preventDefault(), {
      once: true,
      passive: false,
    })
    await wheel(120)
    area().scrollTop += 120
    await expect.poll(() => saved().length).toBe(2)
    expect(banner()).toBeNull()
    expect(saved()[1]).toMatchObject({ edition: 'en', slot: 6 })
  })

  it('takes a wheel for the answer to a banner that opened as the browser moved the strip', async () => {
    const above = deferred<void>()
    const refusal = deferred<unknown>()
    await serveComicArtwork(
      async (slot) => {
        if (slot === 8) await above.promise
        return 200
      },
      (slot) => (slot === 8 ? WIDE : [600, 900]),
    )
    const places = [
      NEWER,
      { edition: 'en', slot: 9, updated: 't1', save: 's-en' },
    ] satisfies ServerPosition[]
    ports.putProgress.mockReturnValueOnce(refusal.promise)
    await open({ places, edition: 'en', width: 400, height: 1300 })
    await userEvent.keyboard('{ArrowRight}')
    await comes(9, 10, 11)
    await wait(400)
    // At its end the strip is moved by the browser alone as it gets shorter.
    // A banner that opens during a scroll of the reader's waits for its end.
    area().addEventListener(
      'scroll',
      () => refusal.resolve({ kind: 'conflict', positions: places }),
      { once: true },
    )
    above.resolve()
    await expect.poll(banner, { interval: 5 }).not.toBeNull()
    await wheel(-100)
    await expect.poll(() => saved().length).toBe(2)
    expect(banner()).toBeNull()
  })

  it('takes the space bar on Close for none of the strip’s keys', async () => {
    const held = await openRefused(9, { width: 400, height: 1300 })
    expect(onTop()).toBe(9)
    act(() =>
      document
        .querySelector<HTMLButtonElement>(
          '.position-conflict-banner button[aria-label="Close"]',
        )!
        .focus(),
    )
    await userEvent.keyboard(' ')
    await expect.poll(() => saved().length).toBe(2)
    expect(saved()[1]).toMatchObject({ edition: 'en', slot: 10 })
    held.resolve()
  })

  it.each([
    ['a taller', 1300, 'at rest', true],
    ['a shorter', 420, 'at rest', true],
    ['a taller', 1300, 'still scrolling as it opened', false],
  ])(
    'takes %s page coming above for no answer to the banner, and a wheel for one: height %i, %s',
    async (_, height, _reader, atRest) => {
      const above = deferred<void>()
      const refusal = deferred<unknown>()
      await serveComicArtwork(
        async (slot) => {
          if (slot < 7) await above.promise
          return 200
        },
        () => [600, height],
      )
      const places = [
        NEWER,
        { edition: 'en', slot: 6, updated: 't1', save: 's-en' },
      ] satisfies ServerPosition[]
      ports.putProgress.mockReturnValueOnce(refusal.promise)
      await open({ places, edition: 'en' })
      await userEvent.keyboard('{ArrowRight}')
      await comes(7, 8)
      // The hold is the reader's from here, and the browser keeps their view.
      const refuse = () =>
        refusal.resolve({ kind: 'conflict', positions: places })
      if (atRest) {
        await wheel(120)
        await expect.poll(() => below(7)).toBeLessThan(-119)
        await wait(400)
        refuse()
      } else {
        await wait(300)
        // A wheel’s own scroll takes one frame here. This one takes many.
        await wheel(20)
        await wait(400)
        area().addEventListener('scroll', refuse, { once: true })
        area().scrollBy({ top: 140, behavior: 'smooth' })
      }
      await expect.poll(banner).not.toBeNull()
      await expect.poll(() => below(7)).toBeLessThan(-119)
      await wait(400)
      const { scrollTop } = area()
      above.resolve()
      await comes(6)
      await expect
        .poll(() => Math.abs(area().scrollTop - scrollTop))
        .toBeGreaterThan(100)
      await wait(700)
      expect(banner()).not.toBeNull()
      expect(saved()).toHaveLength(1)
      await wheel(60)
      await expect.poll(() => saved().length).toBe(2)
      expect(banner()).toBeNull()
      expect(saved()[1]).toMatchObject({ edition: 'en', slot: 7 })
    },
  )

  async function touch(
    type: 'touchStart' | 'touchMove' | 'touchEnd',
    y?: number,
  ) {
    const box = window.frameElement!.getBoundingClientRect()
    await cdp().send('Input.dispatchTouchEvent', {
      type,
      touchPoints:
        y === undefined
          ? []
          : [
              {
                x: box.left + box.width / 2,
                y: box.top + (y * box.height) / window.innerHeight,
              },
            ],
    })
  }
  async function fling(way: 1 | -1 = 1) {
    const at = (moved: number) => (way > 0 ? 450 - moved : 50 + moved)
    await touch('touchStart', at(0))
    for (let moved = 50; moved <= 400; moved += 50)
      await touch('touchMove', at(moved))
    await touch('touchEnd')
  }
  const press = async (key: string) => {
    area().focus()
    await userEvent.keyboard(key)
  }
  const toTheEnd: [string, () => Promise<unknown>][] = [
    ['End', () => press('{End}')],
    ['Page Down', () => press('{PageDown}')],
    ['a wheel', () => wheel(600)],
    ['a fling', () => fling()],
  ]
  it.each(
    toTheEnd.flatMap(([input, move]) => [
      [input, 'at once', 0, move] as const,
      // Longer than an input counts for with nothing moving.
      [input, 'after a busy moment', 400, move] as const,
    ]),
  )(
    'takes %s for a finish where a page above comes as it scrolls, its frame drawn %s',
    async (input, _when, busy, move) => {
      const above = deferred<void>()
      await serveComicArtwork(
        async (slot) => {
          if (slot < 10) await above.promise
          return 200
        },
        (slot) => (slot < 10 ? WIDE : [600, 900]),
      )
      await open({
        places: [{ edition: 'raw', slot: 10, updated: 'now' }],
        width: 400,
        height: 500,
      })
      await comes(10, 11)
      area().addEventListener(
        'scroll',
        () => {
          above.resolve()
          const until = performance.now() + busy
          while (performance.now() < until);
        },
        { once: true },
      )
      let rested = false
      area().addEventListener('scrollend', () => {
        const { scrollTop, scrollHeight, clientHeight } = area()
        rested ||= scrollHeight - clientHeight - scrollTop < 2
      })
      await move()
      await comes(9)
      await expect.poll(() => saved().length, ARTWORK_WITHIN).toBe(1)
      expect(saved()[0].end).toBeDefined()
      // On macOS a fling glides on for over half a second with the strip at its
      // end, and the end of that glide would stop the next case's finger.
      if (input === 'a fling')
        await expect.poll(() => rested, ARTWORK_WITHIN).toBe(true)
    },
  )

  it('saves the page a fling back from a finish comes to rest at', async () => {
    await serveComicArtwork(
      async () => 200,
      () => [600, 150],
    )
    await open({
      places: [{ edition: 'raw', slot: 3, updated: 'now' }],
      width: 400,
      height: 500,
    })
    await comes(...Array.from({ length: PAGES }, (_, slot) => slot))
    await press('{End}')
    await expect.poll(() => saved().at(-1)?.end, ARTWORK_WITHIN).toBeDefined()
    await wait(600)
    await fling(-1)
    let was = -1
    await expect
      .poll(() => {
        const still = area().scrollTop === was
        was = area().scrollTop
        return still
      })
      .toBe(true)
    await wait(1000)
    expect(onTop()).toBeLessThan(PAGES - 7)
    expect(saved().at(-1)).toMatchObject({ edition: 'raw', slot: onTop() })
    expect(saved().at(-1).end).toBeUndefined()
  })

  it.each([0, 600])(
    'saves the page a finger back from a finish leaves it at, held still for %i ms on the way',
    async (hold) => {
      await serveComicArtwork(
        async () => 200,
        () => [600, 150],
      )
      await open({
        places: [{ edition: 'raw', slot: 3, updated: 'now' }],
        width: 400,
        height: 500,
      })
      await comes(...images().keys())
      await press('{End}')
      await expect.poll(() => saved().at(-1)?.end, ARTWORK_WITHIN).toBeDefined()
      await wait(600)
      await touch('touchStart', 50)
      for (let y = 60; y <= 250; y += 10) await touch('touchMove', y)
      const half = onTop()
      await wait(hold)
      for (let y = 260; y <= 450; y += 10) await touch('touchMove', y)
      await touch('touchEnd')
      await wait(1500)
      expect(onTop()).toBeLessThan(half)
      expect(saved().at(-1)).toMatchObject({ edition: 'raw', slot: onTop() })
      expect(saved().at(-1).end).toBeUndefined()
      // And is followed no more once the finger is off.
      const before = saved().length
      await wheel(300)
      await wait(1000)
      expect(saved()).toHaveLength(before)
    },
  )

  it.each([1, 3, 5])(
    'takes End for a finish from page %i, as pages of another shape come on the way',
    async (from) => {
      await serveComicArtwork(
        async () => {
          await new Promise((r) => setTimeout(r, 60))
          return 200
        },
        () => [600, 860],
      )
      await open({
        places: [{ edition: 'raw', slot: from - 1, updated: 'now' }],
        width: 400,
        height: 800,
      })
      await comes(from - 1)
      await wait(500)
      await press('{End}')
      await expect.poll(() => saved().length, ARTWORK_WITHIN).toBe(1)
      expect(saved()[0].end).toBeDefined()
    },
  )

  it('takes wheels to the end for one finish as every page comes on the way', async () => {
    await serveComicArtwork(async () => {
      await new Promise((r) => setTimeout(r, 60))
      return 200
    }, mixed)
    await open({ width: 400, height: 800 })
    for (let i = 0; i < 80 && saved().length === 0; i++) {
      await wheel(200)
      await wait(60)
    }
    await wait(700)
    expect(onTop()).toBeGreaterThan(8)
    expect(came(PAGES - 1)).toBe(true)
    expect(saved()).toHaveLength(1)
    expect(saved()[0].end).toBeDefined()
  })

  it.each(toTheEnd.slice(0, 3))(
    'takes %s for a finish once the strip is at rest, where pages came all through its scroll',
    async (_, move) => {
      await serveComicArtwork()
      await open({
        places: [{ edition: 'raw', slot: 10, updated: 'now' }],
        width: 400,
        height: 500,
      })
      await comes(...images().keys())
      await wait(300)
      let changes = 0
      let started = 0
      let ended = false
      let early = 0
      // Longer than an input counts for by itself, and past the scroll's end. In
      // every frame: after one with no page coming, a finish is rightly taken
      // where the last page is in view.
      const come = () => {
        started ||= performance.now()
        early += saved().length
        group(0).style.height = `${700 + ++changes}px`
        if (performance.now() - started < 600) requestAnimationFrame(come)
      }
      area().addEventListener('scroll', come, { once: true })
      // Ahead of the reader’s own listener, which would find nothing changed.
      const atEnd = () => {
        ended = true
        group(0).style.height = `${700 + ++changes}px`
      }
      window.addEventListener('scrollend', atEnd, true)
      onTestFinished(() => window.removeEventListener('scrollend', atEnd, true))
      await move()
      await expect.poll(() => ended).toBe(true)
      await expect.poll(() => saved().length, ARTWORK_WITHIN).toBe(1)
      expect(early).toBe(0)
      expect(saved()[0].end).toBeDefined()
    },
  )

  it('takes a wheel for a finish where the strip changes size last after its last scroll event', async () => {
    await serveComicArtwork()
    await open({
      places: [{ edition: 'raw', slot: 10, updated: 'now' }],
      width: 400,
      height: 500,
    })
    await comes(...images().keys())
    await wait(300)
    let { height } = group(PAGES - 1).getBoundingClientRect()
    let after = 0
    let ended = false
    let scrolls = 0
    // The last page grows at its foot, which makes no scroll: in every frame,
    // and ahead of the reader's own listener.
    const grow = () => {
      group(PAGES - 1).style.height = `${++height}px`
    }
    const come = () => {
      grow()
      if (ended) after += 1
      if (after < 12) requestAnimationFrame(come)
    }
    area().addEventListener('scroll', come, { once: true })
    window.addEventListener('scroll', grow, true)
    onTestFinished(() => window.removeEventListener('scroll', grow, true))
    area().addEventListener('scroll', () => {
      if (after > 0) scrolls += 1
    })
    area().addEventListener('scrollend', () => {
      ended = true
    })
    await wheel(600)
    await expect.poll(() => after).toBe(12)
    await expect.poll(() => saved().length, ARTWORK_WITHIN).toBe(1)
    expect(saved()[0].end).toBeDefined()
    expect(scrolls).toBe(0)
  })

  it('takes a short wheel for no finish where the strip gets shorter under it and so is at its end', async () => {
    await serveComicArtwork()
    await open({
      places: [{ edition: 'raw', slot: 10, updated: 'now' }],
      width: 400,
      height: 500,
    })
    await comes(...images().keys())
    await wait(300)
    area().addEventListener(
      'scroll',
      () => {
        group(10).style.height = '200px'
        group(11).style.height = '280px'
      },
      { once: true },
    )
    await wheel(20)
    await wait(700)
    expect(below(11)).toBeLessThan(300)
    expect(saved()).toEqual([])
  })

  it.each([
    ['into view', WIDE, TALL],
    ['to the bottom', [600, 300], WIDE],
  ] as const)(
    'takes a short wheel for no finish where pages coming bring the end %s',
    async (_, read, last) => {
      const held = deferred<void>()
      await serveComicArtwork(
        async (slot) => {
          if (slot < PAGES - 1) await held.promise
          return 200
        },
        (slot) => (slot === 10 ? [...read] : slot === 11 ? [...last] : TALL),
      )
      await open({
        places: [{ edition: 'raw', slot: 10, updated: 'now' }],
        width: 400,
        height: 500,
      })
      images()[PAGES - 1].loading = 'eager'
      await comes(PAGES - 1)
      expect(below(11)).toBeGreaterThan(500)
      await wheel(20)
      // The wheel has scrolled, and is still the last thing the reader did.
      await expect.poll(() => below(10)).toBeLessThan(-19)
      held.resolve()
      await comes(9, 10)
      await wait(600)
      expect(below(11)).toBeLessThan(400)
      expect(saved()).toEqual([])
    },
  )

  it('takes a wheel for no finish where only the last page has come', async () => {
    const held = deferred<void>()
    await serveComicArtwork(async (slot) => {
      if (slot !== PAGES - 1) await held.promise
      return 200
    })
    await open({ places: [{ edition: 'raw', slot: 2, updated: 'now' }] })
    images()[PAGES - 1].loading = 'eager'
    await comes(PAGES - 1)
    await wheel(120)
    await wait(150)
    await wheel(120)
    await wait(600)
    expect(saved()).toEqual([])
    expect(onTop()).toBe(2)
    held.resolve()
  })

  it.each([
    ['is no finish where that page is a long one', [600, 3000], 0],
    ['is a finish where that page leaves the last in view', [600, 900], 1],
  ] as const)(
    'the last page seen under one still to come %s',
    async (_, size, finishes) => {
      const held = deferred<void>()
      await serveComicArtwork(
        async (slot) => {
          if (slot === 10) await held.promise
          return 200
        },
        (slot) => (slot === 10 ? [...size] : [600, 900]),
      )
      await open({
        places: [{ edition: 'raw', slot: 10, updated: 'now' }],
        width: 400,
        height: 800,
      })
      await comes(11)
      await wheel(20)
      await wait(600)
      expect(saved()).toEqual([])
      held.resolve()
      await comes(10)
      await wait(600)
      expect(saved().filter((at) => at.end)).toHaveLength(finishes)
      expect(saved()).toHaveLength(finishes)
    },
  )

  it('keeps a finish through a page above that comes first and moves the end for a moment', async () => {
    const above = deferred<void>()
    const read = deferred<void>()
    await serveComicArtwork(
      async (slot) => {
        if (slot === 9) await above.promise
        if (slot === 10) await read.promise
        return 200
      },
      (slot) => (slot === 9 ? [600, 3000] : [600, 900]),
    )
    await open({
      places: [{ edition: 'raw', slot: 10, updated: 'now' }],
      width: 400,
      height: 800,
    })
    await comes(11)
    await wheel(20)
    await wait(400)
    // Between a page's coming and the frame that puts the strip right, what
    // stands below it is out of place. Whether a `load` is heard then is
    // chance, so it is made to be.
    const misplaced = (event: Event) => {
      if (event.target !== images()[9]) return
      const { scrollTop } = area()
      area().scrollTop = 0
      requestAnimationFrame(() => {
        area().scrollTop = scrollTop
      })
    }
    // On the way down, ahead of the reader's own listener.
    document.addEventListener('load', misplaced, true)
    onTestFinished(() => document.removeEventListener('load', misplaced, true))
    above.resolve()
    await comes(9)
    await wait(200)
    expect(saved()).toEqual([])
    read.resolve()
    await comes(10)
    await expect.poll(() => saved().length).toBe(1)
    expect(saved()[0].end).toBeDefined()
  })
})
