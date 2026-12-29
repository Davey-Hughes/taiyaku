import { act } from 'react'
import { MemoryRouter } from 'react-router'
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from 'vitest'
import { cdp, userEvent } from 'vitest/browser'
import type { ServerPosition } from '../src/api'
import { clearBookPreload } from '../src/bookPreload'
import { wordNodes } from '../src/bookPages'
import { BookReader } from '../src/BookReader'
import { GateContext, type Gated } from '../src/gate'
import '../src/index.css'
import type { SeriesDetail, WorkDetail } from '../src/library'
import type { VolumeHandoff } from '../src/reading'
import { deferred } from './support/async'
import { ARTWORK_WITHIN, serveComicArtwork } from './support/comicArtwork'
import { fakeResolver, whole } from './support/fixtures'
import { mount, unmount } from './support/mount'

const ports = vi.hoisted(() => ({
  getSidecarWithEtag: vi.fn(),
  getProgressPositions: vi.fn(),
  getProgressState: vi.fn(),
  getNotes: vi.fn(),
  putNotes: vi.fn(),
  putProgress: vi.fn(),
  patchAlignment: vi.fn(),
  me: vi.fn(),
  logout: vi.fn(),
  listKeys: vi.fn(),
  listSessions: vi.fn(),
  wasmResolver: vi.fn(),
  workDetail: vi.fn(),
  oneSeries: vi.fn(),
}))

vi.mock('taiyaku-wasm', () => ({
  default: async () => undefined,
  WasmSidecar: {
    fromJson: () => {
      throw new Error(
        'taiyaku-wasm is mocked: nothing here may build a real sidecar',
      )
    },
  },
}))

vi.mock('../src/resolver', () => ({
  wasmResolver: ports.wasmResolver,
  ensureWasmInit: async () => undefined,
}))

vi.mock('../src/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/api')>()),
  getSidecarWithEtag: ports.getSidecarWithEtag,
  getProgressPositions: ports.getProgressPositions,
  getProgressState: ports.getProgressState,
  getNotes: ports.getNotes,
  putNotes: ports.putNotes,
  putProgress: ports.putProgress,
  patchAlignment: ports.patchAlignment,
  me: ports.me,
  logout: ports.logout,
  listKeys: ports.listKeys,
  listSessions: ports.listSessions,
}))

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  work: ports.workDetail,
  oneSeries: ports.oneSeries,
}))

const { default: App } = await import('../src/App')
const { page } = await import('vitest/browser')

const WORK = 'vol-01'
const PAGES = 6

const SERIES = { id: 41, title: 'Checked Saves Series' }
const SERIES_DETAIL: SeriesDetail = {
  ...SERIES,
  works: 1,
  editions: 2,
  aligned: 1,
  added: 1,
  unread: 0,
  cover: null,
  titles: [],
}

const WORK_DETAIL: WorkDetail = {
  id: 1,
  slug: WORK,
  title: 'Volume One',
  volume: 1,
  aligned: true,
  pages: PAGES,
  editions: [
    {
      key: 'raw',
      label: 'Raw',
      members: 1,
      pages: PAGES,
      missing: 0,
      cover: `/api/works/${WORK}/raw/pages/0/thumb?v=c0ffee-0-1`,
    },
    {
      key: 'en',
      label: 'English',
      members: 1,
      pages: PAGES,
      missing: 0,
      cover: `/api/works/${WORK}/en/pages/0/thumb?v=c0ffee-0-1`,
    },
  ],
  opens: 'raw',
  unread: false,
  alignments: [],
  series: SERIES,
}

const administrator: Gated = {
  who: {
    user_id: 1,
    admin: true,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  },
  signOut: () => {},
}

const overlaps = (a: DOMRect, b: DOMRect) =>
  a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom

const hitAtCenter = (el: Element): HTMLButtonElement | null => {
  const box = el.getBoundingClientRect()
  return (
    document
      .elementFromPoint(box.left + box.width / 2, box.top + box.height / 2)
      ?.closest('button') ?? null
  )
}

const statusBanner = () =>
  document.querySelector<HTMLElement>(
    '.position-conflict-banner[role="status"]',
  )

const offerButton = () =>
  document.querySelector<HTMLButtonElement>('.position-conflict-offer')

const closeButton = () =>
  document.querySelector<HTMLButtonElement>(
    '.position-conflict-banner button[aria-label="Close"]',
  )

const pageSrcs = () =>
  [...document.querySelectorAll<HTMLImageElement>('.page-area img')]
    .map((img) => img.getAttribute('src') ?? '')
    .filter((src) => !src.includes('/thumb'))

async function mountComicReader(
  width = 1200,
  height = 800,
  handoff?: VolumeHandoff,
): Promise<HTMLElement> {
  await serveComicArtwork()
  await page.viewport(width, height)
  const host = mount(
    <MemoryRouter>
      <div style={{ position: 'fixed', inset: 0 }}>
        <GateContext value={administrator}>
          <App work={WORK} handoff={handoff} onLeave={() => {}} />
        </GateContext>
      </div>
    </MemoryRouter>,
  )
  await expect.poll(() => document.querySelector('.reader')).not.toBeNull()
  await expect.poll(() => pageSrcs().length).toBeGreaterThan(0)
  return host
}

describe('comic checked position saves', () => {
  beforeEach(() => {
    localStorage.clear()
    localStorage.setItem(
      'taiyaku.prefs.prefetch',
      JSON.stringify({ enabled: false }),
    )
    vi.clearAllMocks()
    ports.getSidecarWithEtag.mockResolvedValue({
      json: JSON.stringify({
        work: { reading: 'ltr' },
        editions: { en: {}, raw: {} },
        hub: 'raw',
        alignments: [{ from: 'raw', to: 'en', quality: { verdict: 'sound' } }],
      }),
      etag: 's1',
    })
    ports.getProgressPositions.mockResolvedValue([
      { edition: 'raw', slot: 1, updated: 't1', save: 's-raw-1' },
    ])
    ports.getProgressState
      .mockReset()
      .mockImplementation(async (work: string) => ({
        positions: await ports.getProgressPositions(work),
      }))
    ports.getNotes.mockResolvedValue({
      doc: { work: WORK, notes: [] },
      etag: 'n1',
    })
    ports.putProgress.mockResolvedValue({ kind: 'saved' })
    ports.logout.mockResolvedValue(undefined)
    ports.listKeys.mockResolvedValue([])
    ports.listSessions.mockResolvedValue([])
    ports.me.mockResolvedValue({
      user_id: 1,
      admin: true,
      can_download: true,
      can_stream: true,
    })
    ports.workDetail.mockResolvedValue(WORK_DETAIL)
    ports.oneSeries.mockResolvedValue({
      series: SERIES_DETAIL,
      works: [WORK_DETAIL],
    })
    const pairs: Record<string, number> = {}
    for (let i = 0; i < PAGES; i++) {
      pairs[`raw|en|${i}`] = i
      pairs[`en|raw|${i}`] = i
    }
    ports.wasmResolver.mockImplementation(async () =>
      fakeResolver({ raw: whole(PAGES), en: whole(PAGES) }, pairs),
    )
  })

  it('draws banner visibly clear of chrome without blocking page navigation, Continue jumps with 0 PUTs, and Close sends updated knew', async () => {
    await mountComicReader(1200, 800)

    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: [
        { edition: 'raw', slot: 4, updated: 't2', save: 's-other-5' },
      ] satisfies ServerPosition[],
    })
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(() => statusBanner()).not.toBeNull()
    expect(offerButton()?.textContent).toBe('Continue from page 5')

    const bannerBox = statusBanner()!.getBoundingClientRect()
    const readerBox = document.querySelector('.reader')!.getBoundingClientRect()
    expect(bannerBox.top).toBeGreaterThanOrEqual(readerBox.top)
    expect(bannerBox.bottom).toBeLessThan(readerBox.bottom)
    expect(hitAtCenter(offerButton()!)).toBe(offerButton())
    expect(hitAtCenter(closeButton()!)).toBe(closeButton())

    // Outer page thirds at viewport mid-height remain unobstructed for tap/click navigation.
    const midY = readerBox.top + readerBox.height / 2
    const leftThirdHit = document.elementFromPoint(readerBox.left + 80, midY)
    const rightThirdHit = document.elementFromPoint(readerBox.right - 80, midY)
    expect(statusBanner()!.contains(leftThirdHit)).toBe(false)
    expect(statusBanner()!.contains(rightThirdHit)).toBe(false)

    // Showing the top bar shifts the banner below it cleanly.
    await act(async () => userEvent.keyboard('{Tab}'))
    await expect
      .poll(() => document.querySelector('.reader-top-bar'))
      .not.toBeNull()
    const topBarBox = document
      .querySelector('.reader-top-bar')!
      .getBoundingClientRect()
    const shiftedBannerBox = statusBanner()!.getBoundingClientRect()
    expect(overlaps(shiftedBannerBox, topBarBox)).toBe(false)
    expect(shiftedBannerBox.top).toBeGreaterThanOrEqual(topBarBox.bottom)
    expect(hitAtCenter(offerButton()!)).toBe(offerButton())

    // Opening a modal dialog keeps the dialog above the banner (dialog z-index > banner z-index).
    await act(async () => userEvent.keyboard('s'))
    await expect
      .poll(() => document.querySelector('.reader-dialog'))
      .not.toBeNull()
    const dialogEl = document.querySelector('.reader-dialog')!
    expect(
      dialogEl.contains(
        document.elementFromPoint(
          shiftedBannerBox.left + shiftedBannerBox.width / 2,
          shiftedBannerBox.top + shiftedBannerBox.height / 2,
        ),
      ),
    ).toBe(true)
    await act(async () => userEvent.keyboard('{Escape}'))
    await expect.poll(() => document.querySelector('.reader-dialog')).toBeNull()

    // Clicking Continue moves to page 5 with 0 extra PUTs.
    await act(async () => offerButton()!.click())
    await expect.poll(() => statusBanner()).toBeNull()
    await expect
      .poll(() => pageSrcs())
      .toEqual([expect.stringContaining('/raw/pages/4?')])
    await new Promise((r) => setTimeout(r, 600))
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    // Second conflict: clicking Close dismisses banner and sends on-screen slot with offered id in knew.
    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: [
        { edition: 'raw', slot: 2, updated: 't3', save: 's-other-3' },
      ] satisfies ServerPosition[],
    })
    await userEvent.keyboard('{ArrowLeft}')
    await expect
      .poll(() => offerButton()?.textContent)
      .toBe('Continue from page 3')
    await act(async () => closeButton()!.click())
    await expect.poll(() => statusBanner()).toBeNull()
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(3)
    expect(ports.putProgress.mock.calls[2][1]).toMatchObject({
      edition: 'raw',
      slot: 3,
      knew: { raw: ['s-other-3'] },
    })
  })

  it('opens finished offer in another edition and jumps to last page with 0 PUTs', async () => {
    await mountComicReader(1000, 700)

    const finalAt = { sha256: 'en', nth: 0, page: 5 }
    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: [
        {
          edition: 'en',
          slot: 5,
          updated: 't2',
          save: 's-en-fin',
          end: { kind: 'comic', at: finalAt },
        },
        { edition: 'raw', slot: 1, updated: 't1', save: 's-raw-1' },
      ] satisfies ServerPosition[],
    })

    await userEvent.keyboard('{ArrowRight}')
    await expect
      .poll(() => offerButton()?.textContent)
      .toBe('Finished on another device. Go to the last page')

    await act(async () => offerButton()!.click())
    await expect.poll(() => statusBanner()).toBeNull()
    await expect
      .poll(() => pageSrcs())
      .toEqual([expect.stringContaining('/en/pages/5?')])
    await expect
      .poll(
        () =>
          document.querySelector<HTMLImageElement>(
            '.page-area img[src*="/en/pages/5?"]',
          )?.naturalWidth ?? 0,
        ARTWORK_WITHIN,
      )
      .toBeGreaterThan(0)
    await new Promise((r) => setTimeout(r, 600))
    act(() => window.dispatchEvent(new Event('pagehide')))
    expect(ports.putProgress).toHaveBeenCalledTimes(1)
  })

  it('shows cross-edition non-finish offer with edition label and switches edition with 0 extra PUTs', async () => {
    ports.getProgressPositions.mockResolvedValue([
      { edition: 'en', slot: 1, updated: 't1', save: 's-en-1' },
    ])
    await mountComicReader(1000, 700)
    await expect
      .poll(() => pageSrcs())
      .toEqual([expect.stringContaining('/en/pages/1?')])

    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: [
        { edition: 'raw', slot: 4, updated: 't2', save: 's-raw-4' },
        { edition: 'en', slot: 1, updated: 't1', save: 's-en-1' },
      ] satisfies ServerPosition[],
    })

    await userEvent.keyboard('{ArrowRight}')
    await expect
      .poll(() => offerButton()?.textContent)
      .toBe('Continue from page 5 (Raw)')

    await act(async () => offerButton()!.click())
    await expect.poll(() => statusBanner()).toBeNull()
    await expect
      .poll(() => pageSrcs())
      .toEqual([expect.stringContaining('/raw/pages/4?')])
    await new Promise((r) => setTimeout(r, 600))
    expect(ports.putProgress).toHaveBeenCalledTimes(1)
  })

  it('ignores held repeat keys while banner is open, then dismisses and saves on a fresh key', async () => {
    await mountComicReader(1000, 700)

    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: [
        { edition: 'raw', slot: 5, updated: 't2', save: 's-other-6' },
      ] satisfies ServerPosition[],
    })
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(() => statusBanner()).not.toBeNull()
    expect(pageSrcs()).toEqual([expect.stringContaining('/raw/pages/2?')])

    const repeat = new KeyboardEvent('keydown', {
      key: 'ArrowRight',
      bubbles: true,
      cancelable: true,
      repeat: true,
    })
    act(() => {
      document.body.dispatchEvent(repeat)
    })
    expect(repeat.defaultPrevented).toBe(true)
    await new Promise((r) => setTimeout(r, 550))
    expect(statusBanner()).not.toBeNull()
    expect(pageSrcs()).toEqual([expect.stringContaining('/raw/pages/2?')])
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(() => statusBanner()).toBeNull()
    await expect
      .poll(() => pageSrcs())
      .toEqual([expect.stringContaining('/raw/pages/3?')])
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(2)
    expect(ports.putProgress.mock.calls[1][1]).toMatchObject({
      edition: 'raw',
      slot: 3,
      knew: { raw: ['s-other-6'] },
    })
  })

  it('does not dismiss banner during an ongoing scroll in scroll mode, and saves visible slot on fresh scroll after settling', async () => {
    localStorage.setItem(
      'taiyaku.prefs.layout',
      JSON.stringify({ mode: 'scroll' }),
    )
    ports.getProgressPositions.mockResolvedValue([
      { edition: 'raw', slot: 3, updated: 't1', save: 's-raw-3' },
    ])
    await mountComicReader(800, 600)

    const area = document.querySelector<HTMLElement>('.page-area')!
    act(() => {
      for (const img of area.querySelectorAll('img')) img.loading = 'eager'
    })
    await expect
      .poll(
        () =>
          [...area.querySelectorAll('img')].every(
            (img) => img.naturalWidth > 0,
          ),
        ARTWORK_WITHIN,
      )
      .toBe(true)

    const pending409 = deferred<{
      kind: 'conflict'
      positions: ServerPosition[]
    }>()
    ports.putProgress.mockImplementationOnce(() => pending409.promise)

    // Turn left to slot 2 to trigger a debounced save, then scroll while the 409 settles.
    await userEvent.keyboard('{ArrowLeft}')
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(1)

    const slotGroup = (slot: number) =>
      area.querySelector<HTMLElement>(`[data-comic-scroll-slot="${slot}"]`)!
    const topForSlot = (slot: number) => slotGroup(slot).offsetTop

    await act(async () => {
      area.scrollTop = topForSlot(2)
      area.dispatchEvent(new Event('scroll'))
      pending409.resolve({
        kind: 'conflict',
        positions: [
          { edition: 'raw', slot: 0, updated: 't2', save: 's-other-1' },
        ],
      })
      await Promise.resolve()
    })
    await expect.poll(() => statusBanner()).not.toBeNull()

    // Coasting scroll before settling does not dismiss the banner or send.
    act(() => {
      area.scrollTop = topForSlot(2) + 40
      area.dispatchEvent(new Event('scroll'))
    })
    await new Promise((r) => setTimeout(r, 80))
    expect(statusBanner()).not.toBeNull()
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    // Wait past scroll settle (150ms), then perform a fresh real wheel scroll to slot 1.
    await new Promise((r) => setTimeout(r, 220))
    expect(statusBanner()).not.toBeNull()

    const targetTop = topForSlot(1)
    const box = area.getBoundingClientRect()
    await cdp().send('Input.dispatchMouseEvent', {
      type: 'mouseWheel',
      x: box.left + box.width / 2,
      y: box.top + box.height / 2,
      deltaX: 0,
      deltaY: targetTop - area.scrollTop,
    })

    await expect.poll(() => statusBanner()).toBeNull()
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(2)
    expect(ports.putProgress.mock.calls[1][1]).toMatchObject({
      edition: 'raw',
      slot: 1,
      knew: { raw: ['s-other-1'] },
    })
  })

  it('opens the asked edition at its own place in a scrolled strip, and a fresh scroll closes the offer and saves there', async () => {
    localStorage.setItem(
      'taiyaku.prefs.layout',
      JSON.stringify({ mode: 'scroll' }),
    )
    const places = [
      { edition: 'raw', slot: 4, updated: 't2', save: 's-raw-4' },
      { edition: 'en', slot: 2, updated: 't1', save: 's-en-2' },
    ] satisfies ServerPosition[]
    ports.getProgressPositions.mockResolvedValue(places)
    // The strip goes to the place once, as it is drawn, and a page not yet
    // loaded has no height then, so the pages are loaded first.
    // Served here too: `mountComicReader` serves them only as it mounts.
    await serveComicArtwork()
    const loadedPages = await Promise.all(
      whole(PAGES).map(async (_, i) => {
        const image = new Image()
        image.src = `/api/works/${WORK}/en/pages/${i}?w=1024`
        await image.decode()
        return image
      }),
    )
    await mountComicReader(800, 600, { startEdition: 'en' })
    const area = document.querySelector<HTMLElement>('.page-area')!
    expect(pageSrcs()).toEqual(
      loadedPages.map((image) => image.getAttribute('src')),
    )

    /** How far a slot's group is below the top of the strip. */
    const below = (slot: number) =>
      area
        .querySelector(`[data-comic-scroll-slot="${slot}"]`)!
        .getBoundingClientRect().top - area.getBoundingClientRect().top

    await expect.poll(() => Math.abs(below(2))).toBeLessThan(2)
    // Longer than a save waits before it is sent.
    await new Promise((r) => setTimeout(r, 600))
    expect(Math.abs(below(2))).toBeLessThan(2)
    expect(ports.putProgress).not.toHaveBeenCalled()
    expect(statusBanner()).toBeNull()

    // A turn, since a scroll by hand that stops short of the end saves nothing
    // until an offer is open.
    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: places,
    })
    await userEvent.keyboard('{ArrowRight}')
    await expect
      .poll(() => offerButton()?.textContent)
      .toBe('Continue from page 5 (Raw)')
    expect(Math.abs(below(3))).toBeLessThan(2)
    expect(ports.putProgress).toHaveBeenCalledTimes(1)
    const refused = ports.putProgress.mock.calls[0][1]
    expect(refused).toMatchObject({ edition: 'en', slot: 3 })
    expect(refused.knew).toEqual({ en: ['s-en-2'] })

    // Past the end of the turn's own scroll, so that the next is a fresh one.
    await new Promise((r) => setTimeout(r, 300))
    expect(statusBanner()).not.toBeNull()
    const box = area.getBoundingClientRect()
    await cdp().send('Input.dispatchMouseEvent', {
      type: 'mouseWheel',
      x: box.left + box.width / 2,
      y: box.top + box.height / 2,
      deltaX: 0,
      deltaY: below(1),
    })
    await expect.poll(() => statusBanner()).toBeNull()
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(2)
    const saved = ports.putProgress.mock.calls[1][1]
    expect(saved).toMatchObject({ edition: 'en', slot: 1 })
    expect(saved.knew).toEqual({ raw: ['s-raw-4'], en: ['s-en-2'] })
  })

  it('includes an unanswered save id in knew when closing via pagehide or visibilitychange', async () => {
    const unanswered = deferred<{ kind: 'saved' }>()
    ports.putProgress.mockImplementationOnce(() => unanswered.promise)
    const host1 = await mountComicReader(1000, 700)

    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(1)
    const firstId = ports.putProgress.mock.calls[0][1].save

    await userEvent.keyboard('{ArrowRight}')
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(2)
    expect(ports.putProgress.mock.calls[1][1].knew?.raw).toContain('s-raw-1')
    expect(ports.putProgress.mock.calls[1][1].knew?.raw).toContain(firstId)
    unmount(host1)

    vi.clearAllMocks()
    ports.getSidecarWithEtag.mockResolvedValue({
      json: JSON.stringify({
        work: { reading: 'ltr' },
        editions: { en: {}, raw: {} },
        hub: 'raw',
        alignments: [{ from: 'raw', to: 'en', quality: { verdict: 'sound' } }],
      }),
      etag: 's1',
    })
    ports.getProgressPositions.mockResolvedValue([
      { edition: 'raw', slot: 1, updated: 't1', save: 's-raw-1' },
    ])
    ports.getNotes.mockResolvedValue({
      doc: { work: WORK, notes: [] },
      etag: 'n1',
    })
    ports.putProgress.mockResolvedValue({ kind: 'saved' })
    const unansweredHidden = deferred<{ kind: 'saved' }>()
    ports.putProgress.mockImplementationOnce(() => unansweredHidden.promise)

    await mountComicReader(1000, 700)
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(1)
    const hiddenFirstId = ports.putProgress.mock.calls[0][1].save

    await userEvent.keyboard('{ArrowRight}')
    const visSpy = vi
      .spyOn(document, 'visibilityState', 'get')
      .mockReturnValue('hidden')
    try {
      act(() => {
        document.dispatchEvent(new Event('visibilitychange'))
      })
    } finally {
      visSpy.mockRestore()
    }
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(2)
    expect(ports.putProgress.mock.calls[1][1].knew?.raw).toContain('s-raw-1')
    expect(ports.putProgress.mock.calls[1][1].knew?.raw).toContain(
      hiddenFirstId,
    )
  })

  it('keeps banner open on mode switch to scroll and edition swap in scroll mode, and restores focus to page-area on banner activation', async () => {
    localStorage.setItem(
      'taiyaku.prefs.layout',
      JSON.stringify({ mode: 'single' }),
    )
    ports.getProgressPositions.mockResolvedValue([
      { edition: 'raw', slot: 3, updated: 't1', save: 's-raw-3' },
    ])
    const host = await mountComicReader(900, 650)

    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: [
        { edition: 'raw', slot: 0, updated: 't2', save: 's-other-1' },
      ] satisfies ServerPosition[],
    })
    await userEvent.keyboard('{ArrowLeft}')
    await expect.poll(() => statusBanner()).not.toBeNull()
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    // Switch to scroll mode via Chrome while banner is open -> programmatic scrollIntoView must not dismiss or save.
    await userEvent.keyboard('{Tab}')
    const scrollBtn = [...host.querySelectorAll('button')].find(
      (b) => b.textContent === 'Scroll through the pages',
    )!
    expect(scrollBtn).toBeTruthy()
    await act(async () => scrollBtn.click())
    await new Promise((r) => setTimeout(r, 500))
    expect(statusBanner()).not.toBeNull()
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    // Swap editions via Space and 1 in scroll mode -> programmatic scrollIntoView must not dismiss or save shown edition.
    await userEvent.keyboard(' ')
    await new Promise((r) => setTimeout(r, 500))
    expect(statusBanner()).not.toBeNull()
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    await userEvent.keyboard('1')
    await new Promise((r) => setTimeout(r, 500))
    expect(statusBanner()).not.toBeNull()
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    // Keyboard activation of Close restores focus to .page-area instead of dropping to <body>.
    const closeBtn = closeButton()!
    act(() => closeBtn.focus())
    expect(document.activeElement).toBe(closeBtn)
    await userEvent.keyboard('{Enter}')
    await expect.poll(() => statusBanner()).toBeNull()
    expect(document.activeElement).toBe(document.querySelector('.page-area'))
    expect(document.activeElement).not.toBe(document.body)

    // Subsequent conflict + keyboard activation of Continue also restores focus to .page-area.
    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: [
        { edition: 'raw', slot: 5, updated: 't3', save: 's-other-6' },
      ] satisfies ServerPosition[],
    })
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(() => statusBanner()).not.toBeNull()
    const offerBtn = offerButton()!
    act(() => offerBtn.focus())
    await userEvent.keyboard('{Enter}')
    await expect.poll(() => statusBanner()).toBeNull()
    expect(document.activeElement).toBe(document.querySelector('.page-area'))
    expect(document.activeElement).not.toBe(document.body)
  })

  it('recognizes finalGroup via data-comic-scroll-final when a docked panel hides comicEndView and scrolls finalGroup on Continue', async () => {
    localStorage.setItem(
      'taiyaku.prefs.layout',
      JSON.stringify({ mode: 'scroll' }),
    )
    ports.getProgressPositions.mockResolvedValue([
      { edition: 'raw', slot: 3, updated: 't1', save: 's-raw-3' },
    ])
    const host = await mountComicReader(800, 600)
    const area = host.querySelector<HTMLElement>('.page-area')!
    act(() => {
      for (const img of area.querySelectorAll('img')) img.loading = 'eager'
    })
    await expect
      .poll(
        () =>
          [...area.querySelectorAll('img')].every(
            (img) => img.naturalWidth > 0,
          ),
        ARTWORK_WITHIN,
      )
      .toBe(true)

    const finalEl = area.querySelector<HTMLElement>('[data-comic-scroll-final]')
    expect(finalEl).not.toBeNull()
    expect(finalEl?.hasAttribute('data-comic-scroll-slot')).toBe(false)

    // Open docked Notes review panel (`a`) so comicEndView is undefined and [data-comic-end-cell] is absent.
    await userEvent.keyboard('a')
    await expect
      .poll(() => area.querySelector('[data-comic-end-cell]'))
      .toBeNull()

    // Trigger save on slot 4, then scroll onto finalGroup while review panel hides [data-comic-end-cell].
    const pendingPanel = deferred<{
      kind: 'conflict'
      positions: ServerPosition[]
    }>()
    ports.putProgress.mockImplementationOnce(() => pendingPanel.promise)
    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(1)
    area.scrollTop = finalEl!.offsetTop
    await expect
      .poll(() => finalEl!.getBoundingClientRect().top)
      .toBeLessThan(area.getBoundingClientRect().bottom)
    await act(async () => {
      pendingPanel.resolve({
        kind: 'conflict',
        positions: [
          { edition: 'raw', slot: 5, updated: 't2', save: 's-final-panel' },
        ],
      })
      await Promise.resolve()
    })
    await new Promise((r) => setTimeout(r, 100))
    expect(statusBanner()).toBeNull()

    // While on slot 4, step to 5, then back to 4 so a save fires for 4, return to 5,
    // scroll back to top (0) while review panel still hides [data-comic-end-cell],
    // wait for scroll to settle, then resolve 409 finished offer for slot 5 ->
    // clicking Continue must scroll [data-comic-scroll-final] into view.
    await userEvent.keyboard('{ArrowRight}')
    const pendingFin = deferred<{
      kind: 'conflict'
      positions: ServerPosition[]
    }>()
    ports.putProgress.mockImplementationOnce(() => pendingFin.promise)
    await userEvent.keyboard('{ArrowLeft}')
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(2)
    await userEvent.keyboard('{ArrowRight}')
    await new Promise((r) => setTimeout(r, 50))
    const scrolledToTop = new Promise<void>((resolve) =>
      area.addEventListener('scroll', () => resolve(), { once: true }),
    )
    area.scrollTop = 0
    await scrolledToTop
    await new Promise((r) => setTimeout(r, 220))
    await expect
      .poll(() => finalEl!.getBoundingClientRect().top)
      .toBeGreaterThanOrEqual(area.getBoundingClientRect().bottom)
    await act(async () => {
      pendingFin.resolve({
        kind: 'conflict',
        positions: [
          {
            edition: 'raw',
            slot: 5,
            updated: 't3',
            save: 's-final-5',
            end: {
              kind: 'comic',
              at: { sha256: 'raw', nth: 0, page: 5 },
            },
          },
        ],
      })
      await Promise.resolve()
    })
    await expect
      .poll(() => offerButton()?.textContent)
      .toBe('Finished on another device. Go to the last page')
    await act(async () => offerButton()!.click())
    await expect.poll(() => statusBanner()).toBeNull()
    await expect
      .poll(() => finalEl!.getBoundingClientRect().top)
      .toBeLessThan(area.getBoundingClientRect().bottom)
  })

  it('resends a live turn with knew_clear after a 409 from another device marking unread', async () => {
    await mountComicReader(1200, 800)

    ports.putProgress
      .mockResolvedValueOnce({
        kind: 'conflict',
        positions: [],
        cleared: 'c1',
      })
      .mockResolvedValueOnce({ kind: 'saved' })

    await userEvent.keyboard('{ArrowRight}')
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(2)

    expect(ports.putProgress.mock.calls[0][1]).toMatchObject({
      knew: { raw: ['s-raw-1'] },
      knew_clear: null,
    })
    expect(ports.putProgress.mock.calls[1][1]).toMatchObject({
      knew: {},
      knew_clear: 'c1',
    })
    expect(statusBanner()).toBeNull()
  })
})

describe('book checked position saves', () => {
  const BOOK_WORK = 'book-vol-01'
  const EN_BLOCK =
    'I gave a pretty blue cap to Alice, and our sisters were sharing pastries. '.repeat(
      12,
    )
  const JA_BLOCK =
    '吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。何でも薄暗いじめじめした所でニャーニャー泣いていた事だけは記憶している。'.repeat(
      5,
    )
  const TEST_BOOK = {
    title: 'Checked Book',
    hub: 'en',
    editions: {
      en: {
        label: 'English',
        language: 'en',
        progress_revision: 'book-rev-en',
        blocks: Array.from({ length: 8 }, () => ({
          text: EN_BLOCK,
          heading: false,
          sentences: [[0, EN_BLOCK.length]],
        })),
      },
      ja: {
        label: 'Japanese',
        language: 'ja',
        progress_revision: 'book-rev-ja',
        blocks: Array.from({ length: 16 }, (_, i) => ({
          text: i === 15 ? JA_BLOCK.repeat(6) : JA_BLOCK,
          heading: false,
          sentences: [[0, i === 15 ? JA_BLOCK.length * 6 : JA_BLOCK.length]],
        })),
      },
    },
    alignments: [
      {
        to: 'ja',
        links: Array.from({ length: 8 }, (_, i) => [
          i,
          i + 1,
          i * 2,
          (i + 1) * 2,
        ]),
        sentences: Array.from({ length: 8 }, (_, i) => [
          i,
          i + 1,
          i * 2,
          (i + 1) * 2,
        ]),
        pins: [],
      },
    ],
  }

  async function mountBookReader(
    width = 1000,
    height = 700,
  ): Promise<HTMLElement> {
    await page.viewport(width, height)
    const host = mount(
      <MemoryRouter>
        <div style={{ position: 'fixed', inset: 0 }}>
          <GateContext value={administrator}>
            <BookReader work={BOOK_WORK} onLeave={() => {}} />
          </GateContext>
        </div>
      </MemoryRouter>,
    )
    await expect.poll(() => host.querySelector('.book-text')).not.toBeNull()
    await expect
      .poll(() => host.querySelector('[data-block="0"]'))
      .not.toBeNull()
    await act(() => document.fonts.ready)
    return host
  }

  beforeEach(() => {
    localStorage.clear()
    clearBookPreload()
    vi.clearAllMocks()
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL) => {
        const url = typeof input === 'string' ? input : input.toString()
        if (url === `/api/works/${BOOK_WORK}/book`) {
          return Response.json(TEST_BOOK)
        }
        return new Response(null, { status: 404 })
      }),
    )
    ports.getProgressPositions.mockResolvedValue([
      { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
    ])
    ports.getNotes.mockResolvedValue({
      doc: { work: BOOK_WORK, notes: [] },
      etag: 'n1',
    })
    ports.putProgress.mockResolvedValue({ kind: 'saved' })
    ports.me.mockResolvedValue({
      user_id: 1,
      admin: true,
      can_download: true,
      can_stream: true,
    })
    ports.oneSeries.mockResolvedValue({
      series: SERIES_DETAIL,
      works: [WORK_DETAIL],
    })
    ports.workDetail.mockResolvedValue({
      ...WORK_DETAIL,
      slug: BOOK_WORK,
      title: 'Checked Book',
      pages: 0,
      opens: 'en',
      editions: [
        {
          key: 'en',
          label: 'English',
          members: 1,
          pages: 8,
          missing: 0,
          book: true,
          cover: null,
        },
        {
          key: 'ja',
          label: 'Japanese',
          members: 1,
          pages: 16,
          missing: 0,
          book: true,
          cover: null,
        },
      ],
    })
  })

  afterEach(() => {
    clearBookPreload()
    vi.unstubAllGlobals()
  })

  it('draws book conflict banner clear of chrome, jumps on Continue from N% with 0 PUTs, and sends updated knew on Close', async () => {
    localStorage.setItem(
      'taiyaku.prefs.book-layout',
      JSON.stringify({ mode: 'scroll', paged: true }),
    )
    await mountBookReader(1000, 700)

    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: [
        { edition: 'en', slot: 6, updated: 't2', save: 's-other-75' },
      ] satisfies ServerPosition[],
    })

    await userEvent.keyboard('{PageDown}')
    await expect.poll(() => statusBanner(), { timeout: 3000 }).not.toBeNull()
    expect(offerButton()?.textContent).toBe('Continue from 75%')

    const bannerBox = statusBanner()!.getBoundingClientRect()
    const readerBox = document
      .querySelector('.book-reader')!
      .getBoundingClientRect()
    expect(bannerBox.top).toBeGreaterThanOrEqual(readerBox.top)
    expect(bannerBox.bottom).toBeLessThan(readerBox.bottom)
    expect(hitAtCenter(offerButton()!)).toBe(offerButton())
    expect(hitAtCenter(closeButton()!)).toBe(closeButton())

    // Opening the bars shifts the banner below .reader-top-bar.
    await act(async () => userEvent.keyboard('{Tab}'))
    await expect
      .poll(() => document.querySelector('.reader-top-bar'))
      .not.toBeNull()
    const topBarBox = document
      .querySelector('.reader-top-bar')!
      .getBoundingClientRect()
    const shiftedBannerBox = statusBanner()!.getBoundingClientRect()
    expect(overlaps(shiftedBannerBox, topBarBox)).toBe(false)
    expect(shiftedBannerBox.top).toBeGreaterThanOrEqual(topBarBox.bottom)

    // Opening Account dialog (A) keeps modal dialog over the banner (dialog z-index > banner z-index).
    await act(async () => userEvent.keyboard('A'))
    await expect
      .poll(() => document.querySelector('.reader-dialog'))
      .not.toBeNull()
    const dialogEl = document.querySelector('.reader-dialog')!
    expect(
      dialogEl.contains(
        document.elementFromPoint(
          shiftedBannerBox.left + shiftedBannerBox.width / 2,
          shiftedBannerBox.top + shiftedBannerBox.height / 2,
        ),
      ),
    ).toBe(true)
    await act(async () => userEvent.keyboard('{Escape}'))
    await expect.poll(() => document.querySelector('.reader-dialog')).toBeNull()

    // Clicking Continue jumps to block 6 with 0 extra PUTs.
    await act(async () => offerButton()!.click())
    await expect.poll(() => statusBanner()).toBeNull()
    const textEl = document.querySelector<HTMLElement>('.book-text')!
    await expect
      .poll(() => {
        const block6 = textEl.querySelector<HTMLElement>('[data-block="6"]')!
        const r = block6.getBoundingClientRect()
        const view = textEl.getBoundingClientRect()
        return r.left < view.right && r.right > view.left
      })
      .toBe(true)
    await new Promise((r) => setTimeout(r, 1200))
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    // Second conflict: clicking Close dismisses banner and sends on-screen slot with offered id in knew.
    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: [
        { edition: 'en', slot: 1, updated: 't3', save: 's-other-13' },
      ] satisfies ServerPosition[],
    })
    await userEvent.keyboard('{PageUp}')
    await expect
      .poll(() => offerButton()?.textContent, { timeout: 3000 })
      .toBe('Continue from 13%')
    await act(async () => closeButton()!.click())
    await expect.poll(() => statusBanner()).toBeNull()
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(3)
    expect(ports.putProgress.mock.calls[2][1]).toMatchObject({
      edition: 'en',
      knew: { en: ['s-other-13'] },
    })
  })

  it('opens finished offer in another book edition at its last page with 0 PUTs', async () => {
    localStorage.setItem(
      'taiyaku.prefs.book-layout',
      JSON.stringify({ mode: 'scroll', paged: true }),
    )
    await mountBookReader(1000, 700)

    ports.putProgress.mockResolvedValueOnce({
      kind: 'conflict',
      positions: [
        {
          edition: 'ja',
          slot: 15,
          updated: 't2',
          save: 's-ja-fin',
          end: { kind: 'epub', revision: 'book-rev-ja' },
        },
        { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
      ] satisfies ServerPosition[],
    })

    await userEvent.keyboard('{PageDown}')
    await expect
      .poll(() => offerButton()?.textContent, { timeout: 3000 })
      .toBe('Finished on another device. Go to the last page')

    await act(async () => offerButton()!.click())
    await expect.poll(() => statusBanner()).toBeNull()
    const textEl = document.querySelector<HTMLElement>('.book-text')!
    await expect.poll(() => textEl.dataset.edition).toBe('ja')
    await expect
      .poll(() => {
        const last = textEl.querySelector<HTMLElement>(
          '[data-block="15"] [data-text]',
        )
        const node = last ? wordNodes(last).at(-1) : undefined
        if (!node || node.length === 0) return false
        const range = document.createRange()
        range.setStart(node, node.length - 1)
        range.setEnd(node, node.length)
        const r = range.getBoundingClientRect()
        const view = textEl.getBoundingClientRect()
        return (
          r.width > 0 &&
          r.left >= view.left - 1 &&
          r.right <= view.right + 1 &&
          r.top >= view.top - 1 &&
          r.bottom <= view.bottom + 1
        )
      })
      .toBe(true)

    await new Promise((r) => setTimeout(r, 1200))
    act(() => window.dispatchEvent(new Event('pagehide')))
    expect(ports.putProgress).toHaveBeenCalledTimes(1)
  })

  it('does not dismiss banner during an ongoing scroll or slide, and saves on a fresh scroll or turn after settling', async () => {
    // 1. Scroll mode: ongoing scroll vs fresh wheel scroll after settling.
    const scrollMotion = cdp()
    await scrollMotion.send('Emulation.setEmulatedMedia', {
      features: [{ name: 'prefers-reduced-motion', value: 'no-preference' }],
    })
    onTestFinished(async () => {
      await scrollMotion.send('Emulation.setEmulatedMedia', { features: [] })
    })
    localStorage.setItem(
      'taiyaku.prefs.book-layout',
      JSON.stringify({ mode: 'scroll', paged: false }),
    )
    const host1 = await mountBookReader(800, 600)
    const text1 = host1.querySelector<HTMLElement>('.book-text')!
    const pendingScroll409 = deferred<{
      kind: 'conflict'
      positions: ServerPosition[]
    }>()
    ports.putProgress.mockImplementationOnce(() => pendingScroll409.promise)

    const block2Top =
      text1.querySelector<HTMLElement>('[data-block="2"]')!.offsetTop
    await act(async () => {
      text1.scrollTop = block2Top
      text1.dispatchEvent(new Event('scroll'))
    })
    await expect
      .poll(() => ports.putProgress.mock.calls.length, { timeout: 3000 })
      .toBe(1)

    const block4Top =
      text1.querySelector<HTMLElement>('[data-block="4"]')!.offsetTop
    const firstScrollTick = deferred<void>()
    const scrollEnded = deferred<void>()
    text1.addEventListener('scroll', () => firstScrollTick.resolve(), {
      once: true,
    })
    text1.addEventListener('scrollend', () => scrollEnded.resolve(), {
      once: true,
    })
    await act(async () => {
      text1.scrollTo({ top: block4Top, behavior: 'smooth' })
      await firstScrollTick.promise
      pendingScroll409.resolve({
        kind: 'conflict',
        positions: [
          { edition: 'en', slot: 7, updated: 't2', save: 's-other-scroll' },
        ],
      })
      await Promise.resolve()
      await Promise.resolve()
    })
    await expect.poll(() => statusBanner()).not.toBeNull()

    // Coasting frames of the ongoing smooth scroll do not dismiss banner or send.
    await scrollEnded.promise
    await new Promise((r) => setTimeout(r, 200))
    expect(statusBanner()).not.toBeNull()
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    // Fresh wheel scroll after settling dismisses banner and saves visible slot.
    const box = text1.getBoundingClientRect()
    await cdp().send('Input.dispatchMouseEvent', {
      type: 'mouseWheel',
      x: box.left + box.width / 2,
      y: box.top + box.height / 2,
      deltaX: 0,
      deltaY: block2Top - text1.scrollTop,
    })
    await expect.poll(() => statusBanner()).toBeNull()
    await expect
      .poll(() => ports.putProgress.mock.calls.length, { timeout: 3000 })
      .toBe(2)
    expect(ports.putProgress.mock.calls[1][1]).toMatchObject({
      edition: 'en',
      knew: { en: ['s-other-scroll'] },
    })
    unmount(host1)

    // 2. Vertical slide mode: slide already under way does not dismiss banner on landing; fresh turn after settling dismisses and saves.
    clearBookPreload()
    vi.clearAllMocks()
    const session = cdp()
    await session.send('Emulation.setEmulatedMedia', {
      features: [{ name: 'prefers-reduced-motion', value: 'no-preference' }],
    })
    onTestFinished(async () => {
      await session.send('Emulation.setEmulatedMedia', { features: [] })
    })
    localStorage.setItem(
      'taiyaku.prefs.book-layout',
      JSON.stringify({ mode: 'scroll', paged: true, pageTransition: 'slide' }),
    )
    localStorage.setItem(
      'taiyaku.prefs.book-text',
      JSON.stringify({ writingDirection: 'vertical' }),
    )
    ports.getProgressPositions.mockResolvedValue([
      { edition: 'ja', slot: 0, updated: 't1', save: 's-ja-0' },
    ])
    ports.putProgress.mockResolvedValue({ kind: 'saved' })

    await mountBookReader(800, 600)
    const pendingSlide409 = deferred<{
      kind: 'conflict'
      positions: ServerPosition[]
    }>()
    ports.putProgress.mockImplementationOnce(() => pendingSlide409.promise)

    // First turn starts a save that will remain in flight until a second slide is under way.
    await userEvent.keyboard('{PageDown}')
    await expect
      .poll(() => ports.putProgress.mock.calls.length, { timeout: 3000 })
      .toBe(1)
    await new Promise((r) => setTimeout(r, 400))

    // Start second slide turn and immediately resolve the earlier 409 while the slide is in flight.
    await act(async () => {
      window.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'PageDown',
          cancelable: true,
          bubbles: true,
        }),
      )
      pendingSlide409.resolve({
        kind: 'conflict',
        positions: [
          { edition: 'ja', slot: 14, updated: 't2', save: 's-other-slide' },
        ],
      })
      await Promise.resolve()
    })
    await expect.poll(() => statusBanner()).not.toBeNull()

    // Let the ongoing slide land and settle; banner remains open and no extra PUT fires.
    await new Promise((r) => setTimeout(r, 700))
    expect(statusBanner()).not.toBeNull()
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    // Fresh turn after settling dismisses banner and saves new position with updated knew.
    await userEvent.keyboard('{PageDown}')
    await expect.poll(() => statusBanner()).toBeNull()
    await expect
      .poll(() => ports.putProgress.mock.calls.length, { timeout: 3000 })
      .toBe(2)
    expect(ports.putProgress.mock.calls[1][1]).toMatchObject({
      edition: 'ja',
      knew: { ja: ['s-other-slide'] },
    })
  })

  it('includes an unanswered save id in knew on pagehide and visibilitychange closing flush', async () => {
    localStorage.setItem(
      'taiyaku.prefs.book-layout',
      JSON.stringify({ mode: 'scroll', paged: true }),
    )
    const unanswered = deferred<{ kind: 'saved' }>()
    ports.putProgress.mockImplementationOnce(() => unanswered.promise)
    const host1 = await mountBookReader(1000, 700)

    await userEvent.keyboard('{PageDown}')
    await expect
      .poll(() => ports.putProgress.mock.calls.length, { timeout: 3000 })
      .toBe(1)
    const firstId = ports.putProgress.mock.calls[0][1].save

    await userEvent.keyboard('{PageDown}')
    act(() => {
      window.dispatchEvent(new Event('pagehide'))
    })
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(2)
    expect(ports.putProgress.mock.calls[1][1].knew?.en).toContain('s-en-0')
    expect(ports.putProgress.mock.calls[1][1].knew?.en).toContain(firstId)
    unmount(host1)

    clearBookPreload()
    vi.clearAllMocks()
    ports.getProgressPositions.mockResolvedValue([
      { edition: 'en', slot: 0, updated: 't1', save: 's-en-0' },
    ])
    const unansweredHidden = deferred<{ kind: 'saved' }>()
    ports.putProgress.mockResolvedValue({ kind: 'saved' })
    ports.putProgress.mockImplementationOnce(() => unansweredHidden.promise)

    await mountBookReader(1000, 700)
    await userEvent.keyboard('{PageDown}')
    await expect
      .poll(() => ports.putProgress.mock.calls.length, { timeout: 3000 })
      .toBe(1)
    const hiddenFirstId = ports.putProgress.mock.calls[0][1].save

    await userEvent.keyboard('{PageDown}')
    const visSpy = vi
      .spyOn(document, 'visibilityState', 'get')
      .mockReturnValue('hidden')
    try {
      act(() => {
        document.dispatchEvent(new Event('visibilitychange'))
      })
    } finally {
      visSpy.mockRestore()
    }
    await expect.poll(() => ports.putProgress.mock.calls.length).toBe(2)
    expect(ports.putProgress.mock.calls[1][1].knew?.en).toContain('s-en-0')
    expect(ports.putProgress.mock.calls[1][1].knew?.en).toContain(hiddenFirstId)
  })

  it('protects ongoing horizontal slide across >150ms gap and restores focus to .book-text on banner activation', async () => {
    const motion = cdp()
    await motion.send('Emulation.setEmulatedMedia', {
      features: [{ name: 'prefers-reduced-motion', value: 'no-preference' }],
    })
    onTestFinished(async () => {
      await motion.send('Emulation.setEmulatedMedia', { features: [] })
    })
    localStorage.setItem(
      'taiyaku.prefs.book-layout',
      JSON.stringify({ mode: 'scroll', paged: true, pageTransition: 'slide' }),
    )
    const host = await mountBookReader(800, 600)
    const text = host.querySelector<HTMLElement>('.book-text')!

    const pendingSlide409 = deferred<{
      kind: 'conflict'
      positions: ServerPosition[]
    }>()
    ports.putProgress.mockImplementationOnce(() => pendingSlide409.promise)

    await userEvent.keyboard('{PageDown}')
    await expect
      .poll(() => ports.putProgress.mock.calls.length, { timeout: 3000 })
      .toBe(1)
    await new Promise((r) => setTimeout(r, 400))

    // Start horizontal smooth slide and resolve 409 while the slide is in flight.
    await act(async () => {
      window.dispatchEvent(
        new KeyboardEvent('keydown', {
          key: 'PageDown',
          cancelable: true,
          bubbles: true,
        }),
      )
      pendingSlide409.resolve({
        kind: 'conflict',
        positions: [
          { edition: 'en', slot: 7, updated: 't2', save: 's-other-hslide' },
        ],
      })
      await Promise.resolve()
    })
    await expect.poll(() => statusBanner()).not.toBeNull()

    // Let ongoing horizontal slide land and settle; banner remains open and no extra PUT fires.
    await new Promise((r) => setTimeout(r, 700))
    expect(statusBanner()).not.toBeNull()
    expect(ports.putProgress).toHaveBeenCalledTimes(1)

    // Activate Close with keyboard Enter while focused -> focus restores to .book-text (not <body>).
    const closeBtn = closeButton()!
    act(() => closeBtn.focus())
    expect(document.activeElement).toBe(closeBtn)
    await userEvent.keyboard('{Enter}')
    await expect.poll(() => statusBanner()).toBeNull()
    expect(document.activeElement).toBe(text)
    expect(document.activeElement).not.toBe(document.body)
    await expect
      .poll(() => ports.putProgress.mock.calls.length, { timeout: 3000 })
      .toBe(2)
    expect(ports.putProgress.mock.calls[1][1]).toMatchObject({
      edition: 'en',
      knew: { en: ['s-other-hslide'] },
    })

    // Fresh PageDown still works right after focus restoration.
    await userEvent.keyboard('{PageDown}')
    await expect
      .poll(() => ports.putProgress.mock.calls.length, { timeout: 3000 })
      .toBe(3)
  })
})
