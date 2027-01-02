import { act } from 'react'
import { MemoryRouter } from 'react-router'
import { beforeEach, expect, it, onTestFinished, vi } from 'vitest'
import { page } from 'vitest/browser'
import '../src/index.css'
import { deferred } from './support/async'
import { ARTWORK_WITHIN, serveComicArtwork } from './support/comicArtwork'
import { fakeResolver, whole } from './support/fixtures'
import { mount } from './support/mount'
import { mouse } from './support/mouse'

const ports = vi.hoisted(() => ({
  getProgressPositions: vi.fn(),
  putProgress: vi.fn(),
}))

vi.mock('../src/resolver', () => ({
  ensureWasmInit: async () => undefined,
  wasmResolver: async () => fakeResolver({ raw: whole(6) }, {}),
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
      editions: { raw: {} },
      hub: 'raw',
      alignments: [],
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

const work = 'thumb-test'
const at = { sha256: 'raw', nth: 0, page: 5 }
const finish = { edition: 'raw', slot: 5, at, end: { kind: 'comic', at } }

beforeEach(() => {
  vi.resetAllMocks()
  localStorage.clear()
  localStorage.setItem(
    'taiyaku.prefs.layout',
    JSON.stringify({ mode: 'scroll' }),
  )
  ports.putProgress.mockResolvedValue({ kind: 'saved' })
})

async function reader(last?: Promise<number>) {
  await serveComicArtwork((i) => (i === 5 && last ? last : 200))
  await page.viewport(last ? 1440 : 800, 600)
  const host = mount(
    <MemoryRouter>
      <div style={{ position: 'fixed', inset: 0 }}>
        <App work={work} onLeave={() => {}} />
      </div>
    </MemoryRouter>,
  )
  const area = () => host.querySelector<HTMLDivElement>('.page-area')
  await expect.poll(area).not.toBeNull()
  const scroller = area()!
  const images = [...scroller.querySelectorAll('img')]
  expect(images).toHaveLength(6)
  for (const image of images) image.loading = 'eager'
  await expect
    .poll(
      () =>
        (last ? images.slice(0, -1) : images).every(
          (image) => image.naturalWidth > 0,
        ),
      ARTWORK_WITHIN,
    )
    .toBe(true)
  return scroller
}

async function dragThumb(area: HTMLElement, towardEnd: boolean) {
  const { left, top, right, bottom } = area.getBoundingClientRect()
  const gutter = area.offsetWidth - area.clientWidth
  expect(gutter).toBeGreaterThan(0)
  const x = right - gutter / 2
  expect(x).toBeGreaterThan(left + area.clientWidth)
  const [start, stop] = towardEnd
    ? [top + 24, bottom - 2]
    : [bottom - 24, top + 2]
  await mouse.moveTo(x, start)
  await mouse.press()
  await mouse.moveTo(x, stop)
  await mouse.release()
}

async function positionWithoutInput(area: HTMLElement, top: number) {
  area.scrollTop = top
  await new Promise<void>((resolve) =>
    requestAnimationFrame(() => requestAnimationFrame(() => resolve())),
  )
  act(() => window.dispatchEvent(new Event('pagehide')))
  expect(ports.putProgress).not.toHaveBeenCalled()
}

it('observes a loaded ending reached by dragging the native scrollbar thumb', async () => {
  ports.getProgressPositions.mockResolvedValue([
    { edition: 'raw', slot: 0, updated: 'now' },
  ])
  const area = await reader()
  expect(area.scrollTop).toBe(0)
  await positionWithoutInput(area, area.scrollHeight)
  await positionWithoutInput(area, 0)
  await dragThumb(area, true)
  await expect
    .poll(() => area.scrollTop + area.clientHeight)
    .toBe(area.scrollHeight)
  await expect
    .poll(() => ports.putProgress.mock.calls)
    .toEqual([[work, expect.objectContaining(finish)]])
})

it('replaces a saved finish after dragging the native scrollbar thumb away', async () => {
  ports.getProgressPositions.mockResolvedValue([{ ...finish, updated: 'now' }])
  const area = await reader()
  // Restore selects the last group's start. Put its thumb at the bottom before
  // grabbing it.
  await positionWithoutInput(area, 0)
  await positionWithoutInput(area, area.scrollHeight)
  await dragThumb(area, false)
  await expect.poll(() => area.scrollTop).toBe(0)
  await expect
    .poll(() => ports.putProgress.mock.calls)
    .toEqual([
      [
        work,
        expect.objectContaining({
          edition: 'raw',
          slot: 0,
          at: { sha256: 'raw', nth: 0, page: 0 },
        }),
      ],
    ])
})

const saved = () => ports.putProgress.mock.calls.map(([, at]) => at)
const wait = (ms: number) =>
  act(async () => {
    await new Promise((resolve) => setTimeout(resolve, ms))
  })

it.each(['the strip', 'a button'])(
  'saves the page a thumb drag back from a finish leaves the strip at, held still on the way, with the focus on %s',
  async (focused) => {
    ports.getProgressPositions.mockResolvedValue([
      { ...finish, updated: 'now' },
    ])
    const area = await reader()
    await positionWithoutInput(area, 0)
    await positionWithoutInput(area, area.scrollHeight)
    const button = document.body.appendChild(document.createElement('button'))
    onTestFinished(() => button.remove())
    const on = focused === 'the strip' ? area : button
    act(() => on.focus({ preventScroll: true }))
    expect(document.activeElement).toBe(on)
    const { top, right, bottom } = area.getBoundingClientRect()
    const x = right - (area.offsetWidth - area.clientWidth) / 2
    await mouse.moveTo(x, bottom - 24)
    await mouse.press()
    expect(document.activeElement).not.toBe(button)
    await mouse.moveTo(x, (top + bottom) / 2)
    await wait(600)
    expect(saved().at(-1).slot).toBeGreaterThan(0)
    await mouse.moveTo(x, top + 2)
    await mouse.release()
    await expect.poll(() => area.scrollTop).toBe(0)
    await wait(800)
    expect(saved().at(-1)).toMatchObject({ edition: 'raw', slot: 0 })
    const before = saved().length
    await mouse.moveTo(x - 200, (top + bottom) / 2)
    await mouse.wheel(1500)
    await expect.poll(() => area.scrollTop).toBeGreaterThan(1000)
    await wait(800)
    expect(saved()).toHaveLength(before)
  },
)

it('answers the banner with the page a thumb drag leaves the strip at, held still on the way, after a tile was chosen', async () => {
  ports.getProgressPositions.mockResolvedValue([
    { edition: 'raw', slot: 1, updated: 't1', save: 's-own' },
  ])
  ports.putProgress.mockResolvedValueOnce({
    kind: 'conflict',
    positions: [{ edition: 'raw', slot: 5, updated: 't2', save: 's-other' }],
  })
  const area = await reader()
  const { left, top, right, bottom } = area.getBoundingClientRect()
  // Brings up the bars.
  await mouse.moveTo(left + area.clientWidth / 2, (top + bottom) / 2)
  await mouse.click()
  await wait(700)
  const tile = document.querySelectorAll<HTMLButtonElement>(
    '.reader-strip-rail button',
  )[3]
  const box = tile.getBoundingClientRect()
  await mouse.moveTo(box.left + box.width / 2, box.top + box.height / 2)
  await mouse.click()
  const banner = () => document.querySelector('.position-conflict-banner')
  await expect.poll(banner, { timeout: 3000 }).not.toBeNull()
  await wait(600)
  expect(document.activeElement).toBe(tile)
  const x = right - (area.offsetWidth - area.clientWidth) / 2
  const y =
    top + (area.clientHeight * (area.scrollTop + 250)) / area.scrollHeight
  await mouse.moveTo(x, y)
  await mouse.press()
  // In steps, as a hand moves: where macOS shows the bars only when scrolling,
  // Chromium drops a move sent right after this press.
  for (let moved = 10; moved <= 60; moved += 10)
    await mouse.moveTo(x, y - moved)
  await wait(700)
  expect(banner()).toBeNull()
  expect(saved().at(-1).slot).toBeGreaterThan(0)
  await mouse.moveTo(x, top + 2)
  await mouse.release()
  await expect.poll(() => area.scrollTop).toBe(0)
  await wait(800)
  expect(saved().at(-1)).toMatchObject({ edition: 'raw', slot: 0 })
})

it('discards a thumb visit to the ending when the reader leaves before the final image loads', async () => {
  ports.getProgressPositions.mockResolvedValue([
    { edition: 'raw', slot: 0, updated: 'now' },
  ])
  const last = deferred<number>()
  const area = await reader(last.promise)
  const finalImage = area.querySelector<HTMLImageElement>('img[alt="page 6"]')!
  await dragThumb(area, true)
  await expect
    .poll(() => area.scrollTop + area.clientHeight)
    .toBe(area.scrollHeight)
  expect(finalImage.complete).toBe(false)
  await dragThumb(area, false)
  await expect.poll(() => area.scrollTop).toBe(0)
  last.resolve(200)
  await expect
    .poll(() => finalImage.naturalWidth, ARTWORK_WITHIN)
    .toBeGreaterThan(0)
  await positionWithoutInput(area, area.scrollHeight)
})

it('leaves the strip where the scrollbar thumb put it as a page above comes', async () => {
  const held = deferred<number>()
  ports.getProgressPositions.mockResolvedValue([
    { edition: 'raw', slot: 2, updated: 'now' },
  ])
  await serveComicArtwork(
    (slot) => (slot === 1 ? held.promise : 200),
    (slot) => (slot === 1 ? [600, 1400] : [600, 900]),
  )
  // A width no case before this one has asked for, so that nothing is cached.
  await page.viewport(1000, 600)
  const host = mount(
    <MemoryRouter>
      <div style={{ position: 'fixed', inset: 0 }}>
        <App work="thumb-held" onLeave={() => {}} />
      </div>
    </MemoryRouter>,
  )
  await expect
    .poll(() => host.querySelectorAll('.page-area img').length)
    .toBe(6)
  const area = host.querySelector<HTMLDivElement>('.page-area')!
  const read = area.querySelector('[data-comic-scroll-slot="2"]')!
  const below = () =>
    read.getBoundingClientRect().top - area.getBoundingClientRect().top
  await expect.poll(() => Math.abs(below())).toBeLessThan(1)

  const { top, right, height } = area.getBoundingClientRect()
  const x = right - (area.offsetWidth - area.clientWidth) / 2
  const y = top + (height * (area.scrollTop + 300)) / area.scrollHeight
  await mouse.moveTo(x, y)
  await mouse.press()
  await mouse.moveTo(x, y + 12)
  await expect.poll(below).toBeLessThan(-50)
  const from = below()
  held.resolve(200)
  const above = area.querySelector<HTMLImageElement>('img[alt="page 2"]')!
  await expect.poll(() => above.naturalWidth, ARTWORK_WITHIN).toBeGreaterThan(0)
  await expect.poll(() => above.offsetHeight).toBeGreaterThan(2000)
  await mouse.release()
  expect(Math.abs(below() - from)).toBeLessThan(2)
})
