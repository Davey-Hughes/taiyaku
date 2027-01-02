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
  ACCEPTED_PROPOSALS,
  BACKUPS,
  gridRead,
  homeRead,
  KEYS,
  LIBRARIES,
  LIBRARY_STATUS,
  OPEN_PROPOSALS,
  ROOTS,
  RULES,
  SESSIONS,
  SPLIT_EDITIONS,
  seriesRead,
  USERS,
  workCurationRead,
} from '../src/pageReads'
import { PAGE_IMAGE_SIZE_PREF_ID } from '../src/proposalPageSize'
import { entryOf } from '../src/reads'
import { renderDocument } from '../src/renderDocument'
import { FEED_IDLE_MS, type ScanFeed } from '../src/scanFeed'
import { ABOUT } from './support/about'
import { deferred, flush, land } from './support/async'
import { waitingLibrary, waitingLibraryScan } from './support/libraries'
import { topLevel } from './support/arrangement'

const SCANS = '/api/library/scans'
const DIRECTIONS = '/api/me/reading-direction'
const STATUS = '/api/library/status'
const GRID = '/api/library/series?library=7'
const HOME = '/api/library/home?library=7'

const start: Extract<DocumentStart, { page: 'library' }> = {
  version: 1,
  page: 'library',
  url: '/?library=7',
  library: 7,
  group: null,
  presentation: {
    coverSize: 144,
    continueStrip: 'progress',
    readingProgress: true,
    seriesAndBooks: 'together',
    panel: 'button',
    alwaysShowAligned: false,
    showFullGridTitles: false,
    layout: 'grid',
    editionSelector: true,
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
    arrangement: topLevel(7),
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

const openProposals: Extract<
  DocumentStart,
  { page: 'proposals' }
>['proposals'] = {
  proposals: [
    {
      id: 42,
      kind: 'edition-of',
      subject_id: 10,
      target_id: 1,
      score: 3,
      reason: 'Matches title and volume count',
      state: 'open',
      created_rule_id: null,
      subject_title: 'Blue Sky EN',
      target_title: 'Blue Sky',
    },
  ],
  counts: { 'edition-of': 2 },
}

const seriesSeed: Extract<DocumentStart, { page: 'series' }> = {
  version: 1,
  page: 'series',
  url: '/series/1?library=7&edition=en',
  seriesId: 1,
  library: 7,
  group: null,
  account: start.account,
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  series: {
    series: {
      id: 1,
      title: 'Blue <Sky>',
      works: 1,
      editions: 2,
      aligned: 1,
      added: 1,
      unread: 1,
      cover: null,
      titles: [{ title: 'Blue <Sky>', kind: 'english', primary: true }],
    },
    works: [
      {
        id: 21,
        slug: 'blue-sky-1',
        title: 'Volume One',
        volume: 1,
        aligned: true,
        pages: 20,
        editions: [
          {
            key: 'raw',
            label: 'Japanese',
            members: 1,
            pages: 20,
            missing: 0,
            cover: null,
          },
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
  },
}

const proposalsSeed: Extract<DocumentStart, { page: 'proposals' }> = {
  version: 1,
  page: 'proposals',
  url: '/proposals',
  account: { ...start.account, admin: true },
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  proposals: openProposals,
}

const aboutSeed: Extract<DocumentStart, { page: 'about' }> = {
  version: 1,
  page: 'about',
  url: '/about',
  account: start.account,
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  catalogOrigin: 'https://catalog.example:9443',
}

const configRulesSeed: Extract<DocumentStart, { page: 'configRules' }> = {
  version: 1,
  page: 'configRules',
  url: '/config/rules',
  account: { ...start.account, admin: true },
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  openProposals,
  rules: {
    rules: [
      {
        id: 11,
        ordinal: 1,
        enabled: true,
        root_id: 1,
        kind: 'prefix',
        pattern: 'Manga/',
        match_on: 'path',
        set_series: 'Blue Sky',
        set_edition_key: 'raw',
        set_kind: null,
        set_language: 'ja',
        note: 'Primary shelf rule',
        kept_seed: false,
      },
    ],
    complaints: [],
  },
  roots: {
    roots: [
      {
        id: 1,
        path: '/srv/manga',
        edition_key: 'raw',
        default_kind: null,
        default_language: 'ja',
        exclude_globs: null,
        scan_interval_secs: null,
        keeps_documents: false,
        last_scan_at: null,
        last_scan_status: null,
        paused_at: null,
        next_scan_at: null,
      },
    ],
  },
  acceptedProposals: {
    proposals: [
      {
        id: 99,
        kind: 'edition-of',
        subject_id: 10,
        target_id: 1,
        score: 3,
        reason: 'Accepted earlier',
        state: 'accepted',
        created_rule_id: 11,
        subject_title: 'Blue Sky EN',
        target_title: 'Blue Sky',
      },
    ],
    counts: { 'edition-of': 1 },
  },
}

const configUsersSeed: Extract<DocumentStart, { page: 'configUsers' }> = {
  version: 1,
  page: 'configUsers',
  url: '/config/users',
  account: { ...start.account, admin: true },
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  openProposals,
  users: {
    users: [
      {
        id: 5,
        name: 'reader-one',
        role: 'user',
        can_download: true,
        can_stream: true,
        can_log_in: true,
        wrong_passwords: 0,
        wrong_password_alarm: false,
        sessions: [],
        keys: [],
        every_library: false,
        libraries: [{ id: 7, name: 'Manga' }],
        can_stamp: false,
      },
    ],
  },
  libraries: [waitingLibrary],
}

const configBackupSeed: Extract<DocumentStart, { page: 'configBackup' }> = {
  version: 1,
  page: 'configBackup',
  url: '/config/backup',
  account: { ...start.account, admin: true },
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  openProposals,
  backups: {
    backups: [
      {
        name: 'taiyaku-20261218T120000Z.db',
        bytes: 4096,
        taken: '20261218T120000Z',
      },
    ],
  },
}

const configSplitEditionsSeed: Extract<
  DocumentStart,
  { page: 'configSplitEditions' }
> = {
  version: 1,
  page: 'configSplitEditions',
  url: '/config/split-editions',
  account: { ...start.account, admin: true },
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  openProposals,
  splitEditions: {
    editions: [
      {
        work: 'blue-sky-1',
        title: 'Blue Sky Vol. 1',
        edition: 'en',
        pages: 20,
        members: [
          {
            path: 'Blue Sky/01.cbz',
            root: 1,
            pages: 20,
            directories: [{ root: 1, path: '/srv/manga', libraries: [7] }],
          },
        ],
        libraries: [{ id: 7, name: 'Manga', members: 1, pages: 20 }],
      },
    ],
  },
}

const emptyPreview = {
  impact: {
    series_before: 1,
    series_after: 1,
    series_merged: 0,
    works_rehomed: 0,
    works_orphaned: 0,
    proposals_reopened: 0,
    proposals_raised: 0,
  },
  rows: [],
  rows_truncated: false,
  overrides: [],
}

async function documentAt(
  seed: DocumentStart,
  historyState: unknown = null,
): Promise<HTMLElement> {
  window.history.replaceState(historyState, '', seed.url)
  const root = document.createElement('div')
  root.id = 'root'
  root.innerHTML = await renderDocument(seed)
  document.body.append(root)
  return root
}

function mountSeed(seed: DocumentStart): DocumentStart {
  const script = document.createElement('script')
  script.id = 'document-start'
  script.type = 'application/json'
  script.textContent = JSON.stringify(seed)
  document.body.append(script)
  const taken = takeDocumentStart()
  expect(taken).toEqual(seed)
  expect(script.isConnected).toBe(false)
  return taken!
}

/**
 * What a library's or a series' page asks for beside what its seed holds:
 * View's reading direction. Anything else is refused, which signs out.
 */
const unseeded = (url: string) =>
  url === DIRECTIONS
    ? Response.json({ user_id: 1, entries: [] })
    : new Response(null, { status: 401 })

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
  localStorage.removeItem('taiyaku.prefs.browse')
  vi.restoreAllMocks()
  vi.unstubAllGlobals()
  vi.useRealTimers()
})

it('hydrates_the_existing_grid_without_repeating_seeded_reads', async () => {
  const requests = vi.fn((url: string) =>
    Promise.resolve(
      url === SCANS
        ? Response.json({ ended: 0, libraries: [] })
        : unseeded(url),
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
    new Set([SCANS, DIRECTIONS]),
  )
  expect(errors).not.toHaveBeenCalled()
  await expireSession(root)
  expect([
    entryOf(LIBRARY_STATUS),
    entryOf(gridRead({ library: 7 })),
    entryOf(homeRead({ library: 7 })),
    entryOf(aboutRead),
  ]).toEqual([undefined, undefined, undefined, undefined])
})

// The seed holds no directions: the server and the browser both draw the
// control held, and the page behind it waits for nothing.
it.each([
  ['library', start, '.grid'],
  ['series', seriesSeed, '.volumes'],
] as const)(
  'hydrates_a_%s_page_with_its_reading_direction_held_until_read',
  async (_, seed, body) => {
    const answer = deferred<Response>()
    vi.stubGlobal('fetch', async (url: string) =>
      url === DIRECTIONS
        ? answer.promise
        : Response.json({ ended: 0, libraries: [] }),
    )
    const errors = vi.spyOn(console, 'error')
    const uncaught: unknown[] = []
    const hear = (event: ErrorEvent) => uncaught.push(event.error)
    window.addEventListener('error', hear)
    onTestFinished(() => window.removeEventListener('error', hear))
    const root = await documentAt(seed)
    const select = () =>
      [...root.querySelectorAll('label')].find((label) =>
        label.textContent?.startsWith('Reading direction'),
      )?.control as HTMLSelectElement
    const drawn = [select(), root.querySelector(body)]
    expect(drawn).not.toContain(null)
    expect(select().disabled).toBe(true)
    const taken = mountSeed(seed)
    const client = await act(() => hydrateDocument(root, taken))
    try {
      await land()
      expect([select(), root.querySelector(body)]).toEqual(drawn)
      expect(select().disabled).toBe(true)
      const chosen = { direction: 'ltr', revision: 1 } as const
      answer.resolve(
        Response.json({
          user_id: 1,
          entries: [
            { target: { kind: 'library', id: 7 }, ...chosen },
            { target: { kind: 'series', id: 1 }, ...chosen },
          ],
        }),
      )
      await land()
      expect(select()).toBe(drawn[0])
      expect(select().disabled).toBe(false)
      expect(select().value).toBe('ltr')
      expect(errors).not.toHaveBeenCalled()
      expect(uncaught).toEqual([])
    } finally {
      await act(() => client.unmount())
    }
  },
)

it('hydrates_a_groups_grid_without_fetching_its_seeded_reads', async () => {
  const seed: Extract<DocumentStart, { page: 'library' }> = {
    ...start,
    url: '/?group=3',
    library: null,
    group: 3,
  }
  const requests = vi.fn((url: string) =>
    Promise.resolve(
      url === SCANS
        ? Response.json({ ended: 0, libraries: [] })
        : new Response(null, { status: 401 }),
    ),
  )
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(seed)
  const grid = root.querySelector('.grid')
  expect(grid?.textContent).toContain('Second series')
  const taken = mountSeed(seed)
  const client = await act(() => hydrateDocument(root, taken))
  try {
    await land()
    expect(root.querySelector('.grid')).toBe(grid)
    expect(
      requests.mock.calls.map(([url]) => url).filter((url) => url !== SCANS),
    ).toEqual([])
    expect(errors).not.toHaveBeenCalled()
    await expireSession(root)
    expect([
      entryOf(gridRead({ group: 3 })),
      entryOf(homeRead({ group: 3 })),
    ]).toEqual([undefined, undefined])
  } finally {
    await act(() => client.unmount())
  }
})

it('hydrates_a_collapsed_group_as_the_first_page_drew_it, then the store takes over', async () => {
  const KEY = 'taiyaku.prefs.sidebar-groups'
  const seed: Extract<DocumentStart, { page: 'library' }> = {
    ...start,
    presentation: { ...start.presentation, collapsedGroups: { 1: [5] } },
    status: {
      ...start.status,
      libraries: [
        { id: 7, name: 'Manga', scanned: true },
        { id: 8, name: 'Raw', scanned: true },
        { id: 9, name: 'Comics', scanned: true },
      ],
      arrangement: [
        { kind: 'library', id: 7 },
        { kind: 'group', id: 5, name: 'Shelf', libraries: [8] },
        { kind: 'group', id: 6, name: 'Bin', libraries: [9] },
      ],
    },
  }
  vi.stubGlobal(
    'fetch',
    vi.fn((url: string) =>
      Promise.resolve(
        url === SCANS
          ? Response.json({ ended: 0, libraries: [] })
          : unseeded(url),
      ),
    ),
  )
  // React reports an attribute that differs through `console.error`, and
  // a tree it has to draw again through `reportError`, which reaches the
  // window as an error event.
  const errors = vi.spyOn(console, 'error')
  const uncaught: unknown[] = []
  const hear = (event: ErrorEvent) => uncaught.push(event.error)
  window.addEventListener('error', hear)
  onTestFinished(() => window.removeEventListener('error', hear))
  // The server has no store, so the first page is drawn from the
  // presentation alone. The browser's store holds a group the cookie's slice
  // left out, which draws open until hydration.
  const root = await documentAt(seed)
  const shelf = root.querySelector('button[aria-label="Shelf libraries"]')
  const bin = () => root.querySelector('button[aria-label="Bin libraries"]')
  expect(shelf?.getAttribute('aria-expanded')).toBe('false')
  expect(bin()?.getAttribute('aria-expanded')).toBe('true')
  expect(root.querySelector('a[href^="/?library=9"]')).not.toBeNull()
  localStorage.setItem(KEY, '{"1":[5,6]}')
  const taken = mountSeed(seed)
  const client = await act(() => hydrateDocument(root, taken))
  try {
    await land()
    expect(errors).not.toHaveBeenCalled()
    expect(uncaught).toEqual([])
    expect(root.querySelector('button[aria-label="Shelf libraries"]')).toBe(
      shelf,
    )
    expect(shelf?.getAttribute('aria-expanded')).toBe('false')
    expect(root.querySelector('a[href^="/?library=8"]')).toBeNull()
    expect(bin()?.getAttribute('aria-expanded')).toBe('false')
    expect(root.querySelector('a[href^="/?library=9"]')).toBeNull()
    // A press on the hydrated page draws from the store it writes.
    await act(async () => {
      ;(shelf as HTMLButtonElement | null)?.click()
    })
    expect(shelf?.getAttribute('aria-expanded')).toBe('true')
    expect(root.querySelector('a[href^="/?library=8"]')).not.toBeNull()
    expect(localStorage.getItem(KEY)).toBe('{"1":[6]}')
  } finally {
    await act(() => client.unmount())
    localStorage.removeItem(KEY)
  }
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
    arrangement: { revision: 1, items: start.status.arrangement },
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
  // Libraries is drawn on the first page, from the arrangement it carries.
  const handle = root.querySelector('button[aria-label="Move Manga"]')
  expect(handle).not.toBeNull()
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
    expect(root.querySelector('button[aria-label="Move Manga"]')).toBe(handle)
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
    openProposals,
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
      return Response.json(openProposals)
    }
    return new Response(null, { status: 401 })
  })
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(seed)
  const table = root.querySelector('table.config-table')
  expect(table?.textContent).toContain('Waiting for another job')
  expect(
    root.querySelector('button[aria-label="More, 2 open proposals"] .count')
      ?.textContent,
  ).toBe('2')
  const taken = mountSeed(seed)
  const client = await act(() => hydrateDocument(root, taken))
  try {
    await land()
    expect(root.querySelector('table.config-table')).toBe(table)
    const initial = requests.mock.calls.map(([url]) => url)
    expect(initial).toContain(SCANS)
    expect(initial).not.toContain(list)
    expect(initial).not.toContain(STATUS)
    expect(
      initial.some((url) => url.startsWith('/api/library/proposals')),
    ).toBe(false)
    expect(errors).not.toHaveBeenCalled()

    await act(async () => firstPoll.resolve())
    await land()
    const refreshed = requests.mock.calls.map(([url]) => url)
    expect(refreshed.filter((url) => url === list)).toHaveLength(1)
    expect(refreshed.filter((url) => url === STATUS)).toHaveLength(1)
    expect(
      refreshed.filter((url) => url.startsWith('/api/library/proposals?')),
    ).toHaveLength(1)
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
    expect(entryOf(OPEN_PROPOSALS)).toBeUndefined()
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
          arrangement: topLevel(7),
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
      answer === undefined ? unseeded(url) : Response.json(answer),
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
    new Set([SCANS, DIRECTIONS]),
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
  const accountSeed = {
    ...aboutSeed,
    page: 'account',
    url: '/account',
    keys: [],
    sessions: [],
    arrangement: { revision: 0, items: [] },
  }
  const cases: readonly [string, string][] = [
    [start.url, '{'],
    [start.url, 'null'],
    [start.url, JSON.stringify({ ...start, version: 2 })],
    [start.url, JSON.stringify({ ...start, page: 'account' })],
    [start.url, JSON.stringify({ ...start, url: '/' })],
    [start.url, JSON.stringify({ ...start, openProposals: null })],
    [
      start.url,
      JSON.stringify({
        ...start,
        openProposals: { proposals: [], counts: [] },
      }),
    ],
    [
      seriesSeed.url,
      JSON.stringify({ ...seriesSeed, seriesId: 0, url: '/series/0' }),
    ],
    [
      seriesSeed.url,
      JSON.stringify({ ...seriesSeed, series: { series: null, works: [] } }),
    ],
    [seriesSeed.url, JSON.stringify({ ...seriesSeed, library: -1 })],
    [
      proposalsSeed.url,
      JSON.stringify({
        ...proposalsSeed,
        proposals: { proposals: null, counts: {} },
      }),
    ],
    [aboutSeed.url, JSON.stringify({ ...aboutSeed, catalogOrigin: 42 })],
    [
      accountSeed.url,
      JSON.stringify({ ...accountSeed, arrangement: undefined }),
    ],
    [
      accountSeed.url,
      JSON.stringify({
        ...accountSeed,
        arrangement: { revision: '0', items: [] },
      }),
    ],
    [
      accountSeed.url,
      JSON.stringify({
        ...accountSeed,
        arrangement: { revision: 0, items: null },
      }),
    ],
    [
      configRulesSeed.url,
      JSON.stringify({
        ...configRulesSeed,
        rules: { rules: null, complaints: [] },
      }),
    ],
    [
      configRulesSeed.url,
      JSON.stringify({
        ...configRulesSeed,
        acceptedProposals: { proposals: [], counts: null },
      }),
    ],
    [
      configUsersSeed.url,
      JSON.stringify({ ...configUsersSeed, users: { users: null } }),
    ],
    [
      configBackupSeed.url,
      JSON.stringify({ ...configBackupSeed, backups: { backups: null } }),
    ],
    [
      configSplitEditionsSeed.url,
      JSON.stringify({
        ...configSplitEditionsSeed,
        splitEditions: { editions: null },
      }),
    ],
  ]
  for (const [url, text] of cases) {
    window.history.replaceState(null, '', url)
    const seed = document.createElement('script')
    seed.id = 'document-start'
    seed.type = 'application/json'
    seed.textContent = text
    document.body.append(seed)
    expect(takeDocumentStart(), `${url}: ${text}`).toBeUndefined()
    expect(seed.isConnected).toBe(false)
  }

  // The account seed whose arrangement the cases above break is usable.
  window.history.replaceState(null, '', accountSeed.url)
  const usable = document.createElement('script')
  usable.id = 'document-start'
  usable.type = 'application/json'
  usable.textContent = JSON.stringify(accountSeed)
  document.body.append(usable)
  expect(takeDocumentStart()).toEqual(accountSeed)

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
        return Promise.resolve(unseeded(url))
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
        return unseeded(url)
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

it.each([
  {
    layout: 'grid' as const,
    library: 7,
    url: '/series/1?library=7&edition=en',
    bodySelector: 'ul.volumes',
  },
  {
    layout: 'table' as const,
    library: null,
    url: '/series/1',
    bodySelector: 'table.editions',
  },
])(
  'hydrates_series_and_reconciles_back_without_repeating_reads ($layout)',
  async ({ layout, library, url, bodySelector }) => {
    const seed: Extract<DocumentStart, { page: 'series' }> = {
      ...seriesSeed,
      url,
      library,
      presentation: { ...start.presentation, layout },
    }
    localStorage.setItem(
      'taiyaku.prefs.browse',
      JSON.stringify(seed.presentation),
    )
    const requests = vi.fn(async (url: string) => unseeded(url))
    vi.stubGlobal('fetch', requests)
    const errors = vi.spyOn(console, 'error')
    const root = await documentAt(seed, { idx: 2 })
    const back = root.querySelector('.page-back')
    const heading = root.querySelector('h1')
    const body = root.querySelector(bodySelector)
    expect(back?.textContent).toBe('Library')
    expect(heading?.textContent).toBe('Blue <Sky>')
    expect(body).not.toBeNull()
    const taken = mountSeed(seed)
    const client = await act(() => hydrateDocument(root, taken))
    try {
      await land()
      expect(root.querySelector('.page-back')).toBe(back)
      expect(root.querySelector('h1')).toBe(heading)
      expect(root.querySelector(bodySelector)).toBe(body)
      expect(back?.textContent).toBe('Back')
      expect(requests.mock.calls.map(([url]) => url)).toEqual([DIRECTIONS])
      expect(errors).not.toHaveBeenCalled()
      await expireSession(root)
      expect(
        entryOf(seriesRead(1, library == null ? undefined : { library })),
      ).toBeUndefined()
    } finally {
      await act(() => client.unmount())
    }
  },
)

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
      between_volume: null,
      between_side: null,
      between_order: null,
      between_extra: false,
      between_end: null,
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
  const root = await documentAt(seed, { idx: 3 })
  const curation = root.querySelector('.work-curation')
  expect(curation).not.toBeNull()
  expect(root.querySelector('.work-curation .loading')).toBeNull()
  const taken = mountSeed(seed)
  const client = await act(() => hydrateDocument(root, taken))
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

it('hydrates_proposals_without_repeating_initial_reads', async () => {
  const requests = vi.fn(async (url: string) =>
    url === SCANS
      ? Response.json({ ended: 0, libraries: [] })
      : new Response(null, { status: 401 }),
  )
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(proposalsSeed)
  const container = root.querySelector('.proposals')
  const heading = root.querySelector('h1')
  expect(container?.textContent).toContain('Blue Sky EN')
  expect(heading?.textContent).toContain('2 open')
  expect(
    root.querySelector('button[aria-label="More, 2 open proposals"] .count')
      ?.textContent,
  ).toBe('2')
  const taken = mountSeed(proposalsSeed)
  const client = await act(() => hydrateDocument(root, taken))
  try {
    await land()
    expect(root.querySelector('.proposals')).toBe(container)
    expect(root.querySelector('h1')).toBe(heading)
    expect(new Set(requests.mock.calls.map(([url]) => url))).toEqual(
      new Set([SCANS]),
    )
    expect(errors).not.toHaveBeenCalled()
    await expireSession(root)
    expect(entryOf(OPEN_PROPOSALS)).toBeUndefined()
  } finally {
    await act(() => client.unmount())
  }
})

it('applies_a_kept_page_size_to_a_proposals_page_the_server_drew', async () => {
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string) =>
      url === SCANS
        ? Response.json({ ended: 0, libraries: [] })
        : new Response(null, { status: 401 }),
    ),
  )
  const errors = vi.spyOn(console, 'error')
  const kept = `taiyaku.prefs.${PAGE_IMAGE_SIZE_PREF_ID}`
  onTestFinished(() => localStorage.removeItem(kept))
  const root = await documentAt(proposalsSeed)
  const drawn = root.querySelector('.proposals')
  expect(drawn?.getAttribute('data-page-size')).toBe('small')
  localStorage.setItem(kept, JSON.stringify({ size: 'large' }))
  const taken = mountSeed(proposalsSeed)
  const client = await act(() => hydrateDocument(root, taken))
  try {
    await land()
    const box = [...root.querySelectorAll('.weak-check label')]
      .find((label) => label.textContent === 'Show larger pages')
      ?.querySelector('input')
    expect(root.querySelector('.proposals')).toBe(drawn)
    expect(drawn?.getAttribute('data-page-size')).toBe('large')
    expect(box?.checked).toBe(true)
    // React keeps an attribute the server drew and only says so here.
    expect(errors).not.toHaveBeenCalled()

    await act(async () => box?.click())
    expect(drawn?.getAttribute('data-page-size')).toBe('small')
    expect(box?.checked).toBe(false)
  } finally {
    await act(() => client.unmount())
  }
})

it('hydrates_about_with_catalog_origin_without_repeating_initial_reads', async () => {
  const requests = vi.fn(async () => new Response(null, { status: 401 }))
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(aboutSeed)
  const about = root.querySelector('.about')
  const address = root.querySelector('.catalog-address-text')
  expect(address?.textContent).toBe(
    'https://catalog.example:9443/opds/v1.2/catalog',
  )
  expect(
    root.querySelector('.catalog-address button')?.hasAttribute('disabled'),
  ).toBe(true)
  const taken = mountSeed(aboutSeed)
  const client = await act(() => hydrateDocument(root, taken))
  try {
    await land()
    expect(root.querySelector('.about')).toBe(about)
    expect(root.querySelector('.catalog-address-text')).toBe(address)
    expect(address?.textContent).toBe(
      'https://catalog.example:9443/opds/v1.2/catalog',
    )
    expect(requests).not.toHaveBeenCalled()
    expect(errors).not.toHaveBeenCalled()
    await expireSession(root)
    expect(entryOf(aboutRead)).toBeUndefined()
  } finally {
    await act(() => client.unmount())
  }
})

it('hydrates_config_rules_with_only_preview_post_and_unseeded_polls', async () => {
  const previewUrl = '/api/library/rules/preview'
  const deriveUrl = '/api/library/derive'
  const requests = vi.fn(async (url: string, init?: RequestInit) => {
    if (url === previewUrl && init?.method === 'POST') {
      return Response.json(emptyPreview)
    }
    if (url === deriveUrl) {
      return Response.json({ derive_running: false, job_held: false })
    }
    if (url === SCANS) {
      return Response.json({ ended: 0, libraries: [] })
    }
    return new Response(null, { status: 401 })
  })
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(configRulesSeed)
  const editor = root.querySelector('.rule-editor')
  const actions = root.querySelector('.editor-actions')
  expect(editor?.textContent).toContain('Primary shelf rule')
  expect(editor?.textContent).toContain('from a proposal')
  expect(actions).not.toBeNull()
  expect(
    root.querySelector('button[aria-label="More, 2 open proposals"] .count')
      ?.textContent,
  ).toBe('2')
  const taken = mountSeed(configRulesSeed)
  const client = await act(() => hydrateDocument(root, taken))
  try {
    await land()
    expect(root.querySelector('.rule-editor')).toBe(editor)
    expect(root.querySelector('.editor-actions')).toBe(actions)
    const calls = requests.mock.calls.map(([url, init]) => ({
      url,
      method: init?.method ?? 'GET',
    }))
    const posts = calls.filter((call) => call.method !== 'GET')
    expect(posts).toEqual([{ url: previewUrl, method: 'POST' }])
    const gets = new Set(
      calls.filter((call) => call.method === 'GET').map((call) => call.url),
    )
    expect(gets).toEqual(new Set([SCANS, deriveUrl]))
    expect(errors).not.toHaveBeenCalled()
    await expireSession(root)
    expect([
      entryOf(RULES),
      entryOf(ROOTS),
      entryOf(ACCEPTED_PROPOSALS),
      entryOf(OPEN_PROPOSALS),
    ]).toEqual([undefined, undefined, undefined, undefined])
  } finally {
    await act(() => client.unmount())
  }
})

it('hydrates_config_users_without_repeating_seeded_reads', async () => {
  const requests = vi.fn(async (url: string) =>
    url === SCANS
      ? Response.json({ ended: 0, libraries: [] })
      : new Response(null, { status: 401 }),
  )
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(configUsersSeed)
  const table = root.querySelector('table.config-table')
  expect(table?.textContent).toContain('reader-one')
  expect(
    root.querySelector('button[aria-label="More, 2 open proposals"] .count')
      ?.textContent,
  ).toBe('2')
  const taken = mountSeed(configUsersSeed)
  const client = await act(() => hydrateDocument(root, taken))
  try {
    await land()
    expect(root.querySelector('table.config-table')).toBe(table)
    expect(new Set(requests.mock.calls.map(([url]) => url))).toEqual(
      new Set([SCANS]),
    )
    expect(errors).not.toHaveBeenCalled()
    await expireSession(root)
    expect([
      entryOf(USERS),
      entryOf(LIBRARIES),
      entryOf(OPEN_PROPOSALS),
    ]).toEqual([undefined, undefined, undefined])
  } finally {
    await act(() => client.unmount())
  }
})

it('hydrates_config_backup_without_repeating_seeded_reads', async () => {
  const requests = vi.fn(async (url: string) =>
    url === SCANS
      ? Response.json({ ended: 0, libraries: [] })
      : new Response(null, { status: 401 }),
  )
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(configBackupSeed)
  const backup = root.querySelector('.backup')
  const rows = root.querySelector('.backup-rows')
  expect(rows?.textContent).toContain('taiyaku-20261218T120000Z.db')
  expect(
    root.querySelector('button[aria-label="More, 2 open proposals"] .count')
      ?.textContent,
  ).toBe('2')
  const taken = mountSeed(configBackupSeed)
  const client = await act(() => hydrateDocument(root, taken))
  try {
    await land()
    expect(root.querySelector('.backup')).toBe(backup)
    expect(root.querySelector('.backup-rows')).toBe(rows)
    expect(new Set(requests.mock.calls.map(([url]) => url))).toEqual(
      new Set([SCANS]),
    )
    expect(errors).not.toHaveBeenCalled()
    await expireSession(root)
    expect([entryOf(BACKUPS), entryOf(OPEN_PROPOSALS)]).toEqual([
      undefined,
      undefined,
    ])
  } finally {
    await act(() => client.unmount())
  }
})

it('hydrates_config_split_editions_without_repeating_seeded_reads', async () => {
  const requests = vi.fn(async (url: string) =>
    url === SCANS
      ? Response.json({ ended: 0, libraries: [] })
      : new Response(null, { status: 401 }),
  )
  vi.stubGlobal('fetch', requests)
  const errors = vi.spyOn(console, 'error')
  const root = await documentAt(configSplitEditionsSeed)
  const section = root.querySelector('.split-editions')
  const table = root.querySelector('table.config-table')
  expect(table?.textContent).toContain('Blue Sky Vol. 1')
  expect(
    root.querySelector('button[aria-label="More, 2 open proposals"] .count')
      ?.textContent,
  ).toBe('2')
  const taken = mountSeed(configSplitEditionsSeed)
  const client = await act(() => hydrateDocument(root, taken))
  try {
    await land()
    expect(root.querySelector('.split-editions')).toBe(section)
    expect(root.querySelector('table.config-table')).toBe(table)
    expect(new Set(requests.mock.calls.map(([url]) => url))).toEqual(
      new Set([SCANS]),
    )
    expect(errors).not.toHaveBeenCalled()
    await expireSession(root)
    expect([entryOf(SPLIT_EDITIONS), entryOf(OPEN_PROPOSALS)]).toEqual([
      undefined,
      undefined,
    ])
  } finally {
    await act(() => client.unmount())
  }
})
