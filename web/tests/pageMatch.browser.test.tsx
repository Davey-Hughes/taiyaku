import { act } from 'react'
import { MemoryRouter } from 'react-router'
import { beforeEach, expect, it, onTestFinished, vi } from 'vitest'
import { page } from 'vitest/browser'
import '../src/index.css'
import type { ArtworkHug } from '../src/modules/fit'
import { paintedBox } from '../src/notes'
import { pageMeasurer } from '../src/pageMatch/measurer'
import { withoutAct } from './support/act'
import { fakeResolver, whole } from './support/fixtures'
import { beforeUnmount, mount, unmount } from './support/mount'
import type { ScenePage } from './support/pageScenes'
import { serveScenes, TEST_SCENES } from './support/servedScenes'

/**
 * The page a flip shows, and the companion in Compare editions, drawn lined up
 * with the read page, through the whole reader. Both editions are served as
 * generated scenes, `en`'s art 5.1% smaller and lower on its page than
 * `raw`'s, and each drawn page's art is found from where the browser lays its
 * `<img>` out. In a browser because that layout is the thing measured.
 */

const ports = vi.hoisted(() => ({
  putProgress: vi.fn(),
}))

/**
 * This test's work, which names its page addresses and its files: the
 * document keeps an image by its address, `draw.ts` a frame, and the measurer
 * a pair that failed by its files, so each test has its own.
 */
const current = vi.hoisted(() => ({ slug: '' }))
let tests = 0

const PAGES = 6

vi.mock('../src/resolver', () => {
  const pairs: Record<string, number> = {}
  for (let i = 0; i < PAGES; i++) {
    pairs[`raw|en|${i}`] = i
    pairs[`en|raw|${i}`] = i
  }
  return {
    ensureWasmInit: async () => undefined,
    wasmResolver: async () => {
      const resolver = fakeResolver(
        { raw: whole(PAGES), en: whole(PAGES) },
        pairs,
      )
      return {
        ...resolver,
        memberPage: (edition: string, index: number) => {
          const at = resolver.memberPage(edition, index)
          return at && { ...at, sha256: `${current.slug}-${edition}` }
        },
      }
    },
  }
})

vi.mock('../src/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/api')>()),
  ...ports,
  getProgressState: async () => ({
    positions: [{ edition: 'raw', slot: 2, updated: 'now' }],
  }),
  getSidecarWithEtag: async () => ({
    json: JSON.stringify({
      work: { reading: 'ltr' },
      editions: { en: {}, raw: {} },
      hub: 'raw',
      alignments: [{ from: 'raw', to: 'en', quality: { verdict: 'sound' } }],
    }),
    etag: 's1',
  }),
  getNotes: async (work: string) => ({ doc: { work, notes: [] }, etag: 'n1' }),
}))

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  work: async () => undefined,
}))

const { default: App } = await import('../src/App')

type Editions = Record<'raw' | 'en', ScenePage>

const FULL: Editions = {
  raw: { width: 680, height: 960, scene: 'panels', art: [46.24, 48, 864] },
  en: { width: 640, height: 960, scene: 'panels', art: [41.2, 88, 820] },
}

/** The same pages at half size, smaller than the box they are drawn in. */
const HALF: Editions = {
  raw: { width: 340, height: 480, scene: 'panels', art: [23.12, 24, 432] },
  en: { width: 320, height: 480, scene: 'panels', art: [20.6, 44, 410] },
}

/** What the served pages are, read as each request is answered. */
let scenes = FULL
/** Every page address asked for in this test, in order. */
let asked: string[] = []

let drains = 0
/**
 * Waits for the measurement still running when a test ends, which would
 * otherwise hold the measurer, one pair at a time, into the next test. A pair
 * asked for waits for the one running; this one cannot be decoded, so it then
 * fails at once. A new pair each time, since a pair that failed is not tried
 * again.
 */
async function drain(): Promise<void> {
  drains += 1
  await pageMeasurer.ensure({
    pair: {
      a: { sha256: 'drain', page: 2 * drains },
      b: { sha256: 'drain', page: 2 * drains + 1 },
    },
    a: 'data:,',
    b: 'data:,',
  })
}

beforeEach(async () => {
  tests += 1
  current.slug = `vol-${tests}`
  vi.resetAllMocks()
  localStorage.clear()
  ports.putProgress.mockResolvedValue({ kind: 'saved' })
  scenes = FULL
  asked = await serveScenes((edition, index) =>
    index < PAGES && (edition === 'raw' || edition === 'en')
      ? scenes[edition]
      : undefined,
  )
  // After the readers are closed (`mount.ts`, in an `afterEach`), so no new
  // pair starts, and before the pages stop being served: `onTestFinished`
  // hooks run last registered first.
  onTestFinished(drain)
})

/**
 * Waits until `check` holds, however long that takes: pages are served,
 * decoded and measured at the machine's pace, so a deadline would be a guess
 * at its speed. The test's own timeout ends a wait for what never holds.
 */
async function until(check: () => boolean): Promise<void> {
  while (!check()) {
    await act(async () => {
      await new Promise((r) => setTimeout(r, 10))
    })
  }
}

async function pause(ms: number): Promise<void> {
  await act(async () => {
    await new Promise((r) => setTimeout(r, ms))
  })
}

function press(key: string) {
  act(() => {
    document.body.dispatchEvent(
      new KeyboardEvent('keydown', { key, bubbles: true }),
    )
  })
}

/** The reader at `width` by `height`, at `raw` slot 2, loaded. */
async function open(width: number, height: number): Promise<HTMLElement> {
  await page.viewport(width, height)
  const host = mount(
    <MemoryRouter>
      <div style={{ position: 'fixed', inset: 0 }}>
        <App work={current.slug} onLeave={() => {}} />
      </div>
    </MemoryRouter>,
  )
  await until(() => document.querySelector('.reader') !== null)
  await until(() => drawn('raw', 2))
  return host
}

const compare = () =>
  localStorage.setItem(
    'taiyaku.prefs.layout',
    JSON.stringify({ mode: 'compare' }),
  )

/**
 * The pages stored for the pair of files, `en`'s page then `raw`'s: each
 * edition's one file is named by this test and the edition, and `cache.ts`
 * keys a pair of files by their two names in order.
 */
function stored(): string[] {
  const { slug } = current
  const value = localStorage.getItem(
    `taiyaku.page-match.${slug}-en.${slug}-raw`,
  )
  return value === null ? [] : Object.keys(JSON.parse(value).pages)
}

/**
 * Waits until each of `pages` is measured and stored. Under a full run the
 * rig is the slow part: it draws each page it serves and encodes it on this
 * page's own thread, the reader's, and answers through Vitest's connection to
 * the browser, so its pace is the loaded machine's.
 */
async function measured(...pages: string[]): Promise<void> {
  await until(() => pages.every((page) => stored().includes(page)))
}

/**
 * Rests in One page at `raw` slot 2 until `pages` are measured, then closes
 * the reader: the reader opened next draws them lined up as they appear, where
 * a first measurement can outlast `WAIT_CAP_MS` on a loaded machine.
 */
async function measureFirst(...pages: string[]): Promise<void> {
  const one = await open(800, 1000)
  await measured(...pages)
  unmount(one)
}

/**
 * Resolves once a page-area `<img>` loads a page at `address`. The swap's own
 * `load` listener sits on the page area, in the capture phase, so it hears
 * the same dispatch.
 */
function loadOf(address: RegExp): Promise<void> {
  const area = document.querySelector('.page-area') as HTMLElement
  return new Promise((resolve) => {
    const heard = (event: Event) => {
      if (!address.test((event.target as Element).getAttribute('src') ?? ''))
        return
      area.removeEventListener('load', heard, true)
      resolve()
    }
    area.addEventListener('load', heard, true)
  })
}

/** Waits for `load`, then a frame, for any view the swap set to be drawn. */
async function swapped(load: Promise<void>): Promise<void> {
  await act(async () => {
    await load
    await new Promise<void>((r) => requestAnimationFrame(() => r()))
  })
}

/** The `Viewport` wrapper's transform, which draws the view. */
function viewTransform(): string {
  const wrapper = [
    ...document.querySelectorAll<HTMLElement>('.page-area div'),
  ].find((div) => div.style.willChange === 'transform')
  if (!wrapper) throw new Error('no Viewport wrapper')
  return wrapper.style.transform
}

/** The page area's `<img>` drawing `edition`'s page `index`. */
function imgOf(
  edition: keyof Editions,
  index: number,
): HTMLImageElement | undefined {
  const address = new RegExp(`/${edition}/pages/${index}(\\?|$)`)
  return [
    ...document.querySelectorAll<HTMLImageElement>('.page-area img'),
  ].find((img) => address.test(img.getAttribute('src') ?? ''))
}

const drawn = (edition: keyof Editions, index: number) =>
  (imgOf(edition, index)?.naturalWidth ?? 0) > 0

function hugOf(img: HTMLImageElement): ArtworkHug {
  const at = img.style.objectPosition
  return at === '0% 50%'
    ? 'left-edge'
    : at === '100% 50%'
      ? 'right-edge'
      : 'centre'
}

interface Art {
  /** The painted page's left edge. */
  left: number
  /** The art's centre, across and down, and its height. */
  x: number
  y: number
  h: number
}

/** Where `img`'s art is drawn: the painted page within its rect, transform included, and the scene's art within that. */
function artBox(img: HTMLImageElement, scene: ScenePage): Art {
  const rect = img.getBoundingClientRect()
  const painted = paintedBox(
    { w: img.naturalWidth, h: img.naturalHeight },
    { w: rect.width, h: rect.height },
    hugOf(img),
  )
  if (!scene.art) throw new Error('a scene with no art')
  const [left, top, height] = scene.art
  const unit = painted.h / scene.height
  const width = TEST_SCENES.panels.width * height
  return {
    left: rect.left + painted.x,
    x: rect.left + painted.x + (left + width / 2) * unit,
    y: rect.top + painted.y + (top + height / 2) * unit,
    h: height * unit,
  }
}

/**
 * Heights within 0.5%, and centres within 0.5% of the read page's art height:
 * down always, and across unless the two are drawn side by side.
 */
function expectLinedUp(art: Art, read: Art, across = true): void {
  const off = {
    height: Math.abs(art.h - read.h) / read.h,
    across: across ? Math.abs(art.x - read.x) / read.h : 0,
    down: Math.abs(art.y - read.y) / read.h,
  }
  expect(off.height, 'height').toBeLessThanOrEqual(0.005)
  expect(off.across, 'across').toBeLessThanOrEqual(0.005)
  expect(off.down, 'down').toBeLessThanOrEqual(0.005)
}

function expectPlain(img: HTMLImageElement | undefined): void {
  expect(img).toBeDefined()
  expect(img?.style.transform).toBe('')
  expect(img?.hasAttribute('data-lined-up')).toBe(false)
}

/** The two cells of Compare editions, read left: the read page and the companion. */
function cells(): { read: HTMLImageElement; companion: HTMLImageElement } {
  const [read, companion] = [
    ...document.querySelectorAll<HTMLImageElement>('.compared img'),
  ]
  return { read, companion }
}

/**
 * The companion level with the read page and meeting it at the seam: art
 * heights and vertical centres within the bounds, its painted page starting at
 * its cell's seam edge, and nothing of it reaching into the read cell.
 */
function expectCompared(
  read: { img: HTMLImageElement; scene: ScenePage },
  companion: { img: HTMLImageElement; scene: ScenePage },
): void {
  const readArt = artBox(read.img, read.scene)
  const art = artBox(companion.img, companion.scene)
  expectLinedUp(art, readArt, false)
  const cell = (
    companion.img.parentElement as HTMLElement
  ).getBoundingClientRect()
  const readCell = (
    read.img.parentElement as HTMLElement
  ).getBoundingClientRect()
  expect(Math.abs(art.left - cell.left)).toBeLessThanOrEqual(1)
  expect(art.left).toBeGreaterThanOrEqual(readCell.right - 1)
}

it("a flip draws the other edition's art where the read page's art is", async () => {
  await open(800, 1000)
  await measured('2.2')
  const read = artBox(imgOf('raw', 2) as HTMLImageElement, FULL.raw)
  press(' ')
  await until(() => drawn('en', 2))
  const flipped = imgOf('en', 2) as HTMLImageElement
  expectLinedUp(artBox(flipped, FULL.en), read)
})

it("a flip lines the art up where the box's width limits both pages", async () => {
  await open(600, 1000)
  const raw = imgOf('raw', 2) as HTMLImageElement
  // Narrower than either page, so each page's art height follows its own
  // shape and the anchor's frame decides the scale.
  const rect = raw.getBoundingClientRect()
  expect(rect.width / rect.height).toBeLessThan(640 / 960)
  await measured('2.2')
  const read = artBox(raw, FULL.raw)
  press(' ')
  await until(() => drawn('en', 2))
  expectLinedUp(artBox(imgOf('en', 2) as HTMLImageElement, FULL.en), read)
})

it('Compare editions draws the companion level with the read page and meeting it at the seam', async () => {
  await measureFirst('2.2')
  compare()
  await open(1400, 900)
  await until(() => drawn('en', 2))
  const { read, companion } = cells()
  expect(read).toBe(imgOf('raw', 2))
  expect(companion).toBe(imgOf('en', 2))
  expectCompared(
    { img: read, scene: FULL.raw },
    { img: companion, scene: FULL.en },
  )
})

it("in Compare editions the read page is presented without waiting for the companion's measurement", async () => {
  // Nothing measured ahead, and a measurement asked for never lands: a
  // companion that waited for one would hold the read page beside it.
  const ahead = vi.spyOn(pageMeasurer, 'ahead').mockImplementation(() => {})
  const ensure = vi
    .spyOn(pageMeasurer, 'ensure')
    .mockImplementation(() => new Promise<void>(() => {}))
  const restore = () => {
    ahead.mockRestore()
    ensure.mockRestore()
  }
  // Before `drain`, which asks the measurer itself.
  onTestFinished(restore)
  compare()
  await open(1400, 900)
  await until(() => drawn('en', 2))
  press('ArrowRight')
  await until(() => drawn('raw', 3) && drawn('en', 3))
  expect(ensure).not.toHaveBeenCalled()
  expectPlain(cells().read)
  expectPlain(cells().companion)
  // Measured once the reader rests, it is drawn the next time it appears.
  restore()
  press('ArrowLeft')
  await until(() => drawn('raw', 2) && drawn('en', 2))
  await measured('3.3')
  press('ArrowRight')
  await until(
    () =>
      drawn('raw', 3) && imgOf('en', 3)?.hasAttribute('data-lined-up') === true,
  )
  expectPlain(cells().read)
})

it('the read page is never moved', async () => {
  const one = await open(800, 1000)
  // Both places below measured first, so each page is lined up as it appears.
  await measured('2.2', '3.3')
  press(' ')
  await until(() => imgOf('en', 2)?.hasAttribute('data-lined-up') === true)
  press(' ')
  await until(() => drawn('raw', 2))
  expectPlain(imgOf('raw', 2))
  unmount(one)

  compare()
  await open(1400, 900)
  await until(() => imgOf('en', 2)?.hasAttribute('data-lined-up') === true)
  expectPlain(cells().read)
  // A turn presents a new read page, chosen for as it appears.
  press('ArrowRight')
  await until(
    () =>
      drawn('raw', 3) && imgOf('en', 3)?.hasAttribute('data-lined-up') === true,
  )
  expect(cells().read).toBe(imgOf('raw', 3))
  expectPlain(cells().read)
})

it('with Page matching off, both editions are drawn as today', async () => {
  localStorage.setItem(
    'taiyaku.prefs.page-match',
    JSON.stringify({ enabled: false }),
  )
  await open(800, 1000)
  const read = artBox(imgOf('raw', 2) as HTMLImageElement, FULL.raw)
  press(' ')
  await until(() => drawn('en', 2))
  const flipped = artBox(imgOf('en', 2) as HTMLImageElement, FULL.en)
  expect(Math.abs(flipped.h - read.h) / read.h).toBeGreaterThan(0.03)
  for (const img of document.querySelectorAll<HTMLImageElement>('img'))
    expect(img.style.transform).toBe('')
})

it('with Prefetch off, nothing is measured or lined up', async () => {
  const plain = () => {
    for (const img of document.querySelectorAll<HTMLImageElement>('img'))
      expectPlain(img)
  }
  // Measured with Prefetch on first, so a match handed at this place would
  // have a correction to draw.
  const on = await open(800, 1000)
  await measured('2.2')
  press(' ')
  await until(() => imgOf('en', 2)?.hasAttribute('data-lined-up') === true)
  // What measuring asks for, seen here so the check below can see it too.
  const small = /[?&]w=512(&|$)/
  expect(asked.some((url) => small.test(url))).toBe(true)
  unmount(on)
  localStorage.setItem(
    'taiyaku.prefs.prefetch',
    JSON.stringify({ enabled: false }),
  )
  const from = asked.length
  await open(800, 1000)
  press(' ')
  await until(() => drawn('en', 2))
  plain()
  // And at a place never measured, where measuring would ask for both pages:
  // outside the pairs measured around slot 2 above.
  press(' ')
  await until(() => drawn('raw', 2))
  press('ArrowLeft')
  await until(() => drawn('raw', 1))
  press('ArrowLeft')
  await until(() => drawn('raw', 0))
  // Past `RAPID_MS`, so a flip that measured would wait for its measurement.
  await pause(400)
  press(' ')
  await until(() => drawn('en', 0))
  await pause(500)
  plain()
  expect(asked.slice(from).filter((url) => small.test(url))).toEqual([])
})

it('a turn after a flip draws the new read page plain', async () => {
  await open(800, 1000)
  press(' ')
  await until(() => drawn('en', 2))
  press('ArrowRight')
  await until(() => drawn('en', 3))
  const turned = imgOf('en', 3) as HTMLImageElement
  expectPlain(turned)
  const read = artBox(turned, FULL.en)
  await measured('3.3')
  press(' ')
  await until(() => drawn('raw', 3))
  expectLinedUp(artBox(imgOf('raw', 3) as HTMLImageElement, FULL.raw), read)
})

it('Space in Compare editions lines the companion up with the new read page', async () => {
  await measureFirst('2.2')
  compare()
  await open(1400, 900)
  await until(() => imgOf('en', 2)?.hasAttribute('data-lined-up') === true)
  press(' ')
  await until(() => {
    const { read, companion } = cells()
    return (
      read === imgOf('en', 2) &&
      companion === imgOf('raw', 2) &&
      drawn('en', 2) &&
      drawn('raw', 2)
    )
  })
  const { read, companion } = cells()
  expectPlain(read)
  expectCompared(
    { img: read, scene: FULL.en },
    { img: companion, scene: FULL.raw },
  )
})

it('a page once drawn is not moved', async () => {
  await open(800, 1000)
  const img = imgOf('raw', 2) as HTMLImageElement
  const flipped = /\/en\/pages\/3(\?|$)/
  const drawnAs = () => ({
    transform: img.style.transform,
    linedUp: img.hasAttribute('data-lined-up'),
  })
  const atPresent: ReturnType<typeof drawnAs>[] = []
  const watch = new MutationObserver(() => {
    if (flipped.test(img.getAttribute('src') ?? '')) atPresent.push(drawnAs())
  })
  watch.observe(img, { attributeFilter: ['src'] })
  beforeUnmount(() => watch.disconnect())
  // A turn and a flip inside `RAPID_MS`, before anything is measured: the
  // flipped page is shown once it decodes, with nothing to line it up by.
  press('ArrowRight')
  press(' ')
  // Outside `act`, which would run every effect in the pass that commits: here
  // the observer looks at the commit that draws the page, as a reader would.
  await withoutAct(async () => {
    while (atPresent.length === 0) await new Promise((r) => setTimeout(r, 10))
  })
  expect(atPresent).toEqual([{ transform: '', linedUp: false }])
  // Resting on it, the reader measures its pair under it.
  await measured('3.3')
  // A render that changes nothing on the page, the digit for the edition
  // already on screen: a correction chosen again as it renders, rather than
  // kept from the present, would show now.
  press('2')
  await pause(200)
  expect(imgOf('en', 3)).toBe(img)
  expect(drawnAs()).toEqual(atPresent[0])
})

it('with Upscale to fit off, small pages line up at their own size', async () => {
  localStorage.setItem(
    'taiyaku.prefs.fit',
    JSON.stringify({ upscaleToFit: false }),
  )
  scenes = HALF
  await open(800, 1000)
  const raw = imgOf('raw', 2) as HTMLImageElement
  expect(raw.naturalHeight).toBe(480)
  await measured('2.2')
  const read = artBox(raw, HALF.raw)
  press(' ')
  await until(() => drawn('en', 2))
  expectLinedUp(artBox(imgOf('en', 2) as HTMLImageElement, HALF.en), read)
})

it('stays lined up after the window is resized', async () => {
  await measureFirst('2.2')
  compare()
  await open(1400, 900)
  await until(() => imgOf('en', 2)?.hasAttribute('data-lined-up') === true)
  const before = cells().read.getBoundingClientRect().width
  await page.viewport(1100, 900)
  await until(() => cells().read.getBoundingClientRect().width !== before)
  await until(() => drawn('raw', 2) && drawn('en', 2))
  await pause(100)
  const { read, companion } = cells()
  expectCompared(
    { img: read, scene: FULL.raw },
    { img: companion, scene: FULL.en },
  )
})

it('resting on a page measures its pairs before any flip', async () => {
  await open(800, 1000)
  await measured('1.1', '2.2', '3.3', '4.4')
  // The place, the two after it and the one before: nothing further off.
  expect(stored().sort()).toEqual(['1.1', '2.2', '3.3', '4.4'])
})

it('turning quickly measures nothing until the reader rests', async () => {
  await open(800, 1000)
  await measured('1.1', '2.2', '3.3', '4.4')
  const small = new RegExp(`/${current.slug}/.+[?&]w=512(&|$)`)
  const started: { url: string; at: number }[] = []
  const note = (entries: PerformanceEntryList) => {
    for (const entry of entries)
      if (small.test(entry.name))
        started.push({ url: entry.name, at: entry.startTime })
  }
  const requests = new PerformanceObserver((list) => note(list.getEntries()))
  requests.observe({ type: 'resource' })
  beforeUnmount(() => requests.disconnect())
  const first = performance.now()
  press('ArrowRight')
  await pause(50)
  press('ArrowRight')
  await pause(50)
  // Read before the last press, so the rest that press starts begins after it.
  const last = performance.now()
  press('ArrowRight')
  await measured('5.5')
  note(requests.takeRecords())
  // The design's rest, written out rather than imported so that the test does
  // not move with `REST_MS`.
  const rest = 150
  expect(started.filter(({ at }) => at >= first && at < last + rest)).toEqual(
    [],
  )
  // And the requests are seen: slot 5's pair was measured once the reader
  // rested there.
  expect(started.some(({ url }) => /\/pages\/5\?/.test(url))).toBe(true)
})

it('a zoomed view carries across a lined-up flip unchanged', async () => {
  // Narrower than either page, so the two are drawn at different heights and
  // mapping the view through their frames would move it.
  await open(600, 1000)
  await measured('2.2')
  const raw = imgOf('raw', 2) as HTMLImageElement
  const whole = viewTransform()
  const plainSrc = raw.src
  press('=')
  press('=')
  // Drawn from the larger rendition zooming asks for, so the flip measures the
  // page on screen rather than finding none to carry the view from.
  await until(
    () => raw.src !== plainSrc && raw.complete && raw.naturalWidth > 0,
  )
  const before = viewTransform()
  expect(before).not.toBe(whole)
  const read = artBox(raw, FULL.raw)
  const flipped = loadOf(/\/en\/pages\/2(\?|$)/)
  press(' ')
  await until(
    () =>
      drawn('en', 2) && imgOf('en', 2)?.hasAttribute('data-lined-up') === true,
  )
  await swapped(flipped)
  expect(viewTransform()).toBe(before)
  expectLinedUp(artBox(imgOf('en', 2) as HTMLImageElement, FULL.en), read)
  // And back: the read page is drawn where it always is, so the view stays.
  const back = loadOf(/\/raw\/pages\/2(\?|$)/)
  press(' ')
  await until(() => drawn('raw', 2) && imgOf('en', 2) === undefined)
  await swapped(back)
  expect(viewTransform()).toBe(before)
})

it('without a correction, a zoomed flip maps the view as before', async () => {
  localStorage.setItem(
    'taiyaku.prefs.page-match',
    JSON.stringify({ enabled: false }),
  )
  await open(600, 1000)
  const raw = imgOf('raw', 2) as HTMLImageElement
  const plainSrc = raw.src
  press('=')
  press('=')
  await until(
    () => raw.src !== plainSrc && raw.complete && raw.naturalWidth > 0,
  )
  const before = viewTransform()
  press(' ')
  await until(() => drawn('en', 2))
  await until(() => viewTransform() !== before)
})
