import '../src/index.css'
import { act } from 'react'
import { afterEach, expect, it, onTestFinished, vi } from 'vitest'
import { cdp, page, userEvent } from 'vitest/browser'
import { type DocumentStart, hydrateDocument } from '../src/documentStart'
import { renderDocument } from '../src/renderDocument'
import { ABOUT } from './support/about'
import { deferred, flush, land, settleUntil } from './support/async'
import { clipboardContext } from './support/clipboard'
import { inProgress, seriesCard } from './support/continueRow'
import { BROWSE_KEY, homePage } from './support/homePage'
import { intercept } from './support/intercept'
import { waitingLibrary, waitingLibraryScan } from './support/libraries'
import { ASKED_WITHIN, servedImages } from './support/servedImages'
import { expectNoLayoutShift, whileSettling } from './support/steady'
import { topLevel } from './support/arrangement'

const presentation = {
  coverSize: 104,
  panel: 'button',
  seriesAndBooks: 'apart',
  continueStrip: 'progress',
  readingProgress: true,
  alwaysShowAligned: false,
  showFullGridTitles: false,
  layout: 'grid',
  editionSelector: true,
  theme: 'system',
  locale: 'sv',
} as const

const start = {
  version: 1,
  url: '/',
  page: 'library',
  library: null,
  group: null,
  account: {
    user_id: 1,
    admin: false,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  },
  status: {
    libraries: [{ id: 1, name: 'Manga', scanned: true }],
    arrangement: topLevel(1),
    restricted: false,
  },
  about: ABOUT,
  grid: {
    series: [
      { ...seriesCard(1), title: 'Älg' },
      { ...seriesCard(2), title: 'Zebra' },
    ],
    unfiled: [],
  },
  home: { continuing: inProgress(5), read: [], added: [] },
  scans: { ended: 0, libraries: [] },
  presentation,
} satisfies DocumentStart & { presentation: typeof presentation }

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
  url: '/series/1',
  seriesId: 1,
  library: null,
  group: null,
  account: start.account,
  status: start.status,
  about: start.about,
  presentation,
  series: {
    series: {
      id: 1,
      title: 'Blue Sky',
      works: 1,
      editions: 2,
      aligned: 1,
      added: 1,
      unread: 1,
      cover: null,
      titles: [{ title: 'Blue Sky', kind: 'english', primary: true }],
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
  presentation,
  proposals: openProposals,
}

const configRulesSeed: Extract<DocumentStart, { page: 'configRules' }> = {
  version: 1,
  page: 'configRules',
  url: '/config/rules',
  account: { ...start.account, admin: true },
  status: start.status,
  about: start.about,
  presentation,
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
  presentation,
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
        libraries: [{ id: 1, name: 'Manga' }],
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
  presentation,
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
  presentation,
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
            directories: [{ root: 1, path: '/srv/manga', libraries: [1] }],
          },
        ],
        libraries: [{ id: 1, name: 'Manga', members: 1, pages: 20 }],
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

async function mountDocument(
  seed: DocumentStart,
  historyState: unknown = null,
): Promise<HTMLElement> {
  const previous = window.location.href
  const previousPrefs = localStorage.getItem(BROWSE_KEY)
  const size = [window.innerWidth, window.innerHeight] as const
  onTestFinished(() => page.viewport(...size))
  onTestFinished(() => {
    history.replaceState(null, '', previous)
    if (previousPrefs === null) localStorage.removeItem(BROWSE_KEY)
    else localStorage.setItem(BROWSE_KEY, previousPrefs)
  })
  await page.viewport(1280, 800)
  history.replaceState(historyState, '', seed.url)
  localStorage.setItem(BROWSE_KEY, JSON.stringify(seed.presentation))
  const root = document.createElement('div')
  root.id = 'root'
  root.setAttribute('data-protected-document', '')
  root.innerHTML = await renderDocument(seed)
  document.body.append(root)
  onTestFinished(() => root.remove())
  await document.fonts.ready
  return root
}

function trackedJson(body: unknown, onRead: () => void): Response {
  const response = Response.json(body)
  const readJson = response.json.bind(response)
  response.json = async () => {
    const value = await readJson()
    onRead()
    return value
  }
  return response
}

function mirror() {
  const encoded = /(?:^|; )taiyaku_display=(ey[\w-]*)/.exec(
    document.cookie,
  )?.[1]
  return encoded === undefined
    ? undefined
    : JSON.parse(atob(encoded.replaceAll('-', '+').replaceAll('_', '/')))
}

afterEach(() => {
  // biome-ignore lint/suspicious/noDocumentCookie: Delete the exact test cookie.
  document.cookie = 'taiyaku_display=; Path=/; Max-Age=0'
  vi.unstubAllGlobals()
})

function serveReads(
  ready?: Promise<void>,
  data: Extract<DocumentStart, { page: 'library' }> = start,
) {
  const answers: Record<string, unknown> = {
    '/api/me': data.account,
    '/api/library/status': data.status,
    '/api/library/series': data.grid,
    '/api/library/home': data.home,
    '/api/library/scans': data.scans,
    '/api/about': data.about,
  }
  vi.stubGlobal('fetch', async (url: string) => {
    await ready
    return Response.json(answers[url])
  })
}

it('migrates_legacy_prefs_before_rendering_the_next_document', async () => {
  const reads = deferred<void>()
  serveReads(reads.promise)
  // biome-ignore lint/suspicious/noDocumentCookie: Start with the old cookie value.
  document.cookie = 'taiyaku_display=unknown; Path=/'
  const host = await homePage({
    width: 700,
    browse: {
      density: 'compact',
      continueStrip: false,
      seriesAndBooks: 'apart',
      show: 'multi',
    },
  })
  await flush(() => reads.resolve())
  await land()
  expect(host.querySelector('.grid-apart')).not.toBeNull()
  expect(host.querySelector('.continue')).toBeNull()
  expect(mirror()).toMatchObject({
    version: 2,
    origin: window.location.origin,
    coverSize: 104,
    continueStrip: 'off',
    readingProgress: true,
    seriesAndBooks: 'apart',
    showFullGridTitles: false,
    layout: 'grid',
    editionSelector: true,
  })
  expect(mirror()).not.toHaveProperty('show')
  const html = await renderDocument({
    ...start,
    presentation: { ...presentation, ...mirror(), locale: 'sv' },
  })
  expect(html).not.toContain('class="continue"')
  expect(html).toContain('class="grid-apart"')
  expect(html.indexOf('Zebra')).toBeLessThan(html.indexOf('Älg'))
  const english = await renderDocument({
    ...start,
    presentation: { ...presentation, locale: 'en' },
  })
  expect(english.indexOf('Älg')).toBeLessThan(english.indexOf('Zebra'))

  await act(async () => {
    await userEvent.click(page.getByRole('button', { name: 'View' }))
  })
  await act(async () => {
    await page
      .getByRole('combobox', { name: 'Continue strip' })
      .selectOptions('covers')
  })
  expect(host.querySelector('.continue')).not.toBeNull()
  expect(mirror().continueStrip).toBe('covers')
  await act(async () => {
    await userEvent.click(
      page.getByRole('checkbox', { name: 'Show full grid titles' }),
    )
  })
  expect(mirror().showFullGridTitles).toBe(true)
  await act(async () => {
    await userEvent.click(page.getByRole('button', { name: 'Reset' }))
  })
  expect(mirror()).toMatchObject({
    coverSize: 144,
    seriesAndBooks: 'together',
    showFullGridTitles: false,
  })
})

it('keeps_the_narrow_layout_on_hydration', async () => {
  const title =
    'Älg on a long journey over the mountains and across the sea to a faraway lighthouse'
  const ordered = {
    ...start,
    grid: {
      ...start.grid,
      series: [{ ...start.grid.series[0], title }, start.grid.series[1]],
    },
    presentation: { ...presentation, showFullGridTitles: true },
    titleOrder: ['series:1', 'series:2'],
  }
  serveReads(undefined, { ...start, grid: ordered.grid })
  const previous = window.location.href
  const size = [window.innerWidth, window.innerHeight] as const
  onTestFinished(() => page.viewport(...size))
  onTestFinished(() => {
    history.replaceState(null, '', previous)
    localStorage.removeItem(BROWSE_KEY)
  })
  history.replaceState(null, '', '/')
  localStorage.setItem(BROWSE_KEY, JSON.stringify(ordered.presentation))
  await page.viewport(390, 820)
  const root = document.createElement('div')
  root.id = 'root'
  root.setAttribute('data-protected-document', '')
  root.innerHTML = await renderDocument(ordered)
  document.body.append(root)
  onTestFinished(() => root.remove())
  await document.fonts.ready
  const list = root.querySelector('.continue > ul')!
  const card = list.firstElementChild!
  const grid = root.querySelector('.grid > li')!
  const caption = grid.querySelector('.title')!
  expect(caption.textContent).toBe(title)
  expect(grid.parentElement?.getAttribute('data-full-titles')).toBe('')
  const twoLines = () =>
    2 * Number.parseFloat(getComputedStyle(caption).lineHeight)
  const captionHeight = caption.getBoundingClientRect().height
  expect(captionHeight).toBeGreaterThan(twoLines())
  expect(root.querySelector('.library')?.hasAttribute('style')).toBe(false)
  const width = card.getBoundingClientRect().width
  expect(width).toBeGreaterThan(104)
  expect(width).toBeCloseTo(grid.getBoundingClientRect().width, 0)
  const seal = root.querySelector('.wordmark .seal')
  expect(seal?.textContent).toBe('対訳')
  const client = await act(() => hydrateDocument(root, ordered))
  try {
    await land()
    expect(root.querySelector('.continue > ul')).toBe(list)
    expect(list.firstElementChild).toBe(card)
    expect(root.querySelector('.grid > li')).toBe(grid)
    expect(grid.querySelector('.title')).toBe(caption)
    expect(grid.parentElement?.getAttribute('data-full-titles')).toBe('')
    expect(caption.getBoundingClientRect().height).toBeGreaterThan(twoLines())
    expect(caption.getBoundingClientRect().height).toBeCloseTo(captionHeight, 0)
    expect(card.getBoundingClientRect().width).toBeCloseTo(width, 0)
    expect(root.querySelector('.wordmark .seal')).toBe(seal)
  } finally {
    await act(() => client.unmount())
  }
})

it('recovers a failed cover and keeps a loaded one-pixel cover on hydration', async () => {
  const missing = '/document-hydration-missing-cover.png'
  const pixel = '/document-hydration-one-pixel-cover.png'
  const png =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII='
  const run = 'document-hydration-covers'
  const pending = `/served-image.svg?run=${run}&image=1&width=96&height=144`
  await servedImages.serve(run, [1])
  onTestFinished(() => servedImages.stop(run))
  const session = cdp()
  const answerCover = ({
    requestId,
    request,
  }: {
    requestId: string
    request: { url: string }
  }) =>
    session.send('Fetch.fulfillRequest', {
      requestId,
      ...(new URL(request.url).pathname === pixel
        ? {
            responseCode: 200,
            responseHeaders: [{ name: 'Content-Type', value: 'image/png' }],
            body: png,
          }
        : { responseCode: 404 }),
    })
  onTestFinished(
    await intercept(
      [missing, pixel].map((path) => `*${path}*`),
      answerCover,
    ),
  )

  const seed = {
    ...start,
    grid: {
      series: [
        {
          ...seriesCard(1),
          title: 'Finding Time Again',
          author: 'Marcel Proust',
          cover: missing,
        },
        { ...seriesCard(2), cover: pending },
        { ...seriesCard(3), cover: pixel },
      ],
      unfiled: [],
    },
    home: { continuing: [], read: [], added: [] },
    presentation: { ...presentation, continueStrip: 'off' as const },
  }
  serveReads(undefined, seed)
  const previous = location.href
  const previousPrefs = localStorage.getItem(BROWSE_KEY)
  const size = [window.innerWidth, window.innerHeight] as const
  onTestFinished(() => page.viewport(...size))
  await page.viewport(1280, 800)
  history.replaceState(null, '', '/')
  localStorage.setItem(BROWSE_KEY, JSON.stringify(seed.presentation))
  onTestFinished(() => {
    history.replaceState(null, '', previous)
    if (previousPrefs === null) localStorage.removeItem(BROWSE_KEY)
    else localStorage.setItem(BROWSE_KEY, previousPrefs)
  })
  const root = document.createElement('div')
  root.innerHTML = await renderDocument(seed)
  const broken = root.querySelector<HTMLImageElement>(
    'a[href="/series/1"] img',
  )!
  const waiting = root.querySelector<HTMLImageElement>(
    'a[href="/series/2"] img',
  )!
  const tiny = root.querySelector<HTMLImageElement>('a[href="/series/3"] img')!
  const error = new Promise<Event>((resolve) => {
    broken.addEventListener('error', resolve, { once: true })
  })
  const load = new Promise<Event>((resolve) => {
    tiny.addEventListener('load', resolve, { once: true })
  })
  document.body.append(root)
  onTestFinished(() => root.remove())
  expect((await error).isTrusted).toBe(true)
  expect(broken.complete).toBe(true)
  expect(broken.naturalWidth).toBe(0)
  expect((await load).isTrusted).toBe(true)
  expect(tiny.complete).toBe(true)
  expect(tiny.naturalWidth).toBe(0)
  await expect(tiny.decode()).resolves.toBeUndefined()
  await expect.poll(() => servedImages.asked(run), ASKED_WITHIN).toContain(1)
  expect(waiting.complete).toBe(false)

  const client = await act(() => hydrateDocument(root, seed))
  try {
    const tile = root.querySelector('a[href="/series/1"]')!
    await settleUntil(
      'the pre-hydration failure shows a jacket',
      () => tile.querySelector('.cover-missing') !== null,
      2000,
    )
    expect(tile.querySelector('img')).toBeNull()
    expect(tile.querySelector('.cover-missing-title')?.textContent).toBe(
      'Finding Time Again',
    )
    expect(tile.querySelector('.cover-missing-author')?.textContent).toBe(
      'Marcel Proust',
    )
    expect(root.querySelector('a[href="/series/2"] img')).toBe(waiting)
    await servedImages.release(run, 1)
    await expect.poll(() => waiting.naturalWidth).toBeGreaterThan(0)
    expect(root.querySelector('a[href="/series/2"] img')).toBe(waiting)
    expect(root.querySelector('a[href="/series/3"] img')).toBe(tiny)
  } finally {
    await act(() => client.unmount())
  }
})

it('keeps_the_first_paint_catalog_address_and_copies_the_live_origin', async () => {
  const previous = location.href
  history.replaceState(null, '', '/account')
  onTestFinished(() => history.replaceState(null, '', previous))
  const writeText = vi.fn(async (_text: string) => {})
  clipboardContext(true, { writeText })
  const seed = {
    version: start.version,
    page: 'account' as const,
    url: '/account',
    account: start.account,
    status: start.status,
    about: start.about,
    presentation,
    catalogOrigin: 'https://public.example:8443',
    keys: [],
    sessions: [],
    arrangement: { revision: 0, items: start.status.arrangement },
  }
  const root = document.createElement('div')
  root.innerHTML = await renderDocument(seed)
  document.body.append(root)
  onTestFinished(() => root.remove())
  const address = root.querySelector('.catalog-address-text')
  expect(address?.textContent).toBe(
    'https://public.example:8443/opds/v1.2/catalog',
  )
  expect(
    root.querySelector('.catalog-address button')?.hasAttribute('disabled'),
  ).toBe(true)
  const client = await act(() => hydrateDocument(root, seed))
  try {
    await land()
    expect(root.querySelector('.catalog-address-text')).toBe(address)
    expect(address?.textContent).toBe(
      'https://public.example:8443/opds/v1.2/catalog',
    )
    await act(async () => {
      await userEvent.click(page.getByRole('button', { name: 'Copy address' }))
    })
    expect(writeText).toHaveBeenCalledExactlyOnceWith(
      `${location.origin}/opds/v1.2/catalog`,
    )
  } finally {
    await act(() => client.unmount())
  }
})

it('holds_account_forms_until_their_submit_handlers_are_attached', async () => {
  const previous = location.href
  history.replaceState(null, '', '/account')
  onTestFinished(() => history.replaceState(null, '', previous))
  const seed = {
    ...start,
    page: 'account' as const,
    url: '/account',
    catalogOrigin: location.origin,
    keys: [],
    sessions: [],
    arrangement: {
      revision: 3,
      items: [{ kind: 'group' as const, id: 1, name: 'Shelf', libraries: [1] }],
    },
  }
  const ARRANGEMENT = '/api/me/library-arrangement'
  const writes: [string, string | undefined, BodyInit | null | undefined][] = []
  vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
    if (init?.method === 'POST' || init?.method === 'PUT') {
      writes.push([url, init.method, init.body])
      if (url === ARRANGEMENT)
        return Response.json({
          revision: 4,
          items: [
            ...seed.arrangement.items,
            { kind: 'group', id: 2, name: 'Later', libraries: [] },
          ],
        })
      return Response.json({ secret: 'synthetic-key' })
    }
    if (url === '/api/library/status') return Response.json(seed.status)
    if (url === '/api/about') return Response.json(seed.about)
    return Response.json([])
  })
  const root = document.createElement('div')
  root.innerHTML = await renderDocument(seed)
  document.body.append(root)
  onTestFinished(() => root.remove())
  const password = root.querySelector<HTMLInputElement>(
    '[aria-label="Current password"]',
  )!
  const key = root.querySelector<HTMLInputElement>('[aria-label="New key"]')!
  const group = root.querySelector<HTMLInputElement>(
    '[aria-label="New group name"]',
  )!
  const rename = root.querySelector<HTMLInputElement>(
    '[aria-label="Rename Shelf"]',
  )!
  const passwordSubmit = password.form!.querySelector<HTMLButtonElement>(
    'button[type="submit"]',
  )!
  const keySubmit = key.form!.querySelector<HTMLButtonElement>(
    'button[type="submit"]',
  )!
  const groupSubmit = group.form!.querySelector<HTMLButtonElement>(
    'button[type="submit"]',
  )!
  let nativeSubmits = 0
  const intercept = (event: Event) => {
    nativeSubmits += 1
    event.preventDefault()
  }
  root.addEventListener('submit', intercept)
  password.focus()
  await userEvent.keyboard('before hydration{Enter}')
  for (const box of [key, group, rename]) {
    box.focus()
    await userEvent.keyboard('before hydration{Enter}')
  }
  passwordSubmit.click()
  keySubmit.click()
  groupSubmit.click()
  root.removeEventListener('submit', intercept)
  expect(nativeSubmits).toBe(0)
  expect(password.value).toBe('')
  expect(key.value).toBe('')
  expect(group.value).toBe('')
  expect(rename.value).toBe('Shelf')

  const client = await act(() => hydrateDocument(root, seed))
  try {
    await land()
    expect(root.querySelector('[aria-label="New key"]')).toBe(key)
    expect(root.querySelector('[aria-label="Current password"]')).toBe(password)
    expect(root.querySelector('[aria-label="New group name"]')).toBe(group)
    expect(root.querySelector('[aria-label="Rename Shelf"]')).toBe(rename)
    expect(rename.readOnly).toBe(false)
    await act(async () => {
      await page.getByRole('textbox', { name: 'New key' }).fill('Test device')
      await userEvent.keyboard('{Enter}')
    })
    await expect.element(page.getByText('synthetic-key')).toBeVisible()
    await act(async () => {
      await page.getByLabelText('Current password').fill('old password')
      await page
        .getByLabelText('New password', { exact: true })
        .fill('new password')
      await page.getByLabelText('Confirm password').fill('new password')
      await userEvent.click(
        page.getByRole('button', { name: 'Change password' }),
      )
    })
    await act(async () => {
      await page.getByRole('textbox', { name: 'New group name' }).fill('Later')
      await userEvent.keyboard('{Enter}')
    })
    await expect
      .element(page.getByRole('textbox', { name: 'Rename Later' }))
      .toBeVisible()
    expect(writes).toEqual([
      ['/api/keys', 'POST', JSON.stringify({ name: 'Test device' })],
      [
        '/api/password',
        'PUT',
        JSON.stringify({ current: 'old password', next: 'new password' }),
      ],
      [
        ARRANGEMENT,
        'PUT',
        JSON.stringify({
          base: 3,
          items: [
            ...seed.arrangement.items,
            { kind: 'group', name: 'Later', libraries: [] },
          ],
        }),
      ],
    ])
  } finally {
    await act(() => client.unmount())
  }
})

it('keeps_the_configuration_libraries_table_on_hydration', async () => {
  const previous = location.href
  history.replaceState(null, '', '/config/libraries')
  onTestFinished(() => history.replaceState(null, '', previous))
  const seed = {
    version: start.version,
    url: '/config/libraries',
    page: 'configLibraries' as const,
    account: { ...start.account, admin: true },
    status: start.status,
    about: start.about,
    presentation,
    openProposals,
    libraries: [waitingLibrary],
    scans: waitingLibraryScan,
  }
  const reads = vi.fn(async (url: string) => {
    if (url === '/api/library/scans') return Response.json(seed.scans)
    return new Response(null, { status: 500 })
  })
  vi.stubGlobal('fetch', reads)
  const root = document.createElement('div')
  root.innerHTML = await renderDocument(seed)
  document.body.append(root)
  onTestFinished(() => root.remove())
  const table = root.querySelector('table.config-table')
  expect(table?.textContent).toContain('Waiting for another job')
  const client = await act(() => hydrateDocument(root, seed))
  try {
    await land()
    expect(root.querySelector('table.config-table')).toBe(table)
    const urls = reads.mock.calls.map(([url]) => url)
    expect(urls).toContain('/api/library/scans')
    expect(urls).not.toContain('/api/library/libraries')
    expect(urls).not.toContain('/api/library/status')
    expect(urls.some((url) => url.startsWith('/api/library/proposals'))).toBe(
      false,
    )
  } finally {
    await act(() => client.unmount())
  }
})

/** View's reading direction, the one read a series' document does not seed. */
const DIRECTIONS = '/api/me/reading-direction'

/** A server that refuses every read, and the address of each, in order. */
const refusedReads = () => {
  const asked: string[] = []
  vi.stubGlobal('fetch', async (url: string) => {
    asked.push(url)
    return new Response(null, { status: 500 })
  })
  return asked
}

it('updates_v2_display_cookie_when_series_layout_or_edition_selector_changes', async () => {
  const asked = refusedReads()
  const root = await mountDocument(seriesSeed)
  const client = await act(() => hydrateDocument(root, seriesSeed))
  try {
    await land()
    expect(root.querySelector('ul.volumes')).not.toBeNull()
    expect(root.querySelector('.edition-selector')).not.toBeNull()
    await act(async () => {
      await userEvent.click(page.getByRole('button', { name: 'View' }))
    })
    await act(async () => {
      await userEvent.click(
        page.getByRole('checkbox', { name: 'Edition selector' }),
      )
    })
    expect(root.querySelector('.edition-selector')).toBeNull()
    expect(mirror()).toMatchObject({
      version: 2,
      origin: window.location.origin,
      layout: 'grid',
      editionSelector: false,
    })
    await act(async () => {
      await page
        .getByRole('combobox', { name: 'Layout' })
        .selectOptions('table')
    })
    expect(root.querySelector('table.editions')).not.toBeNull()
    expect(mirror()).toMatchObject({
      version: 2,
      origin: window.location.origin,
      layout: 'table',
      editionSelector: false,
    })
    // Layout mounts the View menu anew, and its field reads as it arrives.
    expect(asked).toEqual([DIRECTIONS, DIRECTIONS])
  } finally {
    await act(() => client.unmount())
  }
})

it.each([
  { layout: 'grid' as const, bodySelector: 'ul.volumes' },
  { layout: 'table' as const, bodySelector: 'table.editions' },
])(
  'hydrates_series_without_cls_when_back_reconciles ($layout)',
  async ({ layout, bodySelector }) => {
    const seed: Extract<DocumentStart, { page: 'series' }> = {
      ...seriesSeed,
      presentation: { ...presentation, layout },
    }
    const asked = refusedReads()
    const errors = vi.spyOn(console, 'error')
    onTestFinished(() => errors.mockRestore())
    const root = await mountDocument(seed, { idx: 2 })
    const back = root.querySelector('.page-back')
    const heading = root.querySelector('h1')
    const body = root.querySelector(bodySelector)
    expect(back?.textContent).toBe('Library')
    expect(body).not.toBeNull()
    let client: Awaited<ReturnType<typeof hydrateDocument>> | undefined
    let hydrated = false
    try {
      const run = await whileSettling({
        label: `series-${layout}-hydration`,
        read: () => ({
          hydrated,
          backText: root.querySelector('.page-back')?.textContent,
        }),
        action: async () => {
          client = await hydrateDocument(root, seed)
          hydrated = true
        },
        settled: (latest) => latest.hydrated && latest.backText === 'Back',
      })
      expectNoLayoutShift(run, 0.001)
      expect(root.querySelector('.page-back')).toBe(back)
      expect(root.querySelector('h1')).toBe(heading)
      expect(root.querySelector(bodySelector)).toBe(body)
      expect(asked).toEqual([DIRECTIONS])
      expect(errors).not.toHaveBeenCalled()
    } finally {
      if (client) await act(() => client!.unmount())
    }
  },
)

it('hydrates_about_under_secure_clipboard_without_cls', async () => {
  const writeText = vi.fn(async (_text: string) => {})
  clipboardContext(true, { writeText })
  const seed: Extract<DocumentStart, { page: 'about' }> = {
    version: 1,
    page: 'about',
    url: '/about',
    account: start.account,
    status: start.status,
    about: start.about,
    presentation,
    catalogOrigin: window.location.origin,
  }
  const reads = vi.fn(async () => new Response(null, { status: 500 }))
  vi.stubGlobal('fetch', reads)
  const errors = vi.spyOn(console, 'error')
  onTestFinished(() => errors.mockRestore())
  const root = await mountDocument(seed)
  const about = root.querySelector('.about')
  const address = root.querySelector('.catalog-address-text')
  expect(
    root.querySelector('.catalog-address button')?.hasAttribute('disabled'),
  ).toBe(true)
  let client: Awaited<ReturnType<typeof hydrateDocument>> | undefined
  let hydrated = false
  try {
    const run = await whileSettling({
      label: 'about-hydration',
      read: () => {
        const button = root.querySelector<HTMLButtonElement>(
          '.catalog-address button',
        )
        return {
          hydrated,
          enabled: button !== null && !button.disabled,
        }
      },
      action: async () => {
        client = await hydrateDocument(root, seed)
        hydrated = true
      },
      settled: (latest) => latest.hydrated && latest.enabled,
    })
    expectNoLayoutShift(run, 0.001)
    expect(root.querySelector('.about')).toBe(about)
    expect(root.querySelector('.catalog-address-text')).toBe(address)
    expect(reads).not.toHaveBeenCalled()
    expect(errors).not.toHaveBeenCalled()
  } finally {
    if (client) await act(() => client!.unmount())
  }
})

it('hydrates_proposals_without_cls_or_duplicate_reads', async () => {
  let scansDone = false
  const reads = vi.fn(async (url: string) =>
    url === '/api/library/scans'
      ? trackedJson({ ended: 0, libraries: [] }, () => {
          scansDone = true
        })
      : new Response(null, { status: 500 }),
  )
  vi.stubGlobal('fetch', reads)
  const errors = vi.spyOn(console, 'error')
  onTestFinished(() => errors.mockRestore())
  const root = await mountDocument(proposalsSeed)
  const container = root.querySelector('.proposals')
  const heading = root.querySelector('h1')
  expect(container?.textContent).toContain('Blue Sky EN')
  let client: Awaited<ReturnType<typeof hydrateDocument>> | undefined
  let hydrated = false
  try {
    const run = await whileSettling({
      label: 'proposals-hydration',
      read: () => ({ hydrated, scansDone }),
      action: async () => {
        client = await hydrateDocument(root, proposalsSeed)
        hydrated = true
      },
      settled: (latest) => latest.hydrated && latest.scansDone,
    })
    expectNoLayoutShift(run, 0.001)
    expect(root.querySelector('.proposals')).toBe(container)
    expect(root.querySelector('h1')).toBe(heading)
    expect(new Set(reads.mock.calls.map(([url]) => url))).toEqual(
      new Set(['/api/library/scans']),
    )
    expect(errors).not.toHaveBeenCalled()
  } finally {
    if (client) await act(() => client!.unmount())
  }
})

it('hydrates_config_rules_without_cls_or_seeded_get_reads', async () => {
  let scansDone = false
  let previewDone = false
  let deriveDone = false
  const reads = vi.fn(async (url: string, init?: RequestInit) => {
    if (url === '/api/library/rules/preview' && init?.method === 'POST') {
      return trackedJson(emptyPreview, () => {
        previewDone = true
      })
    }
    if (url === '/api/library/derive') {
      return trackedJson({ derive_running: false, job_held: false }, () => {
        deriveDone = true
      })
    }
    if (url === '/api/library/scans') {
      return trackedJson({ ended: 0, libraries: [] }, () => {
        scansDone = true
      })
    }
    return new Response(null, { status: 500 })
  })
  vi.stubGlobal('fetch', reads)
  const errors = vi.spyOn(console, 'error')
  onTestFinished(() => errors.mockRestore())
  const root = await mountDocument(configRulesSeed)
  const editor = root.querySelector('.rule-editor')
  const actions = root.querySelector('.editor-actions')
  expect(editor?.textContent).toContain('Primary shelf rule')
  let client: Awaited<ReturnType<typeof hydrateDocument>> | undefined
  let hydrated = false
  try {
    const run = await whileSettling({
      label: 'config-rules-hydration',
      read: () => ({
        hydrated,
        scansDone,
        previewDone,
        deriveDone,
        previewCommitted:
          root.querySelector('.preview-body ul.impact') !== null,
      }),
      action: async () => {
        client = await hydrateDocument(root, configRulesSeed)
        hydrated = true
      },
      settled: (latest) =>
        latest.hydrated &&
        latest.scansDone &&
        latest.previewDone &&
        latest.deriveDone &&
        latest.previewCommitted,
    })
    expectNoLayoutShift(run, 0.001)
    expect(root.querySelector('.rule-editor')).toBe(editor)
    expect(root.querySelector('.editor-actions')).toBe(actions)
    const calls = reads.mock.calls.map(([url, init]) => ({
      url,
      method: init?.method ?? 'GET',
    }))
    expect(calls.filter((call) => call.method !== 'GET')).toEqual([
      { url: '/api/library/rules/preview', method: 'POST' },
    ])
    expect(
      new Set(
        calls.filter((call) => call.method === 'GET').map((call) => call.url),
      ),
    ).toEqual(new Set(['/api/library/scans', '/api/library/derive']))
    expect(errors).not.toHaveBeenCalled()
  } finally {
    if (client) await act(() => client!.unmount())
  }
})

it('hydrates_config_users_without_cls_or_duplicate_reads', async () => {
  let scansDone = false
  const reads = vi.fn(async (url: string) =>
    url === '/api/library/scans'
      ? trackedJson({ ended: 0, libraries: [] }, () => {
          scansDone = true
        })
      : new Response(null, { status: 500 }),
  )
  vi.stubGlobal('fetch', reads)
  const errors = vi.spyOn(console, 'error')
  onTestFinished(() => errors.mockRestore())
  const root = await mountDocument(configUsersSeed)
  const table = root.querySelector('table.config-table')
  expect(table?.textContent).toContain('reader-one')
  let client: Awaited<ReturnType<typeof hydrateDocument>> | undefined
  let hydrated = false
  try {
    const run = await whileSettling({
      label: 'config-users-hydration',
      read: () => ({ hydrated, scansDone }),
      action: async () => {
        client = await hydrateDocument(root, configUsersSeed)
        hydrated = true
      },
      settled: (latest) => latest.hydrated && latest.scansDone,
    })
    expectNoLayoutShift(run, 0.001)
    expect(root.querySelector('table.config-table')).toBe(table)
    expect(new Set(reads.mock.calls.map(([url]) => url))).toEqual(
      new Set(['/api/library/scans']),
    )
    expect(errors).not.toHaveBeenCalled()
  } finally {
    if (client) await act(() => client!.unmount())
  }
})

it('hydrates_config_backup_without_cls_or_duplicate_reads', async () => {
  let scansDone = false
  const reads = vi.fn(async (url: string) =>
    url === '/api/library/scans'
      ? trackedJson({ ended: 0, libraries: [] }, () => {
          scansDone = true
        })
      : new Response(null, { status: 500 }),
  )
  vi.stubGlobal('fetch', reads)
  const errors = vi.spyOn(console, 'error')
  onTestFinished(() => errors.mockRestore())
  const root = await mountDocument(configBackupSeed)
  const backup = root.querySelector('.backup')
  const rows = root.querySelector('.backup-rows')
  expect(rows?.textContent).toContain('taiyaku-20261218T120000Z.db')
  let client: Awaited<ReturnType<typeof hydrateDocument>> | undefined
  let hydrated = false
  try {
    const run = await whileSettling({
      label: 'config-backup-hydration',
      read: () => ({ hydrated, scansDone }),
      action: async () => {
        client = await hydrateDocument(root, configBackupSeed)
        hydrated = true
      },
      settled: (latest) => latest.hydrated && latest.scansDone,
    })
    expectNoLayoutShift(run, 0.001)
    expect(root.querySelector('.backup')).toBe(backup)
    expect(root.querySelector('.backup-rows')).toBe(rows)
    expect(new Set(reads.mock.calls.map(([url]) => url))).toEqual(
      new Set(['/api/library/scans']),
    )
    expect(errors).not.toHaveBeenCalled()
  } finally {
    if (client) await act(() => client!.unmount())
  }
})

it('hydrates_config_split_editions_without_cls_or_duplicate_reads', async () => {
  let scansDone = false
  const reads = vi.fn(async (url: string) =>
    url === '/api/library/scans'
      ? trackedJson({ ended: 0, libraries: [] }, () => {
          scansDone = true
        })
      : new Response(null, { status: 500 }),
  )
  vi.stubGlobal('fetch', reads)
  const errors = vi.spyOn(console, 'error')
  onTestFinished(() => errors.mockRestore())
  const root = await mountDocument(configSplitEditionsSeed)
  const section = root.querySelector('.split-editions')
  const table = root.querySelector('table.config-table')
  expect(table?.textContent).toContain('Blue Sky Vol. 1')
  let client: Awaited<ReturnType<typeof hydrateDocument>> | undefined
  let hydrated = false
  try {
    const run = await whileSettling({
      label: 'config-split-editions-hydration',
      read: () => ({ hydrated, scansDone }),
      action: async () => {
        client = await hydrateDocument(root, configSplitEditionsSeed)
        hydrated = true
      },
      settled: (latest) => latest.hydrated && latest.scansDone,
    })
    expectNoLayoutShift(run, 0.001)
    expect(root.querySelector('.split-editions')).toBe(section)
    expect(root.querySelector('table.config-table')).toBe(table)
    expect(new Set(reads.mock.calls.map(([url]) => url))).toEqual(
      new Set(['/api/library/scans']),
    )
    expect(errors).not.toHaveBeenCalled()
  } finally {
    if (client) await act(() => client!.unmount())
  }
})
