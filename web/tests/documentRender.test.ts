import { expect, it } from 'vitest'
import { type DocumentStart, prepareDocument } from '../src/documentStart'
import { gridRead } from '../src/pageReads'
import { entryOf } from '../src/reads'
import { renderDocument } from '../src/renderDocument'
import { ABOUT } from './support/about'
import { waitingLibrary, waitingLibraryScan } from './support/libraries'

const start: DocumentStart = {
  version: 1,
  page: 'library',
  url: '/?library=7&show=unread&sort=added',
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
    admin: true,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  },
  status: {
    libraries: [{ id: 7, name: 'Manga', scanned: true }],
    restricted: false,
  },
  about: ABOUT,
  grid: {
    series: [
      {
        id: 3,
        title: 'A <limited> edition',
        works: 1,
        editions: 1,
        aligned: 0,
        added: 3,
        unread: 1,
        cover: null,
      },
      {
        id: 4,
        title: 'Z new title',
        works: 1,
        editions: 1,
        aligned: 0,
        added: 4,
        unread: 1,
        cover: null,
      },
      {
        id: 5,
        title: 'Already read',
        works: 1,
        editions: 1,
        aligned: 0,
        added: 5,
        unread: 0,
        cover: null,
      },
    ],
    unfiled: [],
  },
  home: {
    continuing: [
      {
        id: 2,
        slug: 'next',
        title: 'Next up',
        volume: null,
        aligned: false,
        pages: 3,
        editions: [
          {
            key: 'en',
            label: 'English',
            members: 1,
            pages: 3,
            missing: 0,
            cover: null,
          },
        ],
        opens: 'en',
        unread: false,
      },
    ],
    added: [],
    read: [],
  },
}

it('renders_library_without_browser_globals', async () => {
  expect(typeof window).toBe('undefined')
  expect(typeof document).toBe('undefined')
  const html = await renderDocument(start)
  expect(html).toContain('<main id="content"')
  expect(html).toContain('/series/3?library=7')
  expect(html).toContain('A &lt;limited&gt; edition')
  expect(html).not.toContain('<limited>')
  expect(html.indexOf('Z new title')).toBeGreaterThan(-1)
  expect(html.indexOf('Z new title')).toBeLessThan(
    html.indexOf('A &lt;limited&gt; edition'),
  )
  expect(html).not.toContain('Already read')
  expect(html).toContain('Next up')
  expect(html).toContain('対訳')
  expect(html).toContain('5ee5159')
})

it('renders_the_account_route_without_browser_globals', async () => {
  expect(typeof window).toBe('undefined')
  const account = {
    version: start.version,
    url: '/account?from=direct',
    page: 'account',
    account: start.account,
    status: start.status,
    about: start.about,
    presentation: start.presentation,
    catalogOrigin: 'https://public.example:8443',
    keys: [
      { id: 5, name: 'Owner <tablet>', created: '2026-11-01', last_used: null },
    ],
    sessions: [
      {
        id: `document-${'a'.repeat(64)}`,
        created: '2026-11-01 09:12:18',
        last_seen: '2026-12-07 12:34:56',
        user_agent: 'First browser',
        ip: '192.0.2.1',
        current: true,
      },
    ],
  } as const
  const html = await renderDocument({
    ...account,
    keys: [...account.keys],
    sessions: [...account.sessions],
  })
  expect(html).toContain('Owner &lt;tablet&gt;')
  expect(html).toContain('First browser')
  expect(html).toContain('(this one)')
  expect(html).toContain('last seen 2026-12-07 12:34:56')
  expect(html).toContain('https://public.example:8443/opds/v1.2/catalog')
  expect(html).not.toContain(account.sessions[0].id)
  expect(html).not.toContain('class="secret"')
})

it('isolates_document_reads_and_scan_state', async () => {
  const empty: DocumentStart = {
    ...start,
    url: '/?library=7',
    status: {
      libraries: [{ id: 7, name: 'Reader library', scanned: false }],
      restricted: true,
    },
    account: { ...start.account, user_id: 2, admin: false },
    grid: { series: [], unfiled: [] },
    home: { continuing: [], added: [], read: [] },
  }
  const [admin, scanning, idle] = await Promise.all([
    renderDocument(start),
    renderDocument({
      ...empty,
      scans: { ended: 0, libraries: [{ id: 7, step: 'hashing' }] },
    }),
    renderDocument({ ...empty, scans: { ended: 1, libraries: [] } }),
  ])
  expect(admin).toContain('href="/config"')
  expect(admin).not.toContain('Reader library')
  expect(scanning).toContain('Reader library')
  expect(scanning).toContain('>Scanning</h2>')
  expect(scanning).not.toContain('href="/config"')
  expect(scanning).not.toContain('Next up')
  expect(idle).toContain('>Not read yet</h2>')
  expect(idle).not.toContain('>Scanning</h2>')
  expect(
    prepareDocument(start).get('/api/library/series?library=7')?.answer,
  ).toEqual(start.grid)
  expect(
    prepareDocument(empty).get('/api/library/series?library=7')?.answer,
  ).toEqual(empty.grid)
  const all = prepareDocument({ ...start, url: '/', library: null })
  expect(all.get('/api/library/series')?.answer).toEqual(start.grid)
  expect(all.get('/api/library/home')?.answer).toEqual(start.home)
  expect(entryOf(gridRead(7))).toBeUndefined()
})

it('renders_the_existing_configuration_table_and_scan_line', async () => {
  const seed = {
    version: start.version,
    url: '/config/libraries',
    page: 'configLibraries' as const,
    account: start.account,
    status: start.status,
    about: start.about,
    presentation: start.presentation,
    libraries: [waitingLibrary],
    scans: waitingLibraryScan,
  }
  const html = await renderDocument(seed)
  expect(html).toContain('<table class="config-table"')
  expect(html).toContain('Private &lt;Manga&gt;')
  expect(html).toContain('Waiting for another job')
  expect(html).not.toContain('/private/manga')
  expect(prepareDocument(seed).get('/api/library/libraries')?.answer).toEqual({
    libraries: seed.libraries,
  })
})
