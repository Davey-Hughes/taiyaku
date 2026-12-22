import { describe, expect, it } from 'vitest'
import {
  documentAnswers,
  type DocumentStart,
  isDocumentStart,
  prepareDocument,
} from '../src/documentStart'
import {
  ABOUT as ABOUT_READ,
  ACCEPTED_PROPOSALS,
  BACKUPS,
  gridRead,
  LIBRARIES,
  LIBRARY_STATUS,
  OPEN_PROPOSALS,
  ROOTS,
  RULES,
  seriesRead,
  SPLIT_EDITIONS,
  USERS,
} from '../src/pageReads'
import { entryOf } from '../src/reads'
import { renderDocument } from '../src/renderDocument'
import { ABOUT } from './support/about'
import { waitingLibrary, waitingLibraryScan } from './support/libraries'
import { topLevel } from './support/arrangement'

const start: DocumentStart = {
  version: 1,
  page: 'library',
  url: '/?library=7&show=unread&sort=added',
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
    admin: true,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  },
  status: {
    libraries: [{ id: 7, name: 'Manga', scanned: true }],
    arrangement: topLevel(7),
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

function partReadStart(
  presentation: Partial<DocumentStart['presentation']> = {},
) {
  return {
    ...start,
    url: '/?library=7',
    grid: {
      series: [
        {
          id: 6,
          title: 'Half read',
          works: 5,
          editions: 5,
          aligned: 0,
          added: 6,
          unread: 3,
          finished: 2,
          cover: null,
        },
      ],
      unfiled: [
        {
          id: 9,
          slug: 'a-lamp-alone',
          title: 'A Lamp Alone',
          volume: null,
          aligned: false,
          pages: 40,
          editions: [
            {
              key: 'en',
              label: 'English',
              members: 1,
              pages: 40,
              missing: 0,
              cover: null,
              book: true,
            },
          ],
          opens: 'en',
          unread: false,
          place: { page: 25, percent: 62 },
        },
      ],
    },
    home: {
      continuing: [
        {
          id: 8,
          slug: 'lamp-v04',
          title: 'A Lamp v04',
          volume: 4,
          aligned: false,
          pages: 40,
          editions: [
            {
              key: 'en',
              label: 'English',
              members: 1,
              pages: 40,
              missing: 0,
              cover: null,
              book: true,
            },
          ],
          opens: 'en',
          unread: false,
          place: { page: 25, percent: 62 },
        },
      ],
      added: [],
      read: [],
    },
    presentation: { ...start.presentation, ...presentation },
  }
}

it('renders_continue_progress_and_the_read_count_as_the_app_hydrates', async () => {
  const html = await renderDocument(partReadStart())
  expect(html).toContain(
    '<span class="meta"><span class="meta-volume">Vol. <span class="meta-number">4</span> · </span><span class="meta-place">62%</span></span>',
  )
  expect(html).toContain(
    '<span class="read-line" data-read="62" aria-hidden="true"></span>',
  )
  expect(html).toContain(
    '<span class="read-line" data-read="62" role="img" aria-label="62% read"></span>',
  )
  expect(html).toContain('5 volumes · 2 read')
  // The server's content security policy (no 'unsafe-inline' in style-src)
  // drops every style attribute from the first page.
  expect(html).not.toMatch(/\sstyle=/)
})

it('renders_a_part_read_library_without_its_lines_when_both_settings_are_off', async () => {
  const html = await renderDocument(
    partReadStart({ continueStrip: 'covers', readingProgress: false }),
  )
  expect(html).not.toContain('read-line')
  expect(html).not.toContain('meta-place')
  expect(html).toContain('Vol. <span class="meta-number">4</span>')
  expect(html).toContain('5 volumes')
  expect(html).not.toContain('5 volumes · 2 read')
  expect(html).not.toMatch(/\sstyle=/)
})

it('renders_a_part_read_series_page_with_no_style_attribute', async () => {
  const [volume] = seriesSeed.series.works
  const html = await renderDocument({
    ...seriesSeed,
    series: {
      ...seriesSeed.series,
      works: [{ ...volume, unread: false, place: { page: 9, percent: 45 } }],
    },
  })
  expect(html).toContain(
    '<span class="read-line" data-read="45" role="img" aria-label="45% read"></span>',
  )
  // As on the library's first page: a style attribute would be dropped.
  expect(html).not.toMatch(/\sstyle=/)
})

it('draws_a_group_the_presentation_collapses_for_the_seeds_account_closed', async () => {
  const seed = (collapsedGroups: Record<string, number[]>): DocumentStart => ({
    ...start,
    presentation: { ...start.presentation, collapsedGroups },
    status: {
      libraries: [
        { id: 7, name: 'Manga', scanned: true },
        { id: 8, name: 'Raw', scanned: true },
      ],
      arrangement: [
        { kind: 'library', id: 7 },
        { kind: 'group', id: 5, name: 'Shelf', libraries: [8] },
      ],
      restricted: false,
    },
  })
  const button = (html: string) =>
    /<button[^>]*aria-label="Shelf libraries"[^>]*>/.exec(html)?.[0]
  const closed = await renderDocument(seed({ 1: [5] }))
  expect(button(closed)).toContain('aria-expanded="false"')
  expect(closed).not.toContain('href="/?library=8')
  // Another account's slice is not this one's: account 1 sees it open.
  const open = await renderDocument(seed({ 2: [5] }))
  expect(button(open)).toContain('aria-expanded="true"')
  expect(open).toContain('href="/?library=8&amp;show=unread&amp;sort=added"')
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
    arrangement: {
      revision: 3,
      items: [{ kind: 'group', id: 2, name: 'Owner shelf', libraries: [7] }],
    },
  })
  // Libraries is drawn from the arrangement the first page carries.
  expect(html).toContain('aria-label="Move Owner shelf"')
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
      arrangement: topLevel(7),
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
  expect(entryOf(gridRead({ library: 7 }))).toBeUndefined()
})

it('keys_a_groups_document_reads_by_the_group', () => {
  const library = { ...start, url: '/?group=3', library: null, group: 3 }
  const series = {
    ...seriesSeed,
    seriesId: 12,
    url: '/series/12?group=3',
    library: null,
    group: 3,
  }
  expect(isDocumentStart(library)).toBe(true)
  expect(isDocumentStart(series)).toBe(true)
  expect(documentAnswers(library)).toEqual([
    [
      expect.objectContaining({ address: LIBRARY_STATUS.address }),
      start.status,
    ],
    [expect.objectContaining({ address: ABOUT_READ.address }), start.about],
    [
      expect.objectContaining({ address: '/api/library/series?group=3' }),
      start.grid,
    ],
    [
      expect.objectContaining({ address: '/api/library/home?group=3' }),
      start.home,
    ],
  ])
  expect(documentAnswers(series)).toEqual([
    [
      expect.objectContaining({ address: LIBRARY_STATUS.address }),
      start.status,
    ],
    [expect.objectContaining({ address: ABOUT_READ.address }), start.about],
    [
      expect.objectContaining({ address: '/api/library/series/12?group=3' }),
      seriesSeed.series,
    ],
  ])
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

const seriesSeed = {
  version: 1 as const,
  page: 'series' as const,
  url: '/series/3?library=7&edition=en',
  seriesId: 3,
  library: 7,
  group: null,
  account: start.account,
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  series: {
    series: {
      id: 3,
      title: 'Blue <Sky>',
      works: 1,
      editions: 2,
      aligned: 1,
      added: 3,
      unread: 1,
      cover: null,
      custom_cover: false,
      titles: [
        { title: 'Blue <Sky>', kind: 'english' as const, primary: true },
      ],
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

const decodedSlug = 'kabushikigaisha-magi-lumière-v01'
const encodedSlug = 'kabushikigaisha-magi-lumi%C3%A8re-v01'
const workCurationSeed: DocumentStart = {
  version: 1,
  page: 'workCuration',
  url: `/works/${encodedSlug}`,
  slug: decodedSlug,
  account: {
    ...start.account,
    asset_versions: {
      page: '4-j1',
      tile: '3-j1',
      jxl: '1',
      render_tags: { '.pdf': 'xdeadbeef', '.epub': 'xcafebabe' },
    },
  },
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  curation: {
    slug: decodedSlug,
    title: 'Magi <Lumiere> v01',
    volume: 1,
    volume_end: null,
    chapter_entry: false,
    between_volume: null,
    between_side: null,
    between_order: null,
    between_extra: false,
    between_end: null,
    series: { id: 12, title: 'Manga <Series>' },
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
            sha256: 'a'.repeat(64),
            path: '/manga/Magi/ch001.cbz',
            chapter_label: 'Chapter 1',
            pages: 22,
            start_page: 24,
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
  scans: waitingLibraryScan,
}

const proposalsSeed = {
  version: 1 as const,
  page: 'proposals' as const,
  url: '/proposals',
  account: start.account,
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  proposals: {
    proposals: [
      {
        id: 42,
        kind: 'edition-of',
        subject_id: 10,
        target_id: 3,
        score: 3,
        reason: 'Matches title and volume count',
        state: 'open',
        created_rule_id: null,
        subject_title: 'Blue Sky EN',
        target_title: 'Blue Sky',
      },
    ],
    counts: { 'edition-of': 1 },
  },
}

const aboutSeed = {
  version: 1 as const,
  page: 'about' as const,
  url: '/about',
  account: start.account,
  status: start.status,
  about: start.about,
  presentation: start.presentation,
  catalogOrigin: 'https://catalog.example:9443',
}

const configRulesSeed = {
  version: 1 as const,
  page: 'configRules' as const,
  url: '/config/rules',
  account: start.account,
  status: start.status,
  about: start.about,
  presentation: start.presentation,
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
        target_id: 3,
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

const configUsersSeed = {
  version: 1 as const,
  page: 'configUsers' as const,
  url: '/config/users',
  account: start.account,
  status: start.status,
  about: start.about,
  presentation: start.presentation,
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

const configBackupSeed = {
  version: 1 as const,
  page: 'configBackup' as const,
  url: '/config/backup',
  account: start.account,
  status: start.status,
  about: start.about,
  presentation: start.presentation,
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

const configSplitEditionsSeed = {
  version: 1 as const,
  page: 'configSplitEditions' as const,
  url: '/config/split-editions',
  account: start.account,
  status: start.status,
  about: start.about,
  presentation: start.presentation,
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

describe('all 11 SSR document routes', () => {
  it.each([
    {
      layout: 'grid' as const,
      library: 7,
      url: '/series/3?library=7&edition=en',
    },
    { layout: 'table' as const, library: null, url: '/series/3' },
  ])(
    'renders_series ($layout, library: $library)',
    async ({ layout, library, url }) => {
      const seed = {
        ...seriesSeed,
        url,
        library,
        presentation: { ...start.presentation, layout },
      }
      expect(isDocumentStart(seed)).toBe(true)
      const html = await renderDocument(seed)
      expect(html).toContain('Blue &lt;Sky&gt;')
      expect(html).toContain('Volume One')
      if (layout === 'grid') {
        expect(html).toContain('<ul class="volumes"')
      } else {
        expect(html).toContain('<table class="editions"')
        expect(html).not.toContain('<ul class="volumes"')
      }
      expect(html).not.toContain('role="progressbar"')
      expect(html).toMatch(/>Library</)
      expect(
        prepareDocument(seed).get(
          seriesRead(3, library == null ? undefined : { library }).address,
        )?.answer,
      ).toEqual(seed.series)
    },
  )

  it('renders_work_curation_without_browser_globals', async () => {
    expect(typeof window).toBe('undefined')
    expect(typeof document).toBe('undefined')
    expect(isDocumentStart(workCurationSeed)).toBe(true)
    const html = await renderDocument(workCurationSeed)
    expect(html).toContain('<div class="work-curation"')
    expect(html).toContain('Manga &lt;Series&gt;')
    expect(html).toContain('Volume 1')
    expect(html).toContain('Chapter 1')
    expect(html).toContain(
      `src="/api/library/copies/${'a'.repeat(64)}/thumb?v=${'a'.repeat(64)}-0-3-j1"`,
    )
    expect(html).toContain('loading="eager"')
    expect(html).not.toContain('decoding="async"')
    expect(html).toContain(
      `href="/read/${encodedSlug}?edition=raw&amp;page=24"`,
    )
    expect(html).toContain('Library')
    expect(
      prepareDocument(workCurationSeed).get(
        `/api/library/works/${encodedSlug}/curation`,
      )?.answer,
    ).toEqual(workCurationSeed.curation)
    expect(
      isDocumentStart({
        ...workCurationSeed,
        slug: 'a/b',
        url: '/works/a%2Fb?from=test',
        curation: { ...workCurationSeed.curation, slug: 'a/b' },
      }),
    ).toBe(true)
  })

  it('renders_proposals_immediately_without_duplicate_open_proposals_entry', async () => {
    const withCommon = {
      ...proposalsSeed,
      openProposals: { proposals: [], counts: { 'same-series': 9 } },
    }
    expect(isDocumentStart(withCommon)).toBe(true)
    const html = await renderDocument(withCommon)
    expect(html).toContain('Blue Sky EN')
    expect(html).not.toContain('0 open')
    expect(html).not.toContain('Loading…')
    expect(documentAnswers(withCommon).map(([read]) => read.address)).toEqual([
      LIBRARY_STATUS.address,
      ABOUT_READ.address,
      OPEN_PROPOSALS.address,
    ])
    const prepared = prepareDocument(withCommon)
    expect(prepared.size).toBe(3)
    expect(prepared.get(OPEN_PROPOSALS.address)?.answer).toEqual(
      proposalsSeed.proposals,
    )
  })

  it('renders_about_with_catalog_origin_without_location', async () => {
    expect(typeof window).toBe('undefined')
    expect(isDocumentStart(aboutSeed)).toBe(true)
    const html = await renderDocument(aboutSeed)
    expect(html).toMatch(
      /<code[^>]*class="catalog-address-text"[^>]*>https:\/\/catalog\.example:9443\/opds\/v1\.2\/catalog<\/code>/,
    )
    expect(html).toContain('5ee5159')
    expect(html).toContain(ABOUT.formats[0].name)
  })

  it('renders_config_rules_with_roots_accepted_marker_and_actions_above_preview', async () => {
    expect(isDocumentStart(configRulesSeed)).toBe(true)
    const html = await renderDocument(configRulesSeed)
    expect(html).toContain('Primary shelf rule')
    expect(html).toContain('from a proposal')
    expect(html).toContain(encodeURIComponent('/srv/manga'))
    const actionsAt = html.indexOf('class="editor-actions"')
    const previewAt = html.indexOf('Preview')
    expect(actionsAt).toBeGreaterThan(-1)
    expect(previewAt).toBeGreaterThan(actionsAt)
    const prepared = prepareDocument(configRulesSeed)
    expect(prepared.get(RULES.address)?.answer).toEqual(configRulesSeed.rules)
    expect(prepared.get(ROOTS.address)?.answer).toEqual(configRulesSeed.roots)
    expect(prepared.get(ACCEPTED_PROPOSALS.address)?.answer).toEqual(
      configRulesSeed.acceptedProposals,
    )
  })

  it('renders_config_users_with_users_and_libraries_seeded', async () => {
    expect(isDocumentStart(configUsersSeed)).toBe(true)
    const html = await renderDocument(configUsersSeed)
    expect(html).toContain('reader-one')
    const prepared = prepareDocument(configUsersSeed)
    expect(prepared.get(USERS.address)?.answer).toEqual(configUsersSeed.users)
    expect(prepared.get(LIBRARIES.address)?.answer).toEqual({
      libraries: configUsersSeed.libraries,
    })
  })

  it('renders_config_backup_with_backups_seeded', async () => {
    expect(isDocumentStart(configBackupSeed)).toBe(true)
    const html = await renderDocument(configBackupSeed)
    expect(html).toContain('taiyaku-20261218T120000Z.db')
    expect(
      prepareDocument(configBackupSeed).get(BACKUPS.address)?.answer,
    ).toEqual(configBackupSeed.backups)
  })

  it('renders_config_split_editions_with_editions_seeded', async () => {
    expect(isDocumentStart(configSplitEditionsSeed)).toBe(true)
    const html = await renderDocument(configSplitEditionsSeed)
    expect(html).toContain('Blue Sky Vol. 1')
    expect(
      prepareDocument(configSplitEditionsSeed).get(SPLIT_EDITIONS.address)
        ?.answer,
    ).toEqual(configSplitEditionsSeed.splitEditions)
  })

  it('seeds_open_proposals_badge_from_document_common', async () => {
    const openProposals = {
      proposals: proposalsSeed.proposals.proposals,
      counts: { 'edition-of': 3 },
    }
    const seed = {
      ...start,
      openProposals,
    }
    expect(isDocumentStart(seed)).toBe(true)
    const html = await renderDocument(seed)
    expect(html).toContain('aria-label="More, 3 open proposals"')
    expect(html).toContain(
      '<span class="account-name">More</span><span class="count">3</span>',
    )
    expect(prepareDocument(seed).get(OPEN_PROPOSALS.address)?.answer).toEqual(
      openProposals,
    )
  })

  it('rejects_malformed_seeds_for_every_route_and_optional_common_field', () => {
    const invalid: unknown[] = [
      { ...seriesSeed, url: '/series/4' },
      { ...seriesSeed, url: '/series/3/extra' },
      { ...seriesSeed, seriesId: 0, url: '/series/0' },
      { ...seriesSeed, seriesId: -1, url: '/series/-1' },
      { ...seriesSeed, seriesId: 1.5, url: '/series/1.5' },
      {
        ...seriesSeed,
        seriesId: Number.MAX_SAFE_INTEGER + 1,
        url: `/series/${Number.MAX_SAFE_INTEGER + 1}`,
      },
      { ...seriesSeed, library: 0 },
      { ...seriesSeed, library: -1 },
      { ...seriesSeed, group: 3 },
      { ...seriesSeed, library: null, group: '3' },
      { ...seriesSeed, library: null, group: 0 },
      { ...seriesSeed, library: null, group: undefined },
      { ...start, group: 3 },
      { ...start, library: null, group: '3' },
      { ...start, library: null, group: 1.5 },
      { ...start, library: null, group: undefined },
      { ...start, library: 0 },
      { ...start, library: '7' },
      { ...seriesSeed, series: null },
      { ...seriesSeed, series: { series: null, works: [] } },
      {
        ...seriesSeed,
        series: { series: seriesSeed.series.series, works: null },
      },
      {
        ...workCurationSeed,
        slug: 'a/b',
        url: '/works/a/b',
        curation: { ...workCurationSeed.curation, slug: 'a/b' },
      },
      { ...workCurationSeed, url: '/works/other-slug' },
      {
        ...workCurationSeed,
        curation: { ...workCurationSeed.curation, editions: null },
      },
      { ...proposalsSeed, url: '/proposals/extra' },
      { ...proposalsSeed, proposals: null },
      { ...proposalsSeed, proposals: { proposals: null, counts: {} } },
      { ...proposalsSeed, proposals: { proposals: [], counts: null } },
      { ...proposalsSeed, proposals: { proposals: [], counts: [] } },
      { ...aboutSeed, url: '/about/licence' },
      { ...aboutSeed, catalogOrigin: 123 },
      { ...configRulesSeed, url: '/config/rule' },
      { ...configRulesSeed, rules: { rules: null, complaints: [] } },
      { ...configRulesSeed, rules: { rules: [], complaints: null } },
      { ...configRulesSeed, roots: { roots: null } },
      {
        ...configRulesSeed,
        acceptedProposals: { proposals: [], counts: null },
      },
      { ...configUsersSeed, url: '/config/users/5' },
      { ...configUsersSeed, users: { users: null } },
      { ...configUsersSeed, libraries: null },
      { ...configBackupSeed, url: '/config/backups' },
      { ...configBackupSeed, backups: { backups: null } },
      { ...configSplitEditionsSeed, url: '/config/split' },
      { ...configSplitEditionsSeed, splitEditions: { editions: null } },
      { ...start, scans: null },
      { ...start, scans: { ended: '0', libraries: [] } },
      { ...start, scans: { ended: 0, libraries: null } },
      { ...start, openProposals: null },
      { ...start, openProposals: { proposals: null, counts: {} } },
      { ...start, openProposals: { proposals: [], counts: null } },
      { ...start, openProposals: { proposals: [], counts: [] } },
    ]
    for (const candidate of invalid) {
      expect(
        isDocumentStart(candidate as DocumentStart),
        JSON.stringify(candidate),
      ).toBe(false)
    }
    expect(
      isDocumentStart({
        version: 1,
        url: '/config/libraries',
        page: 'configLibraries',
        account: start.account,
        status: start.status,
        about: start.about,
        presentation: start.presentation,
        libraries: [waitingLibrary],
      }),
    ).toBe(true)
  })
})
