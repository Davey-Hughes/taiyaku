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
import { waitingLibrary, waitingLibraryScan } from './support/libraries'
import { servedImages } from './support/servedImages'

const presentation = {
  coverSize: 104,
  panel: 'button',
  seriesAndBooks: 'apart',
  continueStrip: true,
  alwaysShowAligned: false,
  showFullGridTitles: false,
  theme: 'system',
  locale: 'sv',
} as const

const start = {
  version: 1,
  url: '/',
  page: 'library',
  library: null,
  account: {
    user_id: 1,
    admin: false,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  },
  status: {
    libraries: [{ id: 1, name: 'Manga', scanned: true }],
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
    version: 1,
    origin: window.location.origin,
    coverSize: 104,
    continueStrip: false,
    seriesAndBooks: 'apart',
    showFullGridTitles: false,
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
    await userEvent.click(
      page.getByRole('checkbox', { name: 'Continue strip' }),
    )
  })
  expect(host.querySelector('.continue')).not.toBeNull()
  expect(mirror().continueStrip).toBe(true)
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
  await session.send('Fetch.disable')
  session.on('Fetch.requestPaused', answerCover)
  onTestFinished(async () => {
    session.off('Fetch.requestPaused', answerCover)
    await session.send('Fetch.disable')
  })
  await session.send('Fetch.enable', {
    patterns: [missing, pixel].map((path) => ({ urlPattern: `*${path}*` })),
  })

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
    presentation: { ...presentation, continueStrip: false },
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
  await expect.poll(() => servedImages.asked(run)).toContain(1)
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
  }
  const writes: [string, string | undefined, BodyInit | null | undefined][] = []
  vi.stubGlobal('fetch', async (url: string, init?: RequestInit) => {
    if (init?.method === 'POST' || init?.method === 'PUT') {
      writes.push([url, init.method, init.body])
      return Response.json({ secret: 'synthetic-key' })
    }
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
  const passwordSubmit = password.form!.querySelector<HTMLButtonElement>(
    'button[type="submit"]',
  )!
  const keySubmit = key.form!.querySelector<HTMLButtonElement>(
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
  key.focus()
  await userEvent.keyboard('before hydration{Enter}')
  passwordSubmit.click()
  keySubmit.click()
  root.removeEventListener('submit', intercept)
  expect(nativeSubmits).toBe(0)
  expect(password.value).toBe('')
  expect(key.value).toBe('')

  const client = await act(() => hydrateDocument(root, seed))
  try {
    await land()
    expect(root.querySelector('[aria-label="New key"]')).toBe(key)
    expect(root.querySelector('[aria-label="Current password"]')).toBe(password)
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
    expect(writes).toEqual([
      ['/api/keys', 'POST', JSON.stringify({ name: 'Test device' })],
      [
        '/api/password',
        'PUT',
        JSON.stringify({ current: 'old password', next: 'new password' }),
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
    libraries: [waitingLibrary],
    scans: waitingLibraryScan,
  }
  const reads = vi.fn(async (url: string) => {
    if (url === '/api/library/scans') return Response.json(seed.scans)
    if (url.startsWith('/api/library/proposals?')) {
      return Response.json({ proposals: [], counts: {} })
    }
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
  } finally {
    await act(() => client.unmount())
  }
})
