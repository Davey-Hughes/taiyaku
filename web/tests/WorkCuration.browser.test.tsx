import { act, type ReactNode } from 'react'
import { BrowserRouter, Link, MemoryRouter, Route, Routes } from 'react-router'
import { afterEach, describe, expect, it, onTestFinished, vi } from 'vitest'
import { page, userEvent } from 'vitest/browser'
import '../src/index.css'
import type { Me } from '../src/api'
import { forgetBack, useBackTracker } from '../src/back'
import { GateContext } from '../src/gate'
import { WorkCuration } from '../src/WorkCuration.tsx'
import type {
  ChapterLine,
  EditionCuration,
  VolumeCopyCard,
  WorkCuration as WorkCurationData,
} from '../src/workCuration'
import { deferred, land, settleUntil } from './support/async'
import { holdOf } from './support/held'
import { pastTheEdgeOf } from './support/lines'
import { mount, unmount } from './support/mount'
import { pointerRulesAs } from './support/pointer'

vi.mock('../src/copies', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/copies')>()),
  copyThumb: () =>
    'data:image/svg+xml,%3Csvg xmlns="http://www.w3.org/2000/svg" width="300" height="450"%3E%3Crect width="300" height="450" fill="%23888"/%3E%3C/svg%3E',
  copyPage: (_sha: string, pageNum: number, width?: number) =>
    `data:image/svg+xml,%3Csvg xmlns="http://www.w3.org/2000/svg" width="${width ?? 800}" height="1200"%3E%3Crect width="${width ?? 800}" height="1200" fill="%23666"/%3E%3Ctext x="10" y="30"%3E${pageNum}%3C/text%3E%3C/svg%3E`,
}))

const ADMIN: Me = {
  user_id: 1,
  admin: true,
  can_download: true,
  can_stream: true,
  can_stamp: false,
}

const SHA_A = 'a1'.repeat(32)
const SHA_B = 'b2'.repeat(32)
const SHA_C = 'c3'.repeat(32)
const SHA_D = 'd4'.repeat(32)

const LONG_SPARE_PATH = `/m/Kagami v01b ${'Complete_Digital_Deluxe_Collector_Edition_'.repeat(6)}v01b.cbz`

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json' },
  })

const makeCopy = (
  over: Partial<VolumeCopyCard> & Pick<VolumeCopyCard, 'sha256' | 'path'>,
): VolumeCopyCard => ({
  pages: 180,
  height: 1600,
  shown: false,
  shown_by: null,
  chapter: false,
  how: 'name',
  pair: null,
  placed: null,
  picked: false,
  can_pick: true,
  chapter_label: null,
  placement: null,
  can_split: false,
  split_pair_id: null,
  can_undo_hand: false,
  hand_sha256: null,
  ...over,
})

const makeChapter = (
  over: Partial<ChapterLine> &
    Pick<ChapterLine, 'sha256' | 'path' | 'chapter_label'>,
): ChapterLine => ({
  pages: 20,
  start_page: 0,
  height: 1400,
  picked: false,
  shown_by: null,
  placement: null,
  can_split: false,
  split_pair_id: null,
  can_undo_hand: false,
  hand_sha256: null,
  spares: [],
  ...over,
})

const baseCuration = (
  over: Partial<WorkCurationData> = {},
): WorkCurationData => ({
  slug: 'kagami-v01',
  title: 'Kagami no Kuni no Harisugawa v01',
  volume: 1,
  volume_end: null,
  chapter_entry: false,
  between_volume: null,
  between_side: null,
  between_order: null,
  between_extra: false,
  between_end: null,
  series: { id: 7, title: 'Kagami no Kuni no Harisugawa' },
  editions: [],
  kept_apart: [],
  target_volumes: [],
  ...over,
})

const real = (input: () => Promise<unknown>) =>
  act(async () => {
    await input()
  })

const rect = (el: Element | null) => {
  if (el === null) throw new Error('missing element')
  return el.getBoundingClientRect()
}

function need<T extends Element = HTMLElement>(
  host: ParentNode,
  selector: string,
): T {
  const el = host.querySelector<T>(selector)
  if (el === null) throw new Error(`Missing element ${selector}`)
  return el
}

async function mountWorkPage({
  width = 1280,
  height = 800,
  path = '/works/kagami-v01',
  sidebarExtra,
}: {
  width?: number
  height?: number
  path?: string
  sidebarExtra?: ReactNode
} = {}) {
  const was = [window.innerWidth, window.innerHeight] as const
  onTestFinished(() => page.viewport(...was))
  await page.viewport(width, height)

  let host!: HTMLElement
  await act(async () => {
    host = mount(
      <GateContext.Provider value={{ who: ADMIN, signOut: () => {} }}>
        <div className="library">
          <div className="sidebar-column">{sidebarExtra}</div>
          <main>
            <MemoryRouter initialEntries={[path]}>
              <Routes>
                <Route path="/works/:slug" element={<WorkCuration />} />
                <Route
                  path="/series/:id"
                  element={<div data-testid="series-route" />}
                />
                <Route path="/" element={<div data-testid="library-route" />} />
              </Routes>
            </MemoryRouter>
          </main>
        </div>
      </GateContext.Provider>,
    )
  })
  await settleUntil(
    'work curation loaded',
    () => host.querySelector('.work-curation-head') !== null,
    2000,
  )
  await document.fonts.ready
  return host
}

afterEach(() => {
  vi.unstubAllGlobals()
  vi.restoreAllMocks()
  forgetBack()
})

describe('WorkCuration volume content matches, chapters, and Split/Undo with a real mouse', () => {
  const REFUSED =
    'a scan or another library job is running; split again once it has finished'

  function serveMatches(
    answer: () => Promise<Response>,
    {
      lands = true,
      held,
      together = false,
    }: { lands?: boolean; held?: Promise<void>; together?: boolean } = {},
  ) {
    let split = false
    let undone = false
    let reads = 0
    const sent: { method?: string; url: string; body?: unknown }[] = []

    const buildPayload = (): WorkCurationData =>
      baseCuration({
        editions: [
          {
            key: 'raw',
            label: 'Raw',
            is_chapter_edition: false,
            matched: null,
            set: null,
            automatic: SHA_A,
            copies: [
              makeCopy({ sha256: SHA_A, path: '/m/raw-v01.cbz', shown: true }),
            ],
          },
          {
            key: 'en',
            label: 'English',
            is_chapter_edition: false,
            matched: { id: 5, score: 0.93, accepted: false },
            set: null,
            automatic: SHA_B,
            copies: [
              makeCopy({ sha256: SHA_B, path: '/m/en-v01.cbz', shown: true }),
            ],
          },
          ...(split
            ? []
            : [
                {
                  key: 'en-fan',
                  label: 'English (fan)',
                  is_chapter_edition: false,
                  matched: { id: 7, score: 0.88, accepted: false },
                  set: null,
                  automatic: SHA_C,
                  copies: [
                    makeCopy({
                      sha256: SHA_C,
                      path: '/m/en-fan-v01.cbz',
                      shown: true,
                    }),
                  ],
                },
              ]),
          ...(undone && lands
            ? [
                {
                  key: 'fr',
                  label: 'French',
                  is_chapter_edition: false,
                  matched: {
                    id: together ? 10 : 9,
                    score: 0.91,
                    accepted: false,
                  },
                  set: null,
                  automatic: SHA_D,
                  copies: [
                    makeCopy({
                      sha256: SHA_D,
                      path: '/m/fr-v01.cbz',
                      shown: true,
                    }),
                  ],
                },
              ]
            : []),
        ],
        kept_apart: [
          ...(undone
            ? []
            : [
                {
                  kind: 'volume' as const,
                  id: 9,
                  split: 9,
                  series: 'Kagami no Kuni no Harisugawa',
                  volume: 5,
                  volume_end: null,
                  slug: 'kagami-v05',
                },
                ...(together
                  ? [
                      {
                        kind: 'volume' as const,
                        id: 10,
                        split: 9,
                        series: 'Kagami no Kuni no Harisugawa (fan)',
                        volume: 5,
                        volume_end: null,
                        slug: 'kagami-fan-v05',
                      },
                    ]
                  : []),
              ]),
          ...(split && lands
            ? [
                {
                  kind: 'volume' as const,
                  id: 7,
                  split: 7,
                  series: 'Kagami no Kuni no Harisugawa (fan)',
                  volume: 1,
                  volume_end: null,
                  slug: 'kagami-fan-v01',
                },
              ]
            : []),
        ],
      })

    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === '/api/library/works/kagami-v01/curation') {
          reads += 1
          if (reads > 1 && held !== undefined) await held
          return json(buildPayload())
        }
        if (/^\/api\/library\/matches\/\d+\/split$/.test(url)) {
          sent.push({
            method: init?.method,
            url,
            ...(init?.body ? { body: JSON.parse(String(init.body)) } : {}),
          })
          const res = await answer()
          if (res.ok && init?.method === 'POST') split = true
          if (res.ok && init?.method === 'DELETE') undone = true
          return res
        }
        return new Response(null, { status: 404 })
      }),
    )

    return { sent, reads: () => reads }
  }

  const named = (host: Element, name: string, index = 0) => {
    const found = host.querySelectorAll<HTMLButtonElement>(
      `button[name="${name}"]`,
    )[index]
    if (found === undefined) throw new Error(`no ${name} button ${index}`)
    return found
  }
  const markLines = (host: Element) =>
    [
      ...host.querySelectorAll(
        '.mark-list li > .mark > p, .kept-apart-list li > .mark > p',
      ),
    ].map((p) => p.textContent)

  it('opens Split… confirm, cancels without sending, and returns focus to that Split…', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { sent, reads } = serveMatches(async () =>
      json({ split: [7], derive: {} }),
    )
    const host = await mountWorkPage()

    const secondSplit = named(host, 'split', 1)
    await real(() => userEvent.click(secondSplit))
    const group = need(host, '.split-confirm[role="group"]')
    expect(group.getAttribute('aria-label')).toBe(
      'Split en-fan off this volume',
    )
    expect(sent).toEqual([])

    await real(() => userEvent.click(named(host, 'cancel-split')))
    expect(host.querySelector('.split-confirm')).toBeNull()
    expect(document.activeElement).toBe(secondSplit)
    expect(sent).toEqual([])
    expect(reads()).toBe(1)
  })

  it('sends one Split on the second marked edition pressed, refetches curation, and lands focus on Undo', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { sent, reads } = serveMatches(async () =>
      json({ split: [7], derive: {} }),
    )
    const host = await mountWorkPage()

    await real(() => userEvent.click(named(host, 'split', 1)))
    await real(() => userEvent.click(named(host, 'confirm-split')))
    await settleUntil('the read after Split', () => reads() === 2, 1000)
    await settleUntil(
      'Undo of pair 7 focused',
      () =>
        document.activeElement ===
        host.querySelector('button[name="undo-split"][data-pair="7"]'),
      1000,
    )
    expect(sent).toEqual([
      {
        method: 'POST',
        url: '/api/library/matches/7/split',
        body: { work: 'kagami-v01', edition: 'en-fan' },
      },
    ])
    expect(markLines(host)).toEqual([
      'en matched by content · 0.93',
      'kept apart from Kagami no Kuni no Harisugawa v05',
      'kept apart from Kagami no Kuni no Harisugawa (fan) v01',
    ])
  })

  it('sends one Undo for a multi-volume Split and focuses the rejoined edition Split…', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { sent, reads } = serveMatches(async () => json({ derive: {} }), {
      together: true,
    })
    const host = await mountWorkPage()

    expect(markLines(host)).toEqual([
      'en matched by content · 0.93',
      'en-fan matched by content · 0.88',
      'kept apart from Kagami no Kuni no Harisugawa v05 and Kagami no Kuni no Harisugawa (fan) v05',
    ])
    expect(host.querySelectorAll('button[name="undo-split"]')).toHaveLength(1)

    await real(() => userEvent.click(named(host, 'undo-split')))
    await settleUntil('the read after Undo', () => reads() === 2, 1000)
    await settleUntil(
      'rejoined Split… focused',
      () =>
        document.activeElement ===
        host.querySelector('button[name="split"][data-pair="10"]'),
      1000,
    )
    expect(sent).toEqual([
      { method: 'DELETE', url: '/api/library/matches/9/split' },
    ])
    expect(markLines(host)).toEqual([
      'en matched by content · 0.93',
      'en-fan matched by content · 0.88',
      'fr matched by content · 0.91',
    ])
  })

  it('shows a refused Split in the server’s words, keeps confirm free, and sends again on next press', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { sent, reads } = serveMatches(async () =>
      json({ error: REFUSED }, 409),
    )
    const host = await mountWorkPage()

    await real(() => userEvent.click(named(host, 'split', 1)))
    await real(() => userEvent.click(named(host, 'confirm-split')))
    await settleUntil(
      'refusal alert drawn',
      () => host.querySelector('[role="alert"]') !== null,
      1000,
    )
    expect(host.querySelector('[role="alert"]')?.textContent).toBe(REFUSED)
    const confirm = named(host, 'confirm-split')
    expect([confirm.textContent, holdOf(confirm)]).toEqual([
      'Split en-fan',
      'free',
    ])

    await real(() => userEvent.click(confirm))
    await settleUntil('second send', () => sent.length === 2, 1000)
    expect(sent.map(({ method, url }) => [method, url])).toEqual([
      ['POST', '/api/library/matches/7/split'],
      ['POST', '/api/library/matches/7/split'],
    ])
    expect(reads()).toBe(1)
  })

  it('sends once for two clicks inside one act before the hold is drawn', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const answer = deferred<Response>()
    const { sent, reads } = serveMatches(() => answer.promise)
    const host = await mountWorkPage()

    await real(() => userEvent.click(named(host, 'split', 1)))
    const confirm = named(host, 'confirm-split')
    await act(async () => {
      confirm.click()
      confirm.click()
      await Promise.resolve()
    })
    expect(sent).toHaveLength(1)

    answer.resolve(json({ split: [7], derive: {} }))
    await settleUntil('read after Split', () => reads() === 2, 1000)
    expect(sent).toHaveLength(1)
  })

  it('holds focus inside .work-curation while refresh is out, lands on root when no target remains, and leaves focus outside when user moved it', async () => {
    onTestFinished(pointerRulesAs('mouse'))

    // 1. Refresh draws no Undo matching split pair -> focus lands on .work-curation root.
    const readHeld = deferred<void>()
    const firstRun = serveMatches(
      async () => json({ split: [7], derive: {} }),
      { lands: false, held: readHeld.promise },
    )
    const host1 = await mountWorkPage()
    await real(() => userEvent.click(named(host1, 'split', 1)))
    await real(() => userEvent.click(named(host1, 'confirm-split')))
    // While refresh is held, .split-confirm remains mounted and focus stays inside .work-curation.
    expect(host1.querySelector('.split-confirm')).not.toBeNull()
    expect(need(host1, '.work-curation').contains(document.activeElement)).toBe(
      true,
    )

    readHeld.resolve()
    await settleUntil(
      'read after Split completes',
      () => firstRun.reads() === 2,
      1000,
    )
    await settleUntil(
      'focus falls back to .work-curation root',
      () => document.activeElement === host1.querySelector('.work-curation'),
      1000,
    )

    // 2. Undo draws no rejoined Split… -> focus lands on .work-curation root.
    unmount(host1)
    const secondRun = serveMatches(async () => json({ derive: {} }), {
      lands: false,
    })
    const host2 = await mountWorkPage()
    await real(() => userEvent.click(named(host2, 'undo-split')))
    await settleUntil('read after Undo', () => secondRun.reads() === 2, 1000)
    await settleUntil(
      'focus lands on .work-curation root',
      () => document.activeElement === host2.querySelector('.work-curation'),
      1000,
    )

    // 3. User moves focus outside .work-curation while refresh is out -> stays where moved.
    unmount(host2)
    const heldOutside = deferred<void>()
    const thirdRun = serveMatches(
      async () => json({ split: [7], derive: {} }),
      { held: heldOutside.promise },
    )
    const host3 = await mountWorkPage({
      sidebarExtra: (
        <button type="button" data-testid="sidebar-outside">
          Sidebar action
        </button>
      ),
    })
    await real(() => userEvent.click(named(host3, 'split', 1)))
    await real(() => userEvent.click(named(host3, 'confirm-split')))
    const outsideBtn = need<HTMLButtonElement>(
      host3,
      '[data-testid="sidebar-outside"]',
    )
    await real(async () => outsideBtn.focus())
    heldOutside.resolve()
    await settleUntil(
      'third read completes',
      () => thirdRun.reads() === 2,
      1000,
    )
    await land()
    expect(document.activeElement).toBe(outsideBtn)
  })

  it('runs chapter Split… -> Kept apart Undo and Put in a volume… -> retired focus flow with real mouse clicks', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    let state: 'placed' | 'split' | 'retired' = 'placed'
    const sent: { method?: string; url: string; body?: unknown }[] = []

    const payload = (): WorkCurationData =>
      baseCuration({
        editions: [
          {
            key: 'raw',
            label: 'Raw',
            is_chapter_edition: true,
            matched: null,
            set: null,
            automatic: null,
            chapters:
              state === 'placed'
                ? [
                    makeChapter({
                      sha256: SHA_A,
                      path: '/m/raw/ch001.cbz',
                      chapter_label: 'Chapter 1',
                      placement: { kind: 'pages', pair_id: 51, c: 0.95 },
                      can_split: true,
                      split_pair_id: 51,
                    }),
                  ]
                : [],
          },
        ],
        kept_apart:
          state === 'split'
            ? [
                {
                  kind: 'chapter',
                  id: 51,
                  split: 51,
                  chapter_sha256: SHA_A,
                  chapter_path: '/m/raw/ch001.cbz',
                  series: 'Kagami no Kuni no Harisugawa',
                  volume: null,
                  volume_end: null,
                  slug: 'kagami-chapters',
                  is_volume_side: true,
                },
              ]
            : [],
        target_volumes: [
          {
            series: 'kagami-sort',
            series_label: 'Kagami no Kuni no Harisugawa',
            volume: 2,
            title: 'Kagami v02',
            slug: 'kagami-v02',
            same_series: true,
          },
        ],
      })

    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        sent.push({
          method: init?.method,
          url,
          ...(init?.body ? { body: JSON.parse(String(init.body)) } : {}),
        })
        if (url === '/api/library/works/kagami-v01/curation') {
          if (state === 'retired') {
            return new Response('no work', { status: 404 })
          }
          return json(payload())
        }
        if (
          url === '/api/library/chapter-matches/51/split' &&
          init?.method === 'POST'
        ) {
          state = 'split'
          return json({ split: [51], derive: {} })
        }
        if (
          url === '/api/library/chapter-matches/51/split' &&
          init?.method === 'DELETE'
        ) {
          state = 'placed'
          return json({ derive: {} })
        }
        if (
          url === `/api/library/chapters/${SHA_A}/placement` &&
          init?.method === 'PUT'
        ) {
          state = 'retired'
          return json({ derive: {} })
        }
        return new Response(null, { status: 404 })
      }),
    )

    const host = await mountWorkPage()
    // Chapter Split… -> confirm -> Kept apart Undo -> back to chapter-split.
    await real(() => userEvent.click(named(host, 'chapter-split')))
    await real(() => userEvent.click(named(host, 'confirm-chapter-split')))
    await settleUntil(
      'Kept apart undo-chapter-split focused',
      () =>
        document.activeElement ===
        host.querySelector('button[name="undo-chapter-split"][data-pair="51"]'),
      1000,
    )
    await real(() => userEvent.click(named(host, 'undo-chapter-split')))
    await settleUntil(
      'rejoined chapter-split focused',
      () =>
        document.activeElement ===
        host.querySelector('button[name="chapter-split"][data-pair="51"]'),
      1000,
    )
    expect(sent.map((s) => `${s.method ?? 'GET'} ${s.url}`)).toEqual([
      'GET /api/library/works/kagami-v01/curation',
      'POST /api/library/chapter-matches/51/split',
      'GET /api/library/works/kagami-v01/curation',
      'DELETE /api/library/chapter-matches/51/split',
      'GET /api/library/works/kagami-v01/curation',
    ])

    // Put in a volume… -> select volume -> confirm -> 404 retirement focuses .work-curation-retired.
    await real(() => userEvent.click(named(host, 'put-in-volume')))
    const combobox = need<HTMLInputElement>(
      host,
      '.placement-picker input[role="combobox"]',
    )
    await real(() => userEvent.type(combobox, 'kagami 2'))
    await real(() => userEvent.keyboard('{ArrowDown}{Enter}'))
    await real(() => userEvent.click(named(host, 'confirm-placement')))
    await settleUntil(
      'retired screen focused',
      () =>
        document.activeElement === host.querySelector('.work-curation-retired'),
      1000,
    )
    expect(host.querySelector('.work-curation-retired h1')?.textContent).toBe(
      'All chapters moved',
    )
    expect(sent).toContainEqual({
      method: 'PUT',
      url: `/api/library/chapters/${SHA_A}/placement`,
      body: { series: 'kagami-sort', volume: 2 },
    })
  })

  it('navigates back from /works/:slug to /series/:id and falls back to / on cold direct open under BrowserRouter', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const beforeUrl = location.href
    onTestFinished(() => {
      history.replaceState(null, '', beforeUrl)
    })

    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL) => {
        if (String(input) === '/api/library/works/kagami-v01/curation') {
          return json(baseCuration())
        }
        return new Response(null, { status: 404 })
      }),
    )

    function AppHarness() {
      useBackTracker()
      return (
        <Routes>
          <Route path="/" element={<div data-testid="home-screen">Home</div>} />
          <Route
            path="/series/:id"
            element={
              <div data-testid="series-screen">
                <Link to="/works/kagami-v01">Chapters &amp; copies →</Link>
              </div>
            }
          />
          <Route path="/works/:slug" element={<WorkCuration />} />
        </Routes>
      )
    }

    history.replaceState(null, '', '/series/7')
    const host = mount(
      <GateContext.Provider value={{ who: ADMIN, signOut: () => {} }}>
        <div className="library">
          <div className="sidebar-column" />
          <main>
            <BrowserRouter>
              <AppHarness />
            </BrowserRouter>
          </main>
        </div>
      </GateContext.Provider>,
    )
    await real(() => userEvent.click(need(host, 'a')))
    await settleUntil(
      'curation heading rendered',
      () =>
        host.querySelector('.work-curation-head h1')?.textContent ===
        'Volume 1',
      1000,
    )
    const backToSeries = need<HTMLButtonElement>(host, 'button.page-back')
    expect(backToSeries.textContent).toBe('Series')
    await real(() => userEvent.click(backToSeries))
    await settleUntil(
      'back at /series/7',
      () => host.querySelector('[data-testid="series-screen"]') !== null,
      1000,
    )
    expect(location.pathname).toBe('/series/7')

    // Cold direct open on /works/kagami-v01 -> Back button says Library and falls back to /.
    unmount(host)
    forgetBack()
    history.replaceState(null, '', '/works/kagami-v01')
    const direct = mount(
      <GateContext.Provider value={{ who: ADMIN, signOut: () => {} }}>
        <div className="library">
          <div className="sidebar-column" />
          <main>
            <BrowserRouter>
              <AppHarness />
            </BrowserRouter>
          </main>
        </div>
      </GateContext.Provider>,
    )
    await settleUntil(
      'direct curation loaded',
      () =>
        direct.querySelector('.work-curation-head h1')?.textContent ===
        'Volume 1',
      1000,
    )
    const backToLib = need<HTMLButtonElement>(direct, 'button.page-back')
    expect(backToLib.textContent).toBe('Library')
    await real(() => userEvent.click(backToLib))
    await settleUntil(
      'fell back to /',
      () => direct.querySelector('[data-testid="home-screen"]') !== null,
      1000,
    )
    expect(location.pathname).toBe('/')
  })
})

describe('WorkCuration copies, copy sets, and chapter copies chosen with real keys and mouse', () => {
  type CopyMode = 'spares' | 'each an edition' | 'chapter spares'

  function editionsFor(
    mode: CopyMode,
    stored: string | undefined,
  ): EditionCuration[] {
    if (mode === 'each an edition') {
      return [
        {
          key: 'raw',
          label: 'raw',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'raw',
            sha256: SHA_A,
            picked: stored === SHA_A,
            chapter: false,
            path: '/m/Kagami v01a.cbz',
            pages: 180,
            height: 1600,
            how: 'name',
            pair: null,
          },
          automatic: SHA_A,
        },
        {
          key: 'raw-2',
          label: 'raw-2',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'raw',
            sha256: SHA_B,
            picked: stored === SHA_B,
            chapter: false,
            path: LONG_SPARE_PATH,
            pages: 180,
            height: 1600,
            how: 'name',
            pair: null,
          },
          automatic: null,
        },
        {
          key: 'raw-3',
          label: 'raw-3',
          is_chapter_edition: false,
          matched: null,
          set: {
            key: 'raw',
            sha256: SHA_C,
            picked: stored === SHA_C,
            chapter: false,
            path: '/m/Kagami v01c.cbz',
            pages: 180,
            height: 1600,
            how: 'name',
            pair: null,
          },
          automatic: null,
        },
      ]
    }
    if (mode === 'chapter spares') {
      const shownSha = stored ?? SHA_A
      const all = [
        { sha256: SHA_A, path: '/m/Kagami v01a.cbz' },
        { sha256: SHA_B, path: LONG_SPARE_PATH },
        { sha256: SHA_C, path: '/m/Kagami v01c.cbz' },
      ]
      const shownEntry = all.find((x) => x.sha256 === shownSha) ?? all[0]
      return [
        {
          key: 'raw',
          label: 'raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            makeChapter({
              sha256: shownEntry.sha256,
              path: shownEntry.path,
              chapter_label: 'Chapter 1',
              picked: stored !== undefined,
              shown_by: stored !== undefined ? 'pick' : 'name',
              spares: all
                .filter((x) => x.sha256 !== shownEntry.sha256)
                .map((x) => ({
                  sha256: x.sha256,
                  path: x.path,
                  pages: 20,
                  height: 1400,
                  how: 'name' as const,
                  pair: null,
                  placed: null,
                  picked: false,
                  can_pick: true,
                })),
            }),
          ],
        },
      ]
    }
    return [
      {
        key: 'raw',
        label: 'raw',
        is_chapter_edition: false,
        matched: null,
        set: null,
        automatic: SHA_A,
        copies: [
          makeCopy({
            sha256: SHA_A,
            path: '/m/Kagami v01a.cbz',
            shown: (stored ?? SHA_A) === SHA_A,
            shown_by: (stored ?? SHA_A) === SHA_A ? 'name' : null,
            picked: stored === SHA_A,
          }),
          makeCopy({
            sha256: SHA_B,
            path: LONG_SPARE_PATH,
            shown: stored === SHA_B,
            shown_by: stored === SHA_B ? 'pick' : null,
            picked: stored === SHA_B,
          }),
          makeCopy({
            sha256: SHA_C,
            path: '/m/Kagami v01c.cbz',
            shown: stored === SHA_C,
            shown_by: stored === SHA_C ? 'pick' : null,
            picked: stored === SHA_C,
          }),
        ],
      },
    ]
  }

  async function openCopies(mode: CopyMode) {
    let stored: string | undefined
    const sent: { method?: string; url: string; body?: unknown }[] = []
    const held: (() => void)[] = []

    vi.stubGlobal(
      'fetch',
      vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === '/api/library/works/kagami-v01/curation') {
          return Promise.resolve(
            json(baseCuration({ editions: editionsFor(mode, stored) })),
          )
        }
        const pick = /^\/api\/library\/copies\/([0-9a-f]+)\/pick$/.exec(url)
        if (pick !== null) {
          sent.push({
            method: init?.method,
            url,
            ...(init?.body ? { body: JSON.parse(String(init.body)) } : {}),
          })
          return new Promise<Response>((resolve) => {
            held.push(() => {
              stored = init?.method === 'DELETE' ? undefined : pick[1]
              resolve(json({ derive: {} }))
            })
          })
        }
        return Promise.resolve(new Response(null, { status: 404 }))
      }),
    )

    const host = await mountWorkPage({ width: 1280 })
    const release = async () => {
      const next = held.shift()
      if (next === undefined) throw new Error('no request out')
      await real(async () => {
        next()
      })
      await land()
    }
    return { host, sent, release, outstanding: () => held.length }
  }

  const radios = (host: Element) => [
    ...host.querySelectorAll<HTMLInputElement>(
      'fieldset.copies input[type="radio"]',
    ),
  ]
  const checked = (host: Element) =>
    radios(host).findIndex((radio) => radio.checked)

  it.each<CopyMode>(['spares', 'each an edition', 'chapter spares'])(
    'centres each copy’s radio on its first page whether lines are taller or shorter than the page, lines keeping row top (%s)',
    async (mode) => {
      onTestFinished(pointerRulesAs('mouse'))
      const { host } = await openCopies(mode)
      const rows = [
        ...host.querySelectorAll<HTMLElement>('fieldset.copies li.copy'),
      ]
      const thumbOf = (row: Element) =>
        need<HTMLImageElement>(row, 'img.copy-thumb')
      await settleUntil(
        'copy thumbnails loaded',
        () =>
          rows.every((row) => {
            const img = thumbOf(row)
            return img.complete && img.naturalWidth > 0
          }),
        2000,
      )
      const middle = (el: Element) => rect(el).top + rect(el).height / 2

      // Tall row whose lines exceed its thumbnail height still centres radio & thumb.
      const tall = rows.filter(
        (row) =>
          rect(need(row, '.copy-text')).height > rect(thumbOf(row)).height + 8,
      )
      expect(tall.length).toBeGreaterThan(0)
      for (const row of rows) {
        expect(
          Math.abs(
            middle(need(row, 'input[type="radio"]')) - middle(thumbOf(row)),
          ),
        ).toBeLessThanOrEqual(1)
      }

      // Shrunk lines shorter than the thumbnail keep the row top while radio stays centred on thumb.
      const group = need<HTMLElement>(host, 'fieldset.copies')
      group.style.setProperty('--text-ui', '0.25rem')
      group.style.setProperty('--text-meta', '0.25rem')
      onTestFinished(() => {
        group.style.removeProperty('--text-ui')
        group.style.removeProperty('--text-meta')
      })
      for (const row of rows) {
        const text = need(row, '.copy-text')
        expect(rect(thumbOf(row)).height - rect(text).height).toBeGreaterThan(8)
        expect(Math.abs(rect(text).top - rect(row).top)).toBeLessThanOrEqual(
          0.5,
        )
        expect(
          Math.abs(
            middle(need(row, 'input[type="radio"]')) - middle(thumbOf(row)),
          ),
        ).toBeLessThanOrEqual(1)
      }
    },
  )

  it.each([
    ['spares', 'raw'],
    ['each an edition', 'raw-3'],
  ] as const)(
    'applies each choice at once via keys and mouse, one request out at a time, coalescing to latest with focus kept (%s)',
    async (mode, latestEdition) => {
      onTestFinished(pointerRulesAs('mouse'))
      const { host, sent, release, outstanding } = await openCopies(mode)
      const [automatic, first, , third] = radios(host)
      expect(radios(host)).toHaveLength(4)
      expect(checked(host)).toBe(0)
      expect(
        host.querySelector('fieldset.copies button[type="submit"]'),
      ).toBeNull()

      // Clicking already-checked Automatic focuses without sending.
      await real(() => userEvent.click(automatic))
      expect(document.activeElement).toBe(automatic)
      await land()
      expect(sent).toEqual([])

      // ArrowDown sends first pick at once and keeps focus.
      await real(() => userEvent.keyboard('{ArrowDown}'))
      await settleUntil('first pick out', () => sent.length === 1, 1000)
      expect(sent[0]).toEqual({
        method: 'POST',
        url: `/api/library/copies/${SHA_A}/pick`,
        body: { work: 'kagami-v01', edition: 'raw' },
      })
      expect(document.activeElement).toBe(first)

      // Two more arrow presses while in flight queue only the latest.
      await real(() => userEvent.keyboard('{ArrowDown}'))
      await real(() => userEvent.keyboard('{ArrowDown}'))
      expect(checked(host)).toBe(3)
      await land()
      expect(sent).toHaveLength(1)
      expect(outstanding()).toBe(1)

      await release()
      await settleUntil('latest pick out', () => sent.length === 2, 1000)
      expect(sent[1]).toEqual({
        method: 'POST',
        url: `/api/library/copies/${SHA_C}/pick`,
        body: { work: 'kagami-v01', edition: latestEdition },
      })
      expect(outstanding()).toBe(1)
      expect(document.activeElement).toBe(third)

      await release()
      expect(sent).toHaveLength(2)
      expect(checked(host)).toBe(3)
      expect(document.activeElement).toBe(radios(host)[3])

      // Automatic unpicks via DELETE and keeps focus on Automatic.
      await real(() => userEvent.click(radios(host)[0]))
      await settleUntil('drop pick out', () => sent.length === 3, 1000)
      expect(sent[2]).toEqual({
        method: 'DELETE',
        url: `/api/library/copies/${SHA_C}/pick`,
      })
      await release()
      expect(checked(host)).toBe(0)
      expect(document.activeElement).toBe(radios(host)[0])
    },
  )

  it.each([
    ['spares', 'raw'],
    ['each an edition', 'raw-3'],
  ] as const)(
    'sends one pick for two real presses inside one act, then the later choice alone once it answers (%s)',
    async (mode, latestEdition) => {
      onTestFinished(pointerRulesAs('mouse'))
      const { host, sent, release, outstanding } = await openCopies(mode)
      const [, first, , third] = radios(host)

      await real(async () => {
        await userEvent.click(first)
        await userEvent.click(third)
      })
      await land()
      expect(sent).toEqual([
        {
          method: 'POST',
          url: `/api/library/copies/${SHA_A}/pick`,
          body: { work: 'kagami-v01', edition: 'raw' },
        },
      ])
      expect(outstanding()).toBe(1)
      expect(checked(host)).toBe(3)

      await release()
      await settleUntil('later pick out', () => sent.length === 2, 1000)
      expect(sent[1]).toEqual({
        method: 'POST',
        url: `/api/library/copies/${SHA_C}/pick`,
        body: { work: 'kagami-v01', edition: latestEdition },
      })
      await release()
      expect(checked(host)).toBe(3)
    },
  )

  it.each<CopyMode>(['spares', 'each an edition'])(
    'marks fieldset aria-busy while a pick is out and drains queued choices strictly one at a time (%s)',
    async (mode) => {
      onTestFinished(pointerRulesAs('mouse'))
      const { host, sent, release, outstanding } = await openCopies(mode)
      const [, first, second, third] = radios(host)

      await real(() => userEvent.click(first))
      await settleUntil('first pick out', () => sent.length === 1, 1000)
      expect(need(host, 'fieldset.copies').getAttribute('aria-busy')).toBe(
        'true',
      )

      await real(() => userEvent.click(second))
      await real(() => userEvent.click(third))
      expect(sent).toHaveLength(1)
      expect(outstanding()).toBe(1)

      await release()
      await settleUntil('queued third pick out', () => sent.length === 2, 1000)
      expect(sent[1].url).toBe(`/api/library/copies/${SHA_C}/pick`)
      await release()
      expect(need(host, 'fieldset.copies').getAttribute('aria-busy')).toBe(
        'false',
      )
      expect(checked(host)).toBe(3)
    },
  )

  it('leaves focus where the person moved it inside .work-curation when a copy pick answer lands', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    const { host, sent, release } = await openCopies('spares')
    const [, first] = radios(host)
    const readLink = need<HTMLAnchorElement>(host, 'a.read-link')

    await real(() => userEvent.click(first))
    await settleUntil('pick out', () => sent.length === 1, 1000)
    await real(async () => readLink.focus())
    expect(document.activeElement).toBe(readLink)

    await release()
    expect(document.activeElement).toBe(readLink)
    expect(checked(host)).toBe(1)
  })
})

describe('WorkCuration browser layout geometry, Page Inspector, and phone viewport', () => {
  it('keeps zero vertical shift on chapter copy switch across rows and sibling chapters', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    let picked = false
    const makeData = (): WorkCurationData =>
      baseCuration({
        editions: [
          {
            key: 'raw',
            label: 'Raw',
            is_chapter_edition: true,
            matched: null,
            set: null,
            automatic: null,
            chapters: [
              makeChapter({
                sha256: picked ? SHA_B : SHA_A,
                path: picked
                  ? '/m/raw/02-chapter-001-alt.cbz'
                  : '/m/raw/01-chapter-001.cbz',
                chapter_label: 'Chapter 1',
                picked,
                shown_by: picked ? 'pick' : 'name',
                spares: [
                  {
                    sha256: picked ? SHA_A : SHA_B,
                    path: picked
                      ? '/m/raw/01-chapter-001.cbz'
                      : '/m/raw/02-chapter-001-alt.cbz',
                    pages: 20,
                    height: 1400,
                    how: 'name',
                    pair: null,
                    placed: null,
                    picked: false,
                    can_pick: true,
                  },
                ],
              }),
              makeChapter({
                sha256: SHA_C,
                path: '/m/raw/chapter-002.cbz',
                chapter_label: 'Chapter 2',
                start_page: 20,
              }),
            ],
          },
        ],
      })

    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
        const url = String(input)
        if (url === '/api/library/works/kagami-v01/curation') {
          return json(makeData())
        }
        if (
          url === `/api/library/copies/${SHA_B}/pick` &&
          init?.method === 'POST'
        ) {
          picked = true
          return json({ derive: {} })
        }
        return new Response(null, { status: 404 })
      }),
    )

    const host = await mountWorkPage({ width: 1280 })
    const chRows = [...host.querySelectorAll('li.chapter-row')]
    const copyRowsBefore = [
      ...chRows[0].querySelectorAll('.chapter-copies li.copy'),
    ]
    const ch1TopBefore = rect(chRows[0]).top
    const ch1HeightBefore = rect(chRows[0]).height
    const ch2TopBefore = rect(chRows[1]).top
    const copyTopsBefore = copyRowsBefore.map((r) => rect(r).top)

    const spareRadio = need<HTMLInputElement>(
      chRows[0],
      `input[type="radio"][value="${SHA_B}"]`,
    )
    await real(() => userEvent.click(spareRadio))
    await settleUntil('spare picked', () => picked, 1000)
    await land()

    const chRowsAfter = [...host.querySelectorAll('li.chapter-row')]
    const copyRowsAfter = [
      ...chRowsAfter[0].querySelectorAll('.chapter-copies li.copy'),
    ]
    expect(copyRowsAfter[0]).toBe(copyRowsBefore[0])
    expect(copyRowsAfter[1]).toBe(copyRowsBefore[1])
    expect(rect(chRowsAfter[0]).top).toBeCloseTo(ch1TopBefore, 0)
    expect(rect(chRowsAfter[0]).height).toBeCloseTo(ch1HeightBefore, 0)
    expect(rect(chRowsAfter[1]).top).toBeCloseTo(ch2TopBefore, 0)
    copyRowsAfter.forEach((row, idx) => {
      expect(rect(row).top).toBeCloseTo(copyTopsBefore[idx], 0)
    })
    expect(
      need<HTMLInputElement>(
        chRowsAfter[0],
        `input[type="radio"][value="${SHA_B}"]`,
      ).checked,
    ).toBe(true)
  })

  it.each([1280, 390])(
    'keeps zero horizontal reflow when opening combobox in Put in a volume… with long option titles at %i px',
    async (width) => {
      onTestFinished(pointerRulesAs('mouse'))
      const longTitle =
        'Extremely_Long_Unbroken_Series_Title_That_Must_Not_Widen_The_Chapter_Card_Or_Page_Layout_Volume_01'
      vi.stubGlobal(
        'fetch',
        vi.fn(async (input: RequestInfo | URL) => {
          if (String(input) === '/api/library/works/kagami-v01/curation') {
            return json(
              baseCuration({
                chapter_entry: true,
                volume: null,
                target_volumes: [
                  {
                    series: 'long-series',
                    series_label: longTitle,
                    volume: 1,
                    title: `${longTitle}_Collector_Box`,
                    slug: 'long-v01',
                    same_series: false,
                  },
                ],
                editions: [
                  {
                    key: 'raw',
                    label: 'Raw',
                    is_chapter_edition: true,
                    matched: null,
                    set: null,
                    automatic: null,
                    chapters: [
                      makeChapter({
                        sha256: SHA_A,
                        path: '/m/raw/ch001.cbz',
                        chapter_label: 'Chapter 1',
                      }),
                    ],
                  },
                ],
              }),
            )
          }
          return new Response(null, { status: 404 })
        }),
      )

      const host = await mountWorkPage({ width })
      const workCuration = need(host, '.work-curation')
      const chapterRow = need(host, 'li.chapter-row')
      const curationWidthBefore = rect(workCuration).width
      const rowWidthBefore = rect(chapterRow).width

      await real(() =>
        userEvent.click(need(chapterRow, 'button[name="put-in-volume"]')),
      )
      const combobox = need<HTMLInputElement>(
        chapterRow,
        '.placement-picker input[role="combobox"]',
      )
      const listbox = need<HTMLElement>(
        chapterRow,
        '.placement-picker [role="listbox"]',
      )
      expect(rect(workCuration).width).toBeCloseTo(curationWidthBefore, 0)
      expect(rect(chapterRow).width).toBeCloseTo(rowWidthBefore, 0)
      expect(rect(combobox).right).toBeLessThanOrEqual(
        rect(chapterRow).right + 0.5,
      )
      expect(rect(listbox).right).toBeLessThanOrEqual(
        rect(chapterRow).right + 0.5,
      )
      expect(pastTheEdgeOf(chapterRow)).toEqual([])
      expect(document.documentElement.scrollWidth).toBeLessThanOrEqual(
        window.innerWidth,
      )

      await real(() => userEvent.click(need(listbox, '[role="option"]')))
      expect(holdOf(need(chapterRow, 'button[name="confirm-placement"]'))).toBe(
        'free',
      )
    },
  )

  it('opens CopyPageInspector modal, navigates pages by click and keys, traps Tab, closes on Escape/backdrop, and fits phone viewport', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL) => {
        if (String(input) === '/api/library/works/kagami-v01/curation') {
          return json(
            baseCuration({
              editions: [
                {
                  key: 'raw',
                  label: 'Raw',
                  is_chapter_edition: true,
                  matched: null,
                  set: null,
                  automatic: null,
                  chapters: [
                    makeChapter({
                      sha256: SHA_A,
                      path: '/m/raw/ch001.cbz',
                      chapter_label: 'Chapter 1',
                      pages: 4,
                    }),
                  ],
                },
              ],
            }),
          )
        }
        return new Response(null, { status: 404 })
      }),
    )

    const host = await mountWorkPage({ width: 1280, height: 800 })
    const trigger = need<HTMLButtonElement>(
      host,
      'button.copy-thumb-button[aria-label="Inspect pages of /m/raw/ch001.cbz"]',
    )
    await real(() => userEvent.click(trigger))

    const dialog = need(host, '[role="dialog"][aria-modal="true"]')
    const dialogBox = rect(dialog)
    expect(dialogBox.left).toBeGreaterThanOrEqual(0)
    expect(dialogBox.top).toBeGreaterThanOrEqual(0)
    expect(dialogBox.right).toBeLessThanOrEqual(window.innerWidth + 0.5)
    expect(dialogBox.bottom).toBeLessThanOrEqual(window.innerHeight + 0.5)
    expect(document.documentElement.scrollWidth).toBeLessThanOrEqual(
      window.innerWidth,
    )

    await settleUntil(
      'inspector image loaded',
      () => {
        const img = dialog.querySelector<HTMLImageElement>(
          'img.copy-inspector-image',
        )
        return Boolean(img?.complete && img.naturalWidth > 0)
      },
      2000,
    )

    // Next page button + ArrowRight advance page and keep strip thumb marked.
    await real(() =>
      userEvent.click(need(dialog, 'button[aria-label="Next page"]')),
    )
    expect(need(dialog, '.copy-inspector-counter').textContent).toBe(
      'Page 2 of 4',
    )
    await real(() => userEvent.keyboard('{ArrowRight}'))
    expect(need(dialog, '.copy-inspector-counter').textContent).toBe(
      'Page 3 of 4',
    )
    expect(
      dialog
        .querySelectorAll('.copy-inspector-thumb')[2]
        .getAttribute('aria-current'),
    ).toBe('page')

    // Shift+Tab from Close button wraps to last filmstrip thumb inside modal.
    const closeBtn = need<HTMLButtonElement>(
      dialog,
      'button[aria-label="Close"]',
    )
    await real(async () => closeBtn.focus())
    await real(() => userEvent.keyboard('{Shift>}{Tab}{/Shift}'))
    expect(dialog.contains(document.activeElement)).toBe(true)
    const thumbs = dialog.querySelectorAll('.copy-inspector-thumb')
    expect(document.activeElement).toBe(thumbs[thumbs.length - 1])

    // Escape closes modal and restores focus to trigger.
    await real(() => userEvent.keyboard('{Escape}'))
    expect(host.querySelector('[role="dialog"]')).toBeNull()
    expect(document.activeElement).toBe(trigger)

    // Reopen, resize to phone (390x844), check compact nav labels hidden, click backdrop to close.
    await real(() => userEvent.click(trigger))
    await page.viewport(390, 844)
    await expect.poll(() => window.innerWidth).toBe(390)
    const phoneDialog = need(host, '[role="dialog"]')
    const navLabel = need(phoneDialog, '.copy-inspector-nav-label')
    expect(getComputedStyle(navLabel).display).toBe('none')
    expect(rect(phoneDialog).right).toBeLessThanOrEqual(390.5)
    expect(rect(phoneDialog).bottom).toBeLessThanOrEqual(844.5)

    // Click backdrop outside dialog (top-left 2,2 corner in padding area).
    const backdrop = need(host, '.copy-inspector-backdrop')
    await real(() => userEvent.click(backdrop, { position: { x: 2, y: 2 } }))
    expect(host.querySelector('[role="dialog"]')).toBeNull()
    expect(document.activeElement).toBe(trigger)
  })

  it('meets coarse-pointer 44 px targets, 24 px radios, stacked chapter actions, and zero overflow on phone (390 px)', async () => {
    onTestFinished(pointerRulesAs('phone'))
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL) => {
        if (String(input) === '/api/library/works/kagami-v01/curation') {
          return json(
            baseCuration({
              target_volumes: [
                {
                  series: 'kagami',
                  series_label: 'Kagami',
                  volume: 2,
                  title: 'Kagami v02',
                  slug: 'kagami-v02',
                  same_series: true,
                },
              ],
              editions: [
                {
                  key: 'en',
                  label: 'English',
                  is_chapter_edition: false,
                  matched: { id: 5, score: 0.94, accepted: false },
                  set: null,
                  automatic: SHA_A,
                  copies: [
                    makeCopy({
                      sha256: SHA_A,
                      path: '/m/en/v01a.cbz',
                      shown: true,
                    }),
                    makeCopy({
                      sha256: SHA_B,
                      path: LONG_SPARE_PATH,
                      shown: false,
                    }),
                  ],
                },
                {
                  key: 'raw',
                  label: 'Raw',
                  is_chapter_edition: true,
                  matched: null,
                  set: null,
                  automatic: null,
                  chapters: [
                    makeChapter({
                      sha256: SHA_C,
                      path: LONG_SPARE_PATH,
                      chapter_label: 'Chapter 1',
                      placement: { kind: 'pages', pair_id: 51, c: 0.95 },
                      can_split: true,
                      split_pair_id: 51,
                    }),
                  ],
                },
              ],
            }),
          )
        }
        return new Response(null, { status: 404 })
      }),
    )

    const host = await mountWorkPage({ width: 390, height: 844 })
    const curation = need(host, '.work-curation')

    expect(
      rect(need(curation, 'button.page-back')).height,
    ).toBeGreaterThanOrEqual(44)
    for (const btn of curation.querySelectorAll(
      'button:not(.copy-thumb-button), a.read-link',
    )) {
      expect(rect(btn).height).toBeGreaterThanOrEqual(44)
    }
    for (const radio of curation.querySelectorAll('input[type="radio"]')) {
      expect(rect(radio).width).toBeGreaterThanOrEqual(24)
      expect(rect(radio).height).toBeGreaterThanOrEqual(24)
    }

    // Chapter actions wrap below chapter summary details under <900px media query.
    const summary = need(curation, '.chapter-summary')
    const details = need(summary, '.chapter-details')
    const actions = need(summary, '.chapter-actions')
    expect(rect(actions).top).toBeGreaterThanOrEqual(rect(details).bottom - 1)
    expect(rect(actions).left).toBeLessThanOrEqual(rect(summary).left + 1)

    const elPast = [...curation.querySelectorAll('*')].filter(
      (el) => rect(el).right > rect(curation).right + 0.5,
    )
    expect(elPast).toEqual([])
    for (const group of curation.querySelectorAll('.copies')) {
      expect(pastTheEdgeOf(group)).toEqual([])
    }
    const chPath = need(curation, '.chapter-path')
    expect(rect(chPath).right).toBeLessThanOrEqual(rect(curation).right + 0.5)
    expect(chPath.scrollWidth).toBeGreaterThan(chPath.clientWidth)
    expect(document.documentElement.scrollWidth).toBeLessThanOrEqual(
      window.innerWidth,
    )
  })

  it('navigates, filters, clicks, and closes the Put in a volume combobox in a real browser', async () => {
    onTestFinished(pointerRulesAs('mouse'))
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL) => {
        if (String(input) === '/api/library/works/kagami-v01/curation') {
          return json(
            baseCuration({
              chapter_entry: true,
              volume: null,
              series: { id: 1, title: 'Kagami' },
              target_volumes: [
                {
                  series: 'other-sort',
                  series_label: 'Other Manga',
                  volume: 5,
                  title: 'Extra Story',
                  slug: 'other-v05',
                  same_series: false,
                },
                {
                  series: 'kagami-sort',
                  series_label: 'Kagami',
                  volume: 2,
                  title: 'Kagami v02',
                  slug: 'kagami-v02',
                  same_series: true,
                },
              ],
              editions: [
                {
                  key: 'raw',
                  label: 'Raw',
                  is_chapter_edition: true,
                  matched: null,
                  set: null,
                  automatic: null,
                  chapters: [
                    makeChapter({
                      sha256: SHA_A,
                      path: '/m/raw/ch001.cbz',
                      chapter_label: 'Chapter 1',
                    }),
                  ],
                },
              ],
            }),
          )
        }
        return new Response(null, { status: 404 })
      }),
    )

    const host = await mountWorkPage({ width: 1024 })
    const putBtn = need<HTMLButtonElement>(host, 'button[name="put-in-volume"]')
    await real(() => userEvent.click(putBtn))

    const combobox = need<HTMLInputElement>(
      host,
      '.placement-picker input[role="combobox"]',
    )
    const confirmBtn = need<HTMLButtonElement>(
      host,
      'button[name="confirm-placement"]',
    )
    expect(document.activeElement).toBe(combobox)
    expect(combobox.getAttribute('aria-expanded')).toBe('true')

    // Click selection works without blur closing the listbox first.
    const options = [...host.querySelectorAll<HTMLElement>('[role="option"]')]
    expect(options.map((el) => el.textContent)).toEqual([
      'v02 — Kagami v02',
      'Other Manga · v05 — Extra Story',
    ])
    await real(() => userEvent.click(options[1]))
    expect(combobox.value).toBe('Other Manga · v05 — Extra Story')
    expect(combobox.getAttribute('aria-expanded')).toBe('false')
    expect(holdOf(confirmBtn)).toBe('free')

    // Keyboard filtering + ArrowDown + Enter updates selection.
    await real(() => userEvent.click(combobox))
    await real(() => userEvent.fill(combobox, 'kagami 2'))
    expect(holdOf(confirmBtn)).toBe('held')
    await real(() => userEvent.keyboard('{ArrowDown}{Enter}'))
    expect(combobox.value).toBe('v02 — Kagami v02')
    expect(holdOf(confirmBtn)).toBe('free')

    // Escape closes an open listbox while keeping the selection; second Escape cancels.
    await real(() => userEvent.click(combobox))
    expect(combobox.getAttribute('aria-expanded')).toBe('true')
    await real(() => userEvent.keyboard('{Escape}'))
    expect(combobox.getAttribute('aria-expanded')).toBe('false')
    expect(combobox.value).toBe('v02 — Kagami v02')
    expect(holdOf(confirmBtn)).toBe('free')
    await real(() => userEvent.keyboard('{Escape}'))
    expect(host.querySelector('.placement-picker')).toBeNull()
    expect(document.activeElement).toBe(putBtn)
  })
})
