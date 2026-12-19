/// <reference types="vitest/jsdom" />
import { act } from 'react'
import { hydrateRoot } from 'react-dom/client'
import { renderToString } from 'react-dom/server'
import { afterEach, expect, it, onTestFinished, vi } from 'vitest'
import themeJs from '../public/theme.js?raw'
import { getJson } from '../src/api'
import { Cover } from '../src/Cover'
import {
  type DocumentStart,
  hydrateDocument,
  takeDocumentStart,
} from '../src/documentStart'
import {
  ABOUT as aboutRead,
  gridRead,
  homeRead,
  KEYS,
  LIBRARY_STATUS,
  SESSIONS,
  seriesRead,
  workCurationRead,
} from '../src/pageReads'
import { entryOf } from '../src/reads'
import { renderDocument } from '../src/renderDocument'
import { FEED_IDLE_MS, type ScanFeed } from '../src/scanFeed'
import { ABOUT } from './support/about'
import { deferred, flush, land } from './support/async'
import { waitingLibrary, waitingLibraryScan } from './support/libraries'

const SCANS = '/api/library/scans'
const STATUS = '/api/library/status'
const GRID = '/api/library/series?library=7'
const HOME = '/api/library/home?library=7'

const start: Extract<DocumentStart, { page: 'library' }> = {
  version: 1,
  page: 'library',
  url: '/?library=7',
  library: 7,
  presentation: {
    coverSize: 144,
    continueStrip: true,
    seriesAndBooks: 'together',
    panel: 'button',
    alwaysShowAligned: false,
    showFullGridTitles: false,
    theme: 'system',
    locale: 'en',
  },
  account: {
    user_id: 1,
    admin: false,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  },
  status: {
    libraries: [{ id: 7, name: 'Manga', scanned: true }],
    restricted: true,
  },
  about: ABOUT,
  grid: {
    series: [
      {
        id: 3,
        title: 'First series',
        works: 1,
        editions: 1,
        aligned: 0,
        added: 3,
        unread: 1,
        cover: '/cover/3',
      },
      {
        id: 4,
        title: 'Second series',
        works: 1,
        editions: 1,
        aligned: 0,
        added: 4,
        unread: 1,
        cover: '/cover/4',
      },
    ],
    unfiled: [],
  },
  home: { continuing: [], added: [], read: [] },
}

async function documentAt(seed: DocumentStart): Promise<HTMLElement> {
  window.history.replaceState(null, '', seed.url)
  const root = document.createElement('div')
  root.id = 'root'
  root.innerHTML = await renderDocument(seed)
  document.body.append(root)
  return root
}

async function expireSession(root: HTMLElement) {
  await act(async () => {
    await expect(getJson('/api/session-expired')).rejects.toThrow()
  })
  expect(
    root.querySelector('input[autocomplete="current-password"]'),
  ).not.toBeNull()
  expect(root.querySelector('.grid')).toBeNull()
}

afterEach(() => {
  document.body.replaceChildren()
  window.history.replaceState(null, '', '/')
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
  vi.useRealTimers()
})

it('hydrates_the_existing_grid_without_repeating_seeded_reads', async () => {
  const requests = vi.fn((url: string) =>
    Promise.resolve(
      url === SCANS
        ? Response.json({ ended: 0, libraries: [] })
        : new Response(null, { status: 401 }),
    ),
  )
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(start)
  const grid = root.querySelector('.grid')
  expect(grid).not.toBeNull()
  localStorage.setItem(
    'taiyaku.prefs.browse',
    '{"coverSize":192,"panel":"off"}',
  )
  const seed = document.createElement('script')
  seed.id = 'document-start'
  seed.type = 'application/json'
  seed.textContent = JSON.stringify(start)
  document.body.append(seed)

  await act(async () => {
    await import('../src/main')
  })
  await land()

  expect(seed.isConnected).toBe(false)
  expect(root.querySelector('.grid')).toBe(grid)
  expect(root.querySelector('.library')?.getAttribute('data-cover-size')).toBe(
    '192',
  )
  expect(root.querySelector('.version-label')?.textContent).toBe('5ee5159')
  expect(requests.mock.calls.length).toBeGreaterThan(0)
  expect(new Set(requests.mock.calls.map(([url]) => url))).toEqual(
    new Set([SCANS]),
  )
  expect(errors).not.toHaveBeenCalled()
  await expireSession(root)
  expect([
    entryOf(LIBRARY_STATUS),
    entryOf(gridRead(7)),
    entryOf(homeRead(7)),
    entryOf(aboutRead),
  ]).toEqual([undefined, undefined, undefined, undefined])
})

it.each([
  { state: 'failed', complete: true, naturalWidth: 0, shouldDecode: true },
  { state: 'tiny', complete: true, naturalWidth: 0, shouldDecode: true },
  { state: 'pending', complete: false, naturalWidth: 0, shouldDecode: false },
  { state: 'loaded', complete: true, naturalWidth: 96, shouldDecode: false },
])(
  'reconciles a $state server-rendered cover on attachment',
  async ({ state, complete, naturalWidth, shouldDecode }) => {
    const cover = (
      <Cover src="/cover/3" title="First series" author="An Author" />
    )
    const host = document.createElement('div')
    host.innerHTML = renderToString(cover)
    document.body.append(host)
    const img = host.querySelector('img')!
    const decode = vi.fn(async () => {
      if (state === 'failed') throw new DOMException('broken', 'EncodingError')
    })
    Object.defineProperties(img, {
      complete: { value: complete },
      naturalWidth: { value: naturalWidth },
      decode: { value: decode },
    })

    const client = await act(() => hydrateRoot(host, cover))
    try {
      const showsJacket = state === 'failed'
      expect(host.querySelector('img')).toBe(showsJacket ? null : img)
      expect(host.querySelector('.cover-missing')?.textContent).toBe(
        showsJacket ? 'First seriesAn Author' : undefined,
      )
      expect(decode).toHaveBeenCalledTimes(shouldDecode ? 1 : 0)
    } finally {
      await act(() => client.unmount())
    }
  },
)

it('ignores a decode rejection from the cover replaced during confirmation', async () => {
  const cover = <Cover src="/cover/3" title="First series" />
  const host = document.createElement('div')
  host.innerHTML = renderToString(cover)
  document.body.append(host)
  const old = host.querySelector('img')!
  const decoding = deferred<void>()
  // If confirmation was skipped, rejecting the fixture must not leak a promise.
  const consumed = decoding.promise.catch(() => {})
  Object.defineProperties(old, {
    complete: { value: true },
    naturalWidth: { value: 0 },
    decode: { value: () => decoding.promise },
  })
  const client = await act(() => hydrateRoot(host, cover))
  try {
    expect(host.querySelector('img')).toBe(old)
    await act(() => client.render(<Cover src="/cover/4" title="Next series" />))
    const replacement = host.querySelector('img')
    expect(replacement?.getAttribute('src')).toBe('/cover/4?w=256')
    expect(host.querySelector('.cover-missing')).toBeNull()
    await act(() => replacement?.dispatchEvent(new Event('error')))
    expect(host.querySelector('img')).toBeNull()
    await flush(() =>
      decoding.reject(new DOMException('broken', 'EncodingError')),
    )
    await consumed
    expect(host.querySelector('img')).toBeNull()
    expect(host.querySelector('.cover-missing-title')?.textContent).toBe(
      'Next series',
    )
  } finally {
    await act(() => client.unmount())
  }
})

it.each([
  ['a different candidate', true, 0, '/cover/3?w=512'],
  ['a pending replacement', false, 0, '/cover/3?w=256'],
  ['a healthy image', true, 96, '/cover/3?w=256'],
] as const)(
  'ignores a decode rejection with %s',
  async (_state, complete, naturalWidth, currentSrc) => {
    const cover = <Cover src="/cover/3" title="First series" />
    const host = document.createElement('div')
    host.innerHTML = renderToString(cover)
    document.body.append(host)
    const img = host.querySelector('img')!
    const decoding = deferred<void>()
    const consumed = decoding.promise.catch(() => {})
    let confirming = true
    const decode = vi.fn(() => decoding.promise)
    Object.defineProperties(img, {
      complete: { get: () => confirming || complete },
      naturalWidth: { get: () => (confirming ? 0 : naturalWidth) },
      currentSrc: { get: () => (confirming ? '/cover/3?w=256' : currentSrc) },
      decode: { value: decode },
    })
    const client = await act(() => hydrateRoot(host, cover))
    try {
      expect(decode).toHaveBeenCalledOnce()
      confirming = false
      await flush(() =>
        decoding.reject(new DOMException('changed', 'EncodingError')),
      )
      await consumed
      expect(host.querySelector('img')).toBe(img)
      expect(host.querySelector('.cover-missing')).toBeNull()
    } finally {
      await act(() => client.unmount())
    }
  },
)

it('hydrates_account_without_repeating_initial_reads', async () => {
  const seed = {
    version: start.version,
    page: 'account' as const,
    url: '/account?from=direct',
    account: start.account,
    status: start.status,
    about: start.about,
    presentation: start.presentation,
    catalogOrigin: location.origin,
    keys: [{ id: 8, name: 'Tablet', created: '2026-12-07', last_used: null }],
    sessions: [
      {
        id: `document-${'a'.repeat(64)}`,
        created: '2026-12-07',
        last_seen: '2026-12-07',
        user_agent: 'First browser',
        ip: null,
        current: true,
      },
      {
        id: `document-${'b'.repeat(64)}`,
        created: '2026-12-06',
        last_seen: '2026-12-06',
        user_agent: 'Spare browser',
        ip: null,
        current: false,
      },
    ],
  }
  const revoke = `/api/sessions/document-${'b'.repeat(64)}`
  const requests = vi.fn(async (url: string, init?: RequestInit) => {
    if (url === revoke && init?.method === 'DELETE') {
      return new Response(null, { status: 204 })
    }
    if (url === '/api/sessions') {
      return Response.json([{ ...seed.sessions[0], id: 'a'.repeat(64) }])
    }
    if (url === '/api/keys') return Response.json(seed.keys)
    return new Response(null, { status: 401 })
  })
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(seed)
  const account = root.querySelector('.account')
  const address = root.querySelector('.catalog-address-text')
  expect(account?.textContent).toContain('Tablet')
  expect(account?.textContent).toContain('First browser (this one)')
  expect(address?.textContent).toBe(`${location.origin}/opds/v1.2/catalog`)
  const script = document.createElement('script')
  script.id = 'document-start'
  script.type = 'application/json'
  script.textContent = JSON.stringify(seed)
  document.body.append(script)
  const taken = takeDocumentStart()
  expect(taken).toEqual(seed)
  expect(script.isConnected).toBe(false)
  const client = await act(() => hydrateDocument(root, taken!))
  try {
    await land()
    expect(root.querySelector('.account')).toBe(account)
    expect(root.querySelector('.catalog-address-text')).toBe(address)
    expect(requests).not.toHaveBeenCalled()
    expect(errors).not.toHaveBeenCalled()
    const spare = [...root.querySelectorAll('button')].find(
      (button) =>
        button.textContent === 'Revoke' &&
        button.closest('.settings-row')?.textContent?.includes('Spare browser'),
    )
    expect(spare).toBeDefined()
    await act(async () => spare!.click())
    await land()
    expect(requests.mock.calls.map(([url]) => url)).toEqual([
      revoke,
      '/api/sessions',
      '/api/keys',
    ])
    expect(root.textContent).not.toContain('Spare browser')
    expect(root.textContent).toContain('First browser (this one)')
    await expireSession(root)
    expect(location.pathname).toBe('/account')
    expect(entryOf(KEYS)).toBeUndefined()
    expect(entryOf(SESSIONS)).toBeUndefined()
  } finally {
    await act(() => client.unmount())
  }
})

it('hydrates_libraries_without_repeating_list_or_status', async () => {
  vi.useFakeTimers()
  const seed = {
    version: start.version,
    url: '/config/libraries',
    page: 'configLibraries' as const,
    account: { ...start.account, admin: true },
    status: start.status,
    about: start.about,
    presentation: start.presentation,
    libraries: [waitingLibrary],
    scans: waitingLibraryScan,
  }
  const list = '/api/library/libraries'
  const firstPoll = deferred<void>()
  const requests = vi.fn(async (url: string) => {
    if (url === SCANS) {
      await firstPoll.promise
      return Response.json({ ended: 1, libraries: [], jobs: [] })
    }
    if (url === STATUS) return Response.json(seed.status)
    if (url === list) {
      return Response.json({ libraries: [{ ...waitingLibrary, works: 13 }] })
    }
    if (url.startsWith('/api/library/proposals?')) {
      return Response.json({ proposals: [], counts: {} })
    }
    return new Response(null, { status: 401 })
  })
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(seed)
  const table = root.querySelector('table.config-table')
  expect(table?.textContent).toContain('Waiting for another job')
  const script = document.createElement('script')
  script.id = 'document-start'
  script.type = 'application/json'
  script.textContent = JSON.stringify(seed)
  document.body.append(script)
  const taken = takeDocumentStart()
  expect(taken).toEqual(seed)
  const client = await act(() => hydrateDocument(root, taken!))
  try {
    await land()
    expect(root.querySelector('table.config-table')).toBe(table)
    const initial = requests.mock.calls.map(([url]) => url)
    expect(initial).toContain(SCANS)
    expect(initial).not.toContain(list)
    expect(initial).not.toContain(STATUS)
    expect(errors).not.toHaveBeenCalled()

    await act(async () => firstPoll.resolve())
    await land()
    const refreshed = requests.mock.calls.map(([url]) => url)
    expect(refreshed.filter((url) => url === list)).toHaveLength(1)
    expect(refreshed.filter((url) => url === STATUS)).toHaveLength(1)
    expect(root.querySelector('table.config-table')).toBe(table)
    expect(table?.textContent).toContain('13 works')
    const polls = refreshed.filter((url) => url === SCANS).length
    await act(() => vi.advanceTimersByTimeAsync(FEED_IDLE_MS))
    expect(requests.mock.calls.filter(([url]) => url === SCANS)).toHaveLength(
      polls + 1,
    )
    await expireSession(root)
    expect(root.querySelector('table.config-table')).toBeNull()
    expect(location.pathname).toBe('/config/libraries')
  } finally {
    await act(() => client.unmount())
  }
})

async function invalidatesFromScanSeed(empty: boolean) {
  vi.useFakeTimers()
  const scans: ScanFeed = {
    ended: 0,
    libraries: [{ id: 7, step: 'hashing' }],
  }
  const initial: DocumentStart = {
    ...start,
    status: empty
      ? {
          libraries: [{ id: 7, name: 'Manga', scanned: false }],
          restricted: true,
        }
      : start.status,
    grid: empty
      ? { series: [], unfiled: [] }
      : {
          ...start.grid,
          series: [{ ...start.grid.series[0], title: 'Previous series' }],
        },
    scans,
  }
  const firstPoll = deferred<void>()
  const ended: ScanFeed = { ended: 1, libraries: [] }
  const requests = vi.fn((url: string) => {
    if (url === SCANS) return firstPoll.promise.then(() => Response.json(ended))
    const answer =
      url === STATUS
        ? start.status
        : url === GRID
          ? start.grid
          : url === HOME
            ? start.home
            : undefined
    return Promise.resolve(
      answer === undefined
        ? new Response(null, { status: 401 })
        : Response.json(answer),
    )
  })
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(initial)
  const heading = root.querySelector('.empty h2')
  const grid = root.querySelector('.grid')
  if (empty) expect(heading?.textContent).toBe('Scanning')
  else expect(grid?.textContent).toContain('Previous series')

  await act(async () => hydrateDocument(root, initial))
  await land()
  expect(root.querySelector('.empty h2')).toBe(heading)
  expect(root.querySelector('.grid')).toBe(grid)
  expect(new Set(requests.mock.calls.map(([url]) => url))).toEqual(
    new Set([SCANS]),
  )
  requests.mockClear()

  await act(async () => firstPoll.resolve())
  await land()
  expect(root.querySelector('.empty h2')).toBeNull()
  expect(root.querySelector('.grid')?.textContent).toContain('First series')
  const refreshed = requests.mock.calls
    .map(([url]) => url)
    .filter((url) => url !== SCANS)
  expect(new Set(refreshed)).toEqual(new Set([GRID, HOME, STATUS]))
  requests.mockClear()
  await act(async () => vi.advanceTimersByTimeAsync(FEED_IDLE_MS))
  expect(requests.mock.calls).toEqual([[SCANS]])
  expect(errors).not.toHaveBeenCalled()
  await expireSession(root)
}

it.each([true, false])(
  'invalidates_on_the_first_poll_from_a_document_scan_seed (empty: %s)',
  invalidatesFromScanSeed,
)

it('discards_an_unusable_document_seed', () => {
  expect(takeDocumentStart()).toBeUndefined()
  window.history.replaceState(null, '', start.url)
  for (const text of [
    '{',
    'null',
    JSON.stringify({ ...start, version: 2 }),
    JSON.stringify({ ...start, page: 'account' }),
    JSON.stringify({ ...start, url: '/' }),
  ]) {
    const seed = document.createElement('script')
    seed.id = 'document-start'
    seed.type = 'application/json'
    seed.textContent = text
    document.body.append(seed)
    expect(takeDocumentStart()).toBeUndefined()
    expect(seed.isConnected).toBe(false)
  }

  window.history.replaceState(null, '', '/series/12')
  const badSeries = document.createElement('script')
  badSeries.id = 'document-start'
  badSeries.type = 'application/json'
  badSeries.textContent = JSON.stringify({
    ...start,
    page: 'series',
    url: '/series/12',
    id: 12,
    library: 0,
    series: { ...start.grid.series[0], titles: [] },
    works: [],
  })
  document.body.append(badSeries)
  expect(takeDocumentStart()).toBeUndefined()

  window.history.replaceState(null, '', '/works/test-v01')
  const badWork = document.createElement('script')
  badWork.id = 'document-start'
  badWork.type = 'application/json'
  badWork.textContent = JSON.stringify({
    ...start,
    page: 'workCuration',
    url: '/works/other-v01',
    slug: 'test-v01',
    curation: {
      slug: 'test-v01',
      title: 'Test',
      volume: 1,
      volume_end: null,
      chapter_entry: false,
      series: null,
      editions: [],
      kept_apart: [],
      target_volumes: [],
    },
  })
  document.body.append(badWork)
  expect(takeDocumentStart()).toBeUndefined()
})

it('refreshes_the_seeded_scope_on_a_later_cached_arrival', async () => {
  const requests = vi.fn((url: string) => {
    switch (url) {
      case SCANS:
        return Promise.resolve(Response.json({ ended: 0, libraries: [] }))
      case '/api/library/series':
        return Promise.resolve(Response.json({ series: [], unfiled: [] }))
      case '/api/library/home':
      case HOME:
        return Promise.resolve(Response.json(start.home))
      case GRID:
        return Promise.resolve(
          Response.json({
            series: [{ ...start.grid.series[0], title: 'Fresh scoped series' }],
            unfiled: [],
          }),
        )
      default:
        return Promise.resolve(new Response(null, { status: 401 }))
    }
  })
  vi.stubGlobal('fetch', requests)
  const root = await documentAt(start)
  await act(async () => hydrateDocument(root, start))
  await land()

  const allLibraries = root.querySelector<HTMLAnchorElement>('a.home')
  if (allLibraries === null) throw new Error('no Library home link')
  await act(async () => allLibraries.click())
  await land()
  expect(window.location.search).toBe('')

  requests.mockClear()
  const scoped = root.querySelector<HTMLAnchorElement>(
    '.sidebar a[href="/?library=7"]',
  )
  if (scoped === null) throw new Error('no scoped Library link')
  await act(async () => scoped.click())
  await land()
  expect(window.location.search).toBe('?library=7')
  expect(requests.mock.calls.map(([url]) => url)).toEqual(
    expect.arrayContaining([GRID, HOME]),
  )
  expect(root.querySelector('.grid')?.textContent).toContain(
    'Fresh scoped series',
  )
  await expireSession(root)
})

it('restores_a_protected_document_through_the_current_session', async () => {
  window.history.replaceState(null, '', start.url)
  // The classic head script runs before the root exists and the entry module
  // may never load. A protected root does not require a usable seed.
  new Function('window', 'document', 'localStorage', themeJs)(
    window,
    document,
    localStorage,
  )
  document.body.innerHTML = '<div id="root"><main>Private shelf</main></div>'
  const beforeModule = document.querySelector<HTMLElement>('#root')!
  const refresh = vi.fn(() => window.location.href)
  jsdom.virtualConsole.on('jsdomError', refresh)
  onTestFinished(() => {
    jsdom.virtualConsole.off('jsdomError', refresh)
  })
  const hide = new PageTransitionEvent('pagehide', { persisted: true })
  const restore = new PageTransitionEvent('pageshow', { persisted: true })
  window.dispatchEvent(hide)
  window.dispatchEvent(restore)
  expect(beforeModule.hidden).toBe(false)
  expect(refresh).not.toHaveBeenCalled()

  beforeModule.setAttribute('data-protected-document', '')
  window.dispatchEvent(new PageTransitionEvent('pageshow'))
  expect(refresh).not.toHaveBeenCalled()
  window.dispatchEvent(hide)
  expect(beforeModule.hidden).toBe(true)
  window.dispatchEvent(restore)
  expect(refresh).toHaveBeenCalledExactlyOnceWith(
    expect.objectContaining({
      message: 'Not implemented: navigation to another Document',
    }),
  )
  expect(refresh).toHaveReturnedWith(window.location.origin + start.url)
  expect(beforeModule.hidden).toBe(true)
  beforeModule.remove()
  refresh.mockClear()

  vi.stubGlobal('fetch', async (url: string) => {
    switch (url) {
      case SCANS:
        return Response.json({ ended: 0, libraries: [] })
      case GRID:
      case '/api/library/series':
        return Response.json(start.grid)
      case HOME:
      case '/api/library/home':
        return Response.json(start.home)
      case STATUS:
        return Response.json(start.status)
      default:
        return new Response(null, { status: 401 })
    }
  })
  const root = await documentAt(start)
  root.setAttribute('data-protected-document', '')
  await act(async () => hydrateDocument(root, start))
  await land()

  const allLibraries = root.querySelector<HTMLAnchorElement>('a.home')
  if (allLibraries === null) throw new Error('no Library home link')
  await act(async () => allLibraries.click())
  await land()
  expect(window.location.search).toBe('')
  await act(async () => {
    await new Promise<void>((resolve) => {
      window.addEventListener('popstate', () => resolve(), { once: true })
      window.history.back()
    })
  })
  await land()
  expect(window.location.search).toBe('?library=7')
  expect(root.hidden).toBe(false)
  expect(refresh).not.toHaveBeenCalled()

  window.dispatchEvent(hide)
  expect(root.hidden).toBe(true)
  window.dispatchEvent(restore)
  expect(refresh).toHaveBeenCalledTimes(1)
  await expireSession(root)
})

it('hydrates_series_without_repeating_seeded_reads', async () => {
  const seed: Extract<DocumentStart, { page: 'series' }> = {
    version: start.version,
    page: 'series',
    url: '/series/12?library=7',
    id: 12,
    library: 7,
    account: { ...start.account, admin: true },
    status: start.status,
    about: start.about,
    presentation: start.presentation,
    series: {
      id: 12,
      title: 'Seeded Series',
      works: 1,
      editions: 1,
      aligned: 0,
      added: 1,
      unread: 1,
      cover: null,
      custom_cover: false,
      titles: [],
    },
    works: [
      {
        id: 2,
        slug: 'seeded-v01',
        title: 'Seeded Volume 1',
        volume: 1,
        aligned: false,
        pages: 20,
        editions: [
          {
            key: 'en',
            label: 'English',
            members: 1,
            pages: 20,
            missing: 0,
            cover: null,
          },
        ],
        opens: 'en',
        unread: true,
      },
    ],
    scans: { ended: 1, libraries: [] },
  }
  const requests = vi.fn(async (url: string) => {
    if (url === SCANS) return Response.json({ ended: 1, libraries: [] })
    if (url.startsWith('/api/library/proposals?')) {
      return Response.json({ proposals: [], counts: {} })
    }
    return new Response(null, { status: 401 })
  })
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(seed)
  // Simulate returning/F5 on a browser history entry with idx > 0:
  window.history.replaceState({ idx: 3 }, '', seed.url)
  const volumes = root.querySelector('.volumes')
  expect(volumes).not.toBeNull()
  expect(root.querySelector('.page-back')?.textContent).toContain('Library')

  const client = await act(() => hydrateDocument(root, seed))
  try {
    await land()
    expect(root.querySelector('.volumes')).toBe(volumes)
    expect(errors).not.toHaveBeenCalled()
    expect(
      requests.mock.calls.filter(
        ([url]) =>
          url === '/api/library/series/12?library=7' ||
          url === STATUS ||
          url === '/api/about',
      ),
    ).toEqual([])
    await expireSession(root)
    expect(entryOf(seriesRead(12, 7))).toBeUndefined()
  } finally {
    await act(() => client.unmount())
  }
})

it('hydrates_work_curation_without_repeating_seeded_reads', async () => {
  const decodedSlug = 'kabushikigaisha-magi-lumière-v01'
  const encodedSlug = 'kabushikigaisha-magi-lumi%C3%A8re-v01'
  const seed: Extract<DocumentStart, { page: 'workCuration' }> = {
    version: start.version,
    page: 'workCuration',
    url: `/works/${encodedSlug}`,
    slug: decodedSlug,
    account: { ...start.account, admin: true },
    status: start.status,
    about: start.about,
    presentation: start.presentation,
    curation: {
      slug: decodedSlug,
      title: 'Magi Lumière v01',
      volume: 1,
      volume_end: null,
      chapter_entry: false,
      series: { id: 12, title: 'Magi Lumière' },
      editions: [
        {
          key: 'raw',
          label: 'Raw',
          is_chapter_edition: true,
          matched: null,
          set: null,
          automatic: null,
          chapters: [
            {
              sha256: 'b'.repeat(64),
              path: '/manga/Magi/ch001.cbz',
              chapter_label: 'Chapter 1',
              pages: 24,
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
            },
          ],
        },
      ],
      kept_apart: [],
      target_volumes: [],
    },
    scans: { ended: 1, libraries: [] },
  }
  const requests = vi.fn(async (url: string) => {
    if (url === SCANS) return Response.json({ ended: 1, libraries: [] })
    if (url.startsWith('/api/library/proposals?')) {
      return Response.json({ proposals: [], counts: {} })
    }
    return new Response(null, { status: 401 })
  })
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(seed)
  window.history.replaceState({ idx: 3 }, '', seed.url)
  const curation = root.querySelector('.work-curation')
  expect(curation).not.toBeNull()
  expect(root.querySelector('.work-curation .loading')).toBeNull()

  const client = await act(() => hydrateDocument(root, seed))
  try {
    await land()
    expect(root.querySelector('.work-curation')).toBe(curation)
    expect(errors).not.toHaveBeenCalled()
    expect(
      requests.mock.calls.filter(
        ([url]) =>
          url === `/api/library/works/${encodedSlug}/curation` ||
          url === STATUS ||
          url === '/api/about',
      ),
    ).toEqual([])
    expect(root.querySelector('h1')?.textContent).toBe('Volume 1')
    await expireSession(root)
    expect(entryOf(workCurationRead(decodedSlug))).toBeUndefined()
  } finally {
    await act(() => client.unmount())
  }
})
