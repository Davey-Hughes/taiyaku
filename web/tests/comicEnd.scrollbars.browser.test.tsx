import { act } from 'react'
import { MemoryRouter } from 'react-router'
import { beforeEach, expect, it, vi } from 'vitest'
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
