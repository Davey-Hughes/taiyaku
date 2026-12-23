import { act, useEffect } from 'react'
import { createRoot, type Root as ReactRoot } from 'react-dom/client'
import {
  Link,
  MemoryRouter,
  type NavigateFunction,
  useLocation,
  useNavigate,
} from 'react-router'
import {
  afterEach,
  beforeAll,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from 'vitest'
import { page } from 'vitest/browser'
import documentRoutes from '../../docs/contracts/document-routes.json'
import * as aboutApi from '../src/about'
import type { ApiKey, SessionRow } from '../src/api'
import * as arrangementApi from '../src/arrangement'
import type { Backup } from '../src/backup'
import * as backupApi from '../src/backup'
import type { Root } from '../src/config'
import * as configApi from '../src/config'
import * as copiesApi from '../src/copies'
import * as curationApi from '../src/curation'
import { GateContext } from '../src/gate'
import '../src/index.css'
import type { Library } from '../src/libraries'
import * as librariesApi from '../src/libraries'
import type {
  Grid,
  HomeLists,
  LibraryStatus,
  SeriesCard,
  WorkCard,
} from '../src/library'
import * as libraryApi from '../src/library'
import { AppRoutes } from '../src/Routes'
import type { Impact, Preview, Rule } from '../src/rules'
import * as rulesApi from '../src/rules'
import type { ScanFeed } from '../src/scanFeed'
import type { SplitEdition } from '../src/splitEditions'
import * as splitEditionsApi from '../src/splitEditions'
import type { User } from '../src/users'
import * as usersApi from '../src/users'
import type { WorkCuration as WorkCurationData } from '../src/workCuration'
import * as workCurationApi from '../src/workCuration'
import { ABOUT } from './support/about'
import { withoutAct } from './support/act'
import { deferred } from './support/async'
import { frames } from './support/motion'
import { serveFeed } from './support/scanFeed'
import { ASKED_WITHIN, servedImages } from './support/servedImages'
import {
  expectNoIntermediate,
  expectNoLayoutShift,
  observeLayoutShifts,
  whileSettling,
} from './support/steady'
import { holdTheClock, pass, WAIT_DRAWN_AFTER_MS } from './support/wait'
import { topLevel } from './support/arrangement'

/**
 * Parametric Chromium stability suite for every top-level shell route:
 * chunk-held grounds, fast and slow first visits (with held covers and
 * delayed rule previews), warm read-store revisits, and proposal filter swaps.
 */

const chunkGates = vi.hoisted(() => ({
  proposals: null as Promise<void> | null,
  account: null as Promise<void> | null,
  about: null as Promise<void> | null,
  licence: null as Promise<void> | null,
  config: null as Promise<void> | null,
  licenceTexts: null as Promise<void> | null,
}))

vi.mock('../src/Proposals', async (importOriginal) => {
  await chunkGates.proposals
  return importOriginal()
})
vi.mock('../src/Account', async (importOriginal) => {
  await chunkGates.account
  return importOriginal()
})
vi.mock('../src/About.tsx', async (importOriginal) => {
  await chunkGates.about
  return importOriginal()
})
vi.mock('../src/Licence', async (importOriginal) => {
  await chunkGates.licence
  return importOriginal()
})
vi.mock('../src/Config.tsx', async (importOriginal) => {
  await chunkGates.config
  return importOriginal()
})
vi.mock('../src/licenceTexts', async (importOriginal) => {
  await chunkGates.licenceTexts
  return importOriginal()
})

vi.mock('../src/library', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/library')>()),
  status: vi.fn(),
  home: vi.fn(),
  grid: vi.fn(),
  oneSeries: vi.fn(),
  search: vi.fn(),
}))
vi.mock('../src/about', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/about')>()),
  about: vi.fn(),
}))
vi.mock('../src/curation', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/curation')>()),
  listProposals: vi.fn(),
  proposalDetail: vi.fn(),
  resolution: vi.fn(),
  dismissProposal: vi.fn(),
  reopenProposal: vi.fn(),
}))
vi.mock('../src/api', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/api')>()),
  listKeys: vi.fn(),
  listSessions: vi.fn(),
  logout: vi.fn(),
}))
vi.mock('../src/arrangement', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/arrangement')>()),
  libraryArrangement: vi.fn(),
}))
vi.mock('../src/libraries', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/libraries')>()),
  listLibraries: vi.fn(),
  libraryScanStatus: vi.fn(),
  deriveStatus: vi.fn(),
}))
vi.mock('../src/rules', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/rules')>()),
  listRules: vi.fn(),
  previewRules: vi.fn(),
}))
vi.mock('../src/config', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/config')>()),
  listRoots: vi.fn(),
  scanStatus: vi.fn(),
}))
vi.mock('../src/users', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/users')>()),
  listUsers: vi.fn(),
}))
vi.mock('../src/backup', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/backup')>()),
  listBackups: vi.fn(),
}))
vi.mock('../src/splitEditions', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/splitEditions')>()),
  listSplitEditions: vi.fn(),
}))
vi.mock('../src/workCuration', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/workCuration')>()),
  fetchWorkCuration: vi.fn(),
}))
vi.mock('../src/copies', async (importOriginal) => ({
  ...(await importOriginal<typeof import('../src/copies')>()),
  copyThumb: vi.fn(),
}))

const ADMIN = {
  who: {
    user_id: 1,
    admin: true,
    can_download: true,
    can_stream: true,
    can_stamp: false,
  },
  signOut: () => {},
}

const IDLE_FEED: ScanFeed = {
  ended: 0,
  libraries: [],
  proposal_update: {
    requested: 0,
    completed: 0,
    applying_through: null,
    phase: 'idle',
    latest: null,
    problem: null,
  },
}

const STATUS: LibraryStatus = {
  libraries: [{ id: 1, name: 'Manga', scanned: true }],
  arrangement: topLevel(1),
  restricted: false,
}

const coverUrl = (run: string, image: number) =>
  `/served-image.svg?run=${run}&image=${image}&width=200&height=300`

const makeWork = (id: number, cover: string): WorkCard => ({
  id,
  slug: `work-${id}`,
  title: `Volume ${id}`,
  volume: id,
  aligned: false,
  pages: 24,
  editions: [
    {
      key: 'raw',
      label: 'Raw',
      members: 1,
      pages: 24,
      missing: 0,
      cover,
    },
  ],
  opens: 'raw',
  unread: true,
})

const makeSeries = (id: number, cover: string): SeriesCard => ({
  id,
  title: 'Series One',
  works: 2,
  editions: 1,
  aligned: 0,
  added: id,
  unread: 2,
  cover,
})

const homeData = (run: string): HomeLists => ({
  continuing: [makeWork(1, coverUrl(run, 1))],
  added: [],
  read: [],
})

const gridData = (run: string): Grid => ({
  series: [makeSeries(1, coverUrl(run, 2))],
  unfiled: [],
})

const seriesData = (run: string) => ({
  series: { ...makeSeries(1, coverUrl(run, 1)), titles: [] },
  works: [makeWork(1, coverUrl(run, 1)), makeWork(2, coverUrl(run, 2))],
})

const WORK_CURATION_DATA: WorkCurationData = {
  slug: 'work-1',
  title: 'Volume 1',
  volume: 1,
  volume_end: null,
  chapter_entry: false,
  between_volume: null,
  between_side: null,
  between_order: null,
  between_extra: false,
  between_end: null,
  series: { id: 1, title: 'Series One' },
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
          path: '/srv/manga/series-one/ch001.cbz',
          chapter_label: 'Chapter 1',
          pages: 20,
          start_page: 0,
          height: 1600,
          picked: false,
          shown_by: 'name',
          placement: { kind: 'name' },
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
}

const OPEN_PROPOSALS_DATA: curationApi.Inbox = {
  proposals: [
    {
      id: 1,
      kind: 'edition-of',
      subject_id: 1,
      target_id: 2,
      subject_title: 'Series A - Colored',
      target_title: 'Series A',
      score: 2,
      reason: '"Series A - Colored" may be an edition of "Series A"',
      state: 'open',
      created_rule_id: null,
    },
    {
      id: 2,
      kind: 'edition-of',
      subject_id: 3,
      target_id: 4,
      subject_title: 'Series B - Colored',
      target_title: 'Series B',
      score: 2,
      reason: '"Series B - Colored" may be an edition of "Series B"',
      state: 'open',
      created_rule_id: null,
    },
  ],
  counts: { 'edition-of': 2 },
}

const DISMISSED_PROPOSALS_DATA: curationApi.Inbox = {
  proposals: [
    {
      id: 3,
      kind: 'edition-of',
      subject_id: 5,
      target_id: 6,
      subject_title: 'Series C - Colored',
      target_title: 'Series C',
      score: 2,
      reason: '"Series C - Colored" may be an edition of "Series C"',
      state: 'dismissed',
      created_rule_id: null,
    },
  ],
  counts: { 'edition-of': 1 },
}

const ACCEPTED_PROPOSALS_DATA: curationApi.Inbox = {
  proposals: [],
  counts: {},
}

const KEYS_DATA: ApiKey[] = [
  { id: 1, name: 'Panels', created: '2026-10-01', last_used: 'today' },
]

const SESSIONS_DATA: SessionRow[] = [
  {
    id: 's1',
    created: '2026-10-01',
    last_seen: 'today',
    user_agent: 'Chromium',
    ip: null,
    current: true,
  },
]

const ROOT_DATA: Root = {
  id: 1,
  path: '/srv/manga',
  edition_key: 'raw',
  default_kind: 'manga',
  default_language: 'ja',
  exclude_globs: null,
  scan_interval_secs: 86400,
  keeps_documents: false,
  last_scan_at: null,
  last_scan_status: null,
  next_scan_at: null,
  paused_at: null,
}

const LIBRARIES_DATA: Library[] = [
  {
    id: 1,
    name: 'Manga',
    works: 12,
    books: 0,
    match_by_content: true,
    dirs: [
      {
        ...ROOT_DATA,
        libraries: [{ id: 1, name: 'Manga' }],
        nested: [],
        inside: [],
      },
    ],
  },
]

const RULE_DATA: Rule = {
  id: 1,
  ordinal: 1,
  enabled: true,
  root_id: null,
  kind: 'regex',
  pattern: '^(?<series>[^/]+)/',
  match_on: 'path',
  set_series: null,
  set_edition_key: null,
  set_kind: null,
  set_language: null,
  note: 'Series from directory',
  kept_seed: false,
}

const IMPACT_DATA: Impact = {
  series_before: 8,
  series_after: 2,
  series_merged: 6,
  works_rehomed: 71,
  works_orphaned: 0,
  proposals_reopened: 0,
  proposals_raised: 0,
}

const PREVIEW_DATA: Preview = {
  impact: IMPACT_DATA,
  rows: [
    {
      rel_path: 'Manga/Series One/v01.cbz',
      root_id: 1,
      before: null,
      after: {
        series: 'Series One',
        work: 'Volume 1',
        edition: 'raw',
      },
      matched: true,
      decided_by: { series: { kind: 'rule', index: 0 } },
    },
  ],
  rows_truncated: false,
  overrides: [],
}

const USERS_DATA: User[] = [
  {
    id: 1,
    name: 'davey',
    role: 'admin',
    can_download: true,
    can_stream: true,
    can_stamp: false,
    can_log_in: true,
    wrong_passwords: 0,
    wrong_password_alarm: false,
    sessions: SESSIONS_DATA,
    keys: KEYS_DATA,
    every_library: true,
    libraries: [],
  },
]

const BACKUPS_DATA: Backup[] = [
  {
    name: 'library-20261201T120000Z.db',
    bytes: 1024 * 1024,
    taken: '20261201T120000Z',
  },
]

const SPLIT_EDITIONS_DATA: SplitEdition[] = [
  {
    work: 'work-1',
    title: 'Split Series',
    edition: 'raw',
    pages: 20,
    members: [
      {
        path: '/srv/manga/Split Series/v01.cbz',
        root: 1,
        pages: 20,
        directories: [{ root: 1, path: '/srv/manga', libraries: [1] }],
      },
    ],
    libraries: [{ id: 1, name: 'Manga', members: 1, pages: 20 }],
  },
]

interface HeldApis {
  readonly resolvePrimary: () => void
  readonly resolveSecondary?: () => void
  readonly imageRun?: string
  readonly imageIds?: number[]
}

interface ShellRouteSpec {
  readonly path: string
  readonly sibling: string
  readonly hasBodyLoadingWait: boolean
  readonly holdApis: (runKey: string) => HeldApis
  readonly settled: (host: HTMLElement) => boolean
}

function listProposalsByState(
  openImpl: () => Promise<curationApi.Inbox>,
  acceptedImpl: () => Promise<curationApi.Inbox> = () =>
    Promise.resolve(ACCEPTED_PROPOSALS_DATA),
  dismissedImpl: () => Promise<curationApi.Inbox> = () =>
    Promise.resolve(DISMISSED_PROPOSALS_DATA),
) {
  vi.mocked(curationApi.listProposals).mockImplementation((filter) => {
    if (filter?.state === 'accepted') return acceptedImpl()
    if (filter?.state === 'dismissed') return dismissedImpl()
    return openImpl()
  })
}

function resetDefaultMocks(run = 'default') {
  vi.mocked(libraryApi.status).mockResolvedValue(STATUS)
  vi.mocked(arrangementApi.libraryArrangement).mockResolvedValue({
    revision: 0,
    items: STATUS.arrangement,
  })
  vi.mocked(libraryApi.home).mockResolvedValue(homeData(run))
  vi.mocked(libraryApi.grid).mockResolvedValue(gridData(run))
  vi.mocked(libraryApi.oneSeries).mockResolvedValue(seriesData(run))
  vi.mocked(libraryApi.search).mockResolvedValue({
    series: [],
    unfiled: [],
    query: '',
  })
  vi.mocked(aboutApi.about).mockResolvedValue(ABOUT)
  listProposalsByState(() => Promise.resolve(OPEN_PROPOSALS_DATA))
  vi.mocked(apiListKeys).mockResolvedValue(KEYS_DATA)
  vi.mocked(apiListSessions).mockResolvedValue(SESSIONS_DATA)
  vi.mocked(librariesApi.listLibraries).mockResolvedValue({
    libraries: LIBRARIES_DATA,
  })
  vi.mocked(librariesApi.libraryScanStatus).mockResolvedValue({
    library_id: 1,
    held_removals: [],
    moves_held: false,
    derive_running: false,
    scans: [],
    running: false,
    elapsed_secs: null,
    dirs: [],
  })
  vi.mocked(librariesApi.deriveStatus).mockResolvedValue({
    derive_running: false,
    job_held: false,
  })
  vi.mocked(rulesApi.listRules).mockResolvedValue({
    rules: [RULE_DATA],
    complaints: [],
  })
  vi.mocked(rulesApi.previewRules).mockResolvedValue(PREVIEW_DATA)
  vi.mocked(configApi.listRoots).mockResolvedValue({ roots: [ROOT_DATA] })
  vi.mocked(configApi.scanStatus).mockResolvedValue({
    root_id: 1,
    running: false,
    report: null,
    last_scan_at: null,
    last_scan_status: null,
  })
  vi.mocked(usersApi.listUsers).mockResolvedValue({ users: USERS_DATA })
  vi.mocked(backupApi.listBackups).mockResolvedValue({ backups: BACKUPS_DATA })
  vi.mocked(splitEditionsApi.listSplitEditions).mockResolvedValue({
    editions: SPLIT_EDITIONS_DATA,
  })
  vi.mocked(workCurationApi.fetchWorkCuration).mockResolvedValue(
    WORK_CURATION_DATA,
  )
  vi.mocked(copiesApi.copyThumb).mockReturnValue(coverUrl(run, 1))
}

const apiListKeys = (await import('../src/api')).listKeys
const apiListSessions = (await import('../src/api')).listSessions

const SHELL_ROUTES: readonly ShellRouteSpec[] = [
  {
    path: '/',
    sibling: '/about',
    hasBodyLoadingWait: true,
    holdApis: (runKey) => {
      const statusD = deferred<LibraryStatus>()
      const homeD = deferred<HomeLists>()
      const gridD = deferred<Grid>()
      vi.mocked(libraryApi.status).mockReturnValue(statusD.promise)
      vi.mocked(libraryApi.home).mockReturnValue(homeD.promise)
      vi.mocked(libraryApi.grid).mockReturnValue(gridD.promise)
      return {
        imageRun: runKey,
        imageIds: [1, 2],
        resolvePrimary: () => {
          statusD.resolve(STATUS)
          homeD.resolve(homeData(runKey))
          gridD.resolve(gridData(runKey))
        },
      }
    },
    settled: (host) =>
      host.querySelector('[data-testid="continue"] li') !== null &&
      host.querySelector('.grid > li') !== null &&
      host.querySelector('.page-head[data-first-wait]') === null,
  },
  {
    path: '/series/1',
    sibling: '/about',
    hasBodyLoadingWait: true,
    holdApis: (runKey) => {
      const seriesD = deferred<ReturnType<typeof seriesData>>()
      vi.mocked(libraryApi.oneSeries).mockReturnValue(seriesD.promise)
      return {
        imageRun: runKey,
        imageIds: [1, 2],
        resolvePrimary: () => seriesD.resolve(seriesData(runKey)),
      }
    },
    settled: (host) =>
      host.querySelector('.page-head h1')?.textContent === 'Series One' &&
      host.querySelectorAll('.volumes > li').length === 2,
  },
  {
    path: '/works/work-1',
    sibling: '/about',
    hasBodyLoadingWait: true,
    holdApis: (runKey) => {
      const curationD = deferred<WorkCurationData>()
      vi.mocked(workCurationApi.fetchWorkCuration).mockReturnValue(
        curationD.promise,
      )
      vi.mocked(copiesApi.copyThumb).mockReturnValue(coverUrl(runKey, 1))
      return {
        imageRun: runKey,
        imageIds: [1],
        resolvePrimary: () => curationD.resolve(WORK_CURATION_DATA),
      }
    },
    settled: (host) =>
      host.querySelector('.work-curation-head h1')?.textContent ===
        'Volume 1' && host.querySelectorAll('.chapter-row').length === 1,
  },
  {
    path: '/proposals',
    sibling: '/about',
    hasBodyLoadingWait: true,
    holdApis: () => {
      const openD = deferred<curationApi.Inbox>()
      listProposalsByState(() => openD.promise)
      return {
        resolvePrimary: () => openD.resolve(OPEN_PROPOSALS_DATA),
      }
    },
    settled: (host) =>
      (host.querySelector('.proposals h1')?.textContent ?? '').includes(
        '2 open',
      ) && host.querySelectorAll('.proposal-list > li').length === 2,
  },
  {
    path: '/account',
    sibling: '/about',
    hasBodyLoadingWait: true,
    holdApis: () => {
      const keysD = deferred<ApiKey[]>()
      const sessionsD = deferred<SessionRow[]>()
      const aboutD = deferred<typeof ABOUT>()
      vi.mocked(apiListKeys).mockReturnValue(keysD.promise)
      vi.mocked(apiListSessions).mockReturnValue(sessionsD.promise)
      vi.mocked(aboutApi.about).mockReturnValue(aboutD.promise)
      return {
        resolvePrimary: () => {
          keysD.resolve(KEYS_DATA)
          sessionsD.resolve(SESSIONS_DATA)
          aboutD.resolve(ABOUT)
        },
      }
    },
    settled: (host) =>
      host.querySelectorAll('section.account .settings-section').length >= 3,
  },
  {
    path: '/about',
    sibling: '/',
    hasBodyLoadingWait: true,
    holdApis: () => {
      const aboutD = deferred<typeof ABOUT>()
      vi.mocked(aboutApi.about).mockReturnValue(aboutD.promise)
      return {
        resolvePrimary: () => aboutD.resolve(ABOUT),
      }
    },
    settled: (host) =>
      host.querySelector('section.about dl.about-facts') !== null,
  },
  {
    path: '/about/licence',
    sibling: '/',
    // `Licence` fetches its text chunk once per module graph (covered in chunk-held tests).
    hasBodyLoadingWait: false,
    holdApis: () => {
      const statusD = deferred<LibraryStatus>()
      const aboutD = deferred<typeof ABOUT>()
      const openD = deferred<curationApi.Inbox>()
      vi.mocked(libraryApi.status).mockReturnValue(statusD.promise)
      vi.mocked(aboutApi.about).mockReturnValue(aboutD.promise)
      listProposalsByState(() => openD.promise)
      return {
        resolvePrimary: () => {
          statusD.resolve(STATUS)
          aboutD.resolve(ABOUT)
          openD.resolve(OPEN_PROPOSALS_DATA)
        },
      }
    },
    settled: (host) =>
      host.querySelector('section.licence nav.licence-contents') !== null &&
      host.querySelector('section.licence pre.licence-text') !== null,
  },
  {
    path: '/config/libraries',
    sibling: '/',
    hasBodyLoadingWait: true,
    holdApis: () => {
      const libsD = deferred<{ libraries: Library[] }>()
      vi.mocked(librariesApi.listLibraries).mockReturnValue(libsD.promise)
      return {
        resolvePrimary: () => libsD.resolve({ libraries: LIBRARIES_DATA }),
      }
    },
    settled: (host) =>
      host.querySelectorAll('.config .library-table tbody tr').length === 1,
  },
  {
    path: '/config/rules',
    sibling: '/',
    hasBodyLoadingWait: true,
    holdApis: () => {
      const rulesD = deferred<{ rules: Rule[]; complaints: string[] }>()
      const rootsD = deferred<{ roots: Root[] }>()
      const acceptedD = deferred<curationApi.Inbox>()
      const previewD = deferred<Preview>()
      vi.mocked(rulesApi.listRules).mockReturnValue(rulesD.promise)
      vi.mocked(configApi.listRoots).mockReturnValue(rootsD.promise)
      listProposalsByState(
        () => Promise.resolve(OPEN_PROPOSALS_DATA),
        () => acceptedD.promise,
      )
      vi.mocked(rulesApi.previewRules).mockReturnValue(previewD.promise)
      return {
        resolvePrimary: () => {
          rulesD.resolve({ rules: [RULE_DATA], complaints: [] })
          rootsD.resolve({ roots: [ROOT_DATA] })
          acceptedD.resolve(ACCEPTED_PROPOSALS_DATA)
        },
        resolveSecondary: () => previewD.resolve(PREVIEW_DATA),
      }
    },
    settled: (host) =>
      host.querySelectorAll('.config .rule-row').length === 1 &&
      host.querySelector('.config .editor-actions') !== null,
  },
  {
    path: '/config/users',
    sibling: '/',
    hasBodyLoadingWait: true,
    holdApis: () => {
      const usersD = deferred<{ users: User[] }>()
      const libsD = deferred<{ libraries: Library[] }>()
      vi.mocked(usersApi.listUsers).mockReturnValue(usersD.promise)
      vi.mocked(librariesApi.listLibraries).mockReturnValue(libsD.promise)
      return {
        resolvePrimary: () => {
          usersD.resolve({ users: USERS_DATA })
          libsD.resolve({ libraries: LIBRARIES_DATA })
        },
      }
    },
    settled: (host) =>
      host.querySelectorAll('.config .user-table tbody tr').length === 1,
  },
  {
    path: '/config/backup',
    sibling: '/',
    hasBodyLoadingWait: true,
    holdApis: () => {
      const backupsD = deferred<{ backups: Backup[] }>()
      vi.mocked(backupApi.listBackups).mockReturnValue(backupsD.promise)
      return {
        resolvePrimary: () => backupsD.resolve({ backups: BACKUPS_DATA }),
      }
    },
    settled: (host) =>
      host.querySelectorAll('.config .backup-rows li').length === 1,
  },
  {
    path: '/config/split-editions',
    sibling: '/',
    hasBodyLoadingWait: true,
    holdApis: () => {
      const splitD = deferred<{ editions: SplitEdition[] }>()
      vi.mocked(splitEditionsApi.listSplitEditions).mockReturnValue(
        splitD.promise,
      )
      return {
        resolvePrimary: () => splitD.resolve({ editions: SPLIT_EDITIONS_DATA }),
      }
    },
    settled: (host) =>
      host.querySelectorAll('.config .split-editions tbody').length === 1,
  },
]

interface FrameSnapshot {
  readonly pathname: string
  readonly shellPresent: boolean
  readonly bodySettled: boolean
  readonly hasEmptyState: boolean
  readonly loadingText: string
  readonly text: string
}

function readSnapshot(
  host: HTMLElement,
  settled: (host: HTMLElement) => boolean,
): FrameSnapshot {
  const main = host.querySelector('main')
  const statusEls = [...host.querySelectorAll('main [role="status"]')]
  const loadingText = statusEls
    .map((el) => el.textContent ?? '')
    .filter((t) => t.includes('Loading'))
    .join('|')
  return {
    pathname:
      host.querySelector('[data-testid="router-path"]')?.textContent ?? '',
    shellPresent:
      host.querySelector('.library') !== null &&
      host.querySelector('.sidebar') !== null &&
      main !== null,
    bodySettled: settled(host),
    hasEmptyState: host.querySelector('main section.empty') !== null,
    loadingText,
    text: main?.textContent ?? '',
  }
}

function hasZeroCountFlash(text: string): boolean {
  return /\b0 open\b|\b0 dismissed\b|\bAll 0\b/.test(text)
}

function assertNoForbiddenState(
  run: {
    readonly frames: readonly {
      readonly frame: number
      readonly value: FrameSnapshot
    }[]
    readonly mutations: readonly string[]
  },
  label: string,
  options: { readonly allowLoading: boolean },
) {
  expectNoIntermediate(
    run,
    (frame) =>
      frame.hasEmptyState ||
      hasZeroCountFlash(frame.text) ||
      (!options.allowLoading && frame.loadingText !== ''),
    label,
    (mutationText) => {
      const parsed = JSON.parse(mutationText) as FrameSnapshot
      return (
        parsed.hasEmptyState ||
        hasZeroCountFlash(parsed.text) ||
        (!options.allowLoading && parsed.loadingText !== '')
      )
    },
  )
}

const mutationSnapshot =
  (host: HTMLElement, settled: (host: HTMLElement) => boolean) => () =>
    JSON.stringify(readSnapshot(host, settled))

let mountedHosts: Array<{
  readonly root: ReactRoot
  readonly host: HTMLElement
}> = []

afterEach(() => {
  act(() => {
    for (const one of mountedHosts) one.root.unmount()
  })
  for (const one of mountedHosts) one.host.remove()
  mountedHosts = []
})

function prepareHost(): {
  readonly host: HTMLElement
  readonly mountApp: (
    initialPath: string,
    nav?: {
      readonly onReady: (navigate: NavigateFunction) => void
      readonly targetPath?: string
    },
  ) => void
} {
  const host = document.createElement('div')
  host.style.height = '100%'
  document.body.append(host)
  const root = createRoot(host)
  mountedHosts.push({ root, host })
  const Bridge = ({
    onReady,
    targetPath,
  }: {
    readonly onReady: (navigate: NavigateFunction) => void
    readonly targetPath?: string
  }) => {
    const navigate = useNavigate()
    const { pathname } = useLocation()
    useEffect(() => {
      onReady(navigate)
    }, [navigate, onReady])
    return (
      <>
        <output data-testid="router-path" hidden>
          {pathname}
        </output>
        {targetPath !== undefined && (
          <Link
            to={targetPath}
            data-testid="test-nav-link"
            style={{ position: 'fixed', top: 0, right: 0, opacity: 0 }}
          >
            Navigate
          </Link>
        )}
      </>
    )
  }
  return {
    host,
    mountApp: (initialPath, nav) => {
      root.render(
        <GateContext value={ADMIN}>
          <MemoryRouter initialEntries={[initialPath]}>
            <AppRoutes />
            {nav !== undefined && (
              <Bridge onReady={nav.onReady} targetPath={nav.targetPath} />
            )}
          </MemoryRouter>
        </GateContext>,
      )
    },
  }
}

function routeSpec(path: string): ShellRouteSpec {
  const found = SHELL_ROUTES.find((r) => r.path === path)
  if (!found) throw new Error(`missing SHELL_ROUTES entry for ${path}`)
  return found
}

async function prepareViewport() {
  const was = [window.innerWidth, window.innerHeight] as const
  onTestFinished(() => page.viewport(...was))
  await page.viewport(1280, 800)
}

beforeAll(async () => {
  await document.fonts.ready
})

beforeEach(() => {
  vi.clearAllMocks()
  chunkGates.proposals = null
  chunkGates.account = null
  chunkGates.about = null
  chunkGates.licence = null
  chunkGates.config = null
  chunkGates.licenceTexts = null
  resetDefaultMocks()
  serveFeed(IDLE_FEED)
})

// Must run first while each lazy `chunk(...)` closure's `landed` cache is unset.
describe('chunk-held navigation across all 5 lazy shell routes', () => {
  const LAZY_ROUTES = [
    {
      path: '/proposals',
      gateKey: 'proposals' as const,
      findHeader: (main: Element) => main.querySelector('h1'),
      checkGround: (main: Element) =>
        main.querySelector('.proposals > h1')?.textContent === 'Proposals',
    },
    {
      path: '/account',
      gateKey: 'account' as const,
      findHeader: (main: Element) => main.querySelector('h1'),
      checkGround: (main: Element) =>
        main.querySelector('section.account h1')?.textContent === 'Account',
    },
    {
      path: '/about',
      gateKey: 'about' as const,
      findHeader: (main: Element) => main.querySelector('h1'),
      checkGround: (main: Element) =>
        main.querySelector('section.about h1')?.textContent === 'About',
    },
    {
      path: '/about/licence',
      gateKey: 'licence' as const,
      findHeader: (main: Element) => main.querySelector('h1'),
      checkGround: (main: Element) =>
        main.querySelector('section.licence h1')?.textContent === 'Licence',
    },
    {
      path: '/config/libraries',
      gateKey: 'config' as const,
      findHeader: (main: Element) => main.querySelector('.config-nav'),
      checkGround: (main: Element) =>
        main.querySelector('.config .config-nav a[aria-current="page"]')
          ?.textContent === 'Libraries',
    },
  ] as const

  it.each(LAZY_ROUTES)(
    'draws a non-blank ground while $path chunk is held and swaps without layout shift',
    async ({ path, gateKey, findHeader, checkGround }) => {
      await prepareViewport()
      const spec = routeSpec(path)
      const { host, mountApp } = prepareHost()
      let navigate!: NavigateFunction
      const mountRun = await whileSettling({
        observeShifts: false,
        read: () => host.querySelector('.grid > li') !== null,
        action: () => {
          mountApp('/', {
            onReady: (nav) => {
              navigate = nav
            },
          })
        },
        settled: (ready) => ready,
        label: `chunk setup ${path}`,
      })
      expect(mountRun.frames.at(-1)?.value).toBe(true)

      const gate = deferred<void>()
      chunkGates[gateKey] = gate.promise
      const textsGate = gateKey === 'licence' ? deferred<void>() : undefined
      if (textsGate) chunkGates.licenceTexts = textsGate.promise

      holdTheClock()
      try {
        const groundRun = await whileSettling({
          observeShifts: false,
          quietFrames: 2,
          timeoutMs: 1200,
          read: () => {
            const main = host.querySelector('main')
            if (!main) return { nonEmpty: false, validGround: false }
            return {
              nonEmpty:
                main.childElementCount > 0 &&
                (main.textContent ?? '').trim().length > 0,
              validGround: checkGround(main),
            }
          },
          action: () => {
            navigate(path)
          },
          settled: (s) => s.nonEmpty && s.validGround,
          label: `chunk-held ground ${path}`,
        })
        const lastGround = groundRun.frames.at(-1)?.value
        expect(lastGround).toEqual({ nonEmpty: true, validGround: true })

        const main = host.querySelector('main')!
        if (gateKey === 'licence') {
          expect(main.querySelector('[role="status"]')).toBeNull()
          pass(WAIT_DRAWN_AFTER_MS)
          await withoutAct(() => frames(1))
          expect(main.querySelector('[role="status"]')?.textContent).toBe(
            'Loading…',
          )
          vi.useRealTimers()
        }

        const beforeHeader = findHeader(main)
        expect(beforeHeader).not.toBeNull()
        const beforeRect = beforeHeader!.getBoundingClientRect()

        const shifts = observeLayoutShifts()
        const swapRun = await whileSettling({
          observeShifts: false,
          read: () => readSnapshot(host, spec.settled),
          mutation: mutationSnapshot(host, spec.settled),
          action: () => {
            gate.resolve()
            if (textsGate) {
              queueMicrotask(() => textsGate.resolve())
            }
          },
          settled: (s) => s.bodySettled,
          label: `chunk-held swap ${path}`,
        })
        vi.useRealTimers()
        await withoutAct(() => frames(3))
        const summary = shifts.stop()

        assertNoForbiddenState(swapRun, `chunk-held swap ${path}`, {
          allowLoading: gateKey === 'licence',
        })
        const afterHeader = findHeader(main)
        expect(afterHeader).not.toBeNull()
        const afterRect = afterHeader!.getBoundingClientRect()
        expect(Math.abs(afterRect.top - beforeRect.top)).toBeLessThanOrEqual(
          0.5,
        )
        expect(
          Math.abs(afterRect.height - beforeRect.height),
        ).toBeLessThanOrEqual(0.5)
        expectNoLayoutShift({ shifts: summary }, 0.001)
      } finally {
        vi.useRealTimers()
        gate.resolve()
        textsGate?.resolve()
      }
    },
  )
})

describe('route completeness check', () => {
  it('covers every top-level shell route declared in document-routes.json', () => {
    const expectedRoutes = [
      ...documentRoutes.ssr.map((route) =>
        route.path.replace(':id', '1').replace(':slug', 'work-1'),
      ),
      '/about/licence',
    ]

    for (const expected of expectedRoutes) {
      const matched = SHELL_ROUTES.some((route) => route.path === expected)
      expect(matched, `missing route in SHELL_ROUTES: ${expected}`).toBe(true)
    }
    expect(SHELL_ROUTES).toHaveLength(expectedRoutes.length)
  })
})

describe('first visit stability across all 12 top-level shell routes', () => {
  it.each(SHELL_ROUTES)(
    'fast path (<200 ms) settles without flash or layout shift on $path',
    async (route) => {
      await prepareViewport()
      const runKey = `fast-${route.path.replace(/[^a-z0-9]/gi, '-')}`
      const held = route.holdApis(runKey)
      if (held.imageRun && held.imageIds) {
        await servedImages.serve(held.imageRun, held.imageIds)
        onTestFinished(() => servedImages.stop(held.imageRun!))
      }

      let shifts: ReturnType<typeof observeLayoutShifts> | undefined
      holdTheClock()
      const { host, mountApp } = prepareHost()
      try {
        try {
          const mountRun = await whileSettling({
            observeShifts: false,
            quietFrames: 2,
            read: () => readSnapshot(host, route.settled),
            mutation: mutationSnapshot(host, route.settled),
            action: () => {
              mountApp(route.path)
            },
            settled: (s) => s.shellPresent,
            label: `fast initial mount ${route.path}`,
          })
          assertNoForbiddenState(mountRun, `fast initial mount ${route.path}`, {
            allowLoading: false,
          })

          shifts = observeLayoutShifts()
          const bodyRun = await whileSettling({
            observeShifts: false,
            quietFrames: 3,
            read: () => readSnapshot(host, route.settled),
            mutation: mutationSnapshot(host, route.settled),
            action: () => {
              held.resolvePrimary()
            },
            settled: (s) => s.bodySettled,
            label: `fast resolve ${route.path}`,
          })
          assertNoForbiddenState(bodyRun, `fast resolve ${route.path}`, {
            allowLoading: false,
          })
        } finally {
          vi.useRealTimers()
        }

        if (held.imageRun && held.imageIds) {
          const imgs = [
            ...host.querySelectorAll<HTMLImageElement>(
              'main .volumes img, main .grid img, main [data-testid="continue"] img, main .work-curation img',
            ),
          ]
          expect(imgs.length).toBeGreaterThan(0)
          await expect
            .poll(
              async () => (await servedImages.asked(held.imageRun!)).length,
              ASKED_WITHIN,
            )
            .toBeGreaterThan(0)
          await Promise.all(
            held.imageIds.map((id) => servedImages.release(held.imageRun!, id)),
          )
          await Promise.all(imgs.map((img) => img.decode()))
          await withoutAct(() => frames(3))
        } else if (held.resolveSecondary) {
          const previewRun = await whileSettling({
            observeShifts: false,
            quietFrames: 3,
            read: () => ({
              hasPreviewBody:
                host.querySelector('.config .preview-body') !== null,
            }),
            action: () => {
              held.resolveSecondary?.()
            },
            settled: (s) => s.hasPreviewBody,
            label: `fast preview ${route.path}`,
          })
          expect(previewRun.frames.at(-1)?.value.hasPreviewBody).toBe(true)
          await withoutAct(() => frames(2))
        } else {
          await withoutAct(() => frames(3))
        }
        const summary = shifts.stop()
        shifts = undefined
        expectNoLayoutShift({ shifts: summary }, 0.001)
      } finally {
        shifts?.stop()
      }

      if (held.imageRun) await servedImages.stop(held.imageRun)
    },
  )

  it.each(SHELL_ROUTES)(
    'slow path (>200 ms) waits cleanly and settles with CLS <= 0.001 on $path',
    async (route) => {
      await prepareViewport()
      const runKey = `slow-${route.path.replace(/[^a-z0-9]/gi, '-')}`
      const held = route.holdApis(runKey)
      if (held.imageRun && held.imageIds) {
        await servedImages.serve(held.imageRun, held.imageIds)
        onTestFinished(() => servedImages.stop(held.imageRun!))
      }

      holdTheClock()
      const { host, mountApp } = prepareHost()
      try {
        const preWaitRun = await whileSettling({
          observeShifts: false,
          quietFrames: 2,
          read: () => readSnapshot(host, route.settled),
          mutation: mutationSnapshot(host, route.settled),
          action: () => {
            mountApp(route.path)
          },
          settled: (s) => s.shellPresent,
          label: `slow pre-wait ${route.path}`,
        })
        assertNoForbiddenState(preWaitRun, `slow pre-wait ${route.path}`, {
          allowLoading: false,
        })

        if (route.hasBodyLoadingWait) {
          pass(WAIT_DRAWN_AFTER_MS - 1)
          await withoutAct(() => frames(1))
          expect(
            readSnapshot(host, route.settled).loadingText,
            `${route.path} before 200ms`,
          ).toBe('')

          const waitRun = await whileSettling({
            observeShifts: false,
            quietFrames: 2,
            read: () => readSnapshot(host, route.settled),
            mutation: mutationSnapshot(host, route.settled),
            action: () => {
              vi.advanceTimersByTime(1)
            },
            settled: (s) => s.loadingText === 'Loading…',
            label: `slow loading ${route.path}`,
          })
          assertNoForbiddenState(waitRun, `slow loading ${route.path}`, {
            allowLoading: true,
          })
          expect(waitRun.frames.at(-1)?.value.loadingText).toBe('Loading…')
        }
      } finally {
        vi.useRealTimers()
      }

      const shifts = observeLayoutShifts()
      const settleRun = await whileSettling({
        observeShifts: false,
        quietFrames: 3,
        read: () => readSnapshot(host, route.settled),
        mutation: mutationSnapshot(host, route.settled),
        action: () => {
          held.resolvePrimary()
        },
        settled: (s) => s.bodySettled,
        label: `slow settle ${route.path}`,
      })
      assertNoForbiddenState(settleRun, `slow settle ${route.path}`, {
        allowLoading: route.hasBodyLoadingWait,
      })

      if (held.imageRun && held.imageIds) {
        const imgs = [
          ...host.querySelectorAll<HTMLImageElement>(
            'main .volumes img, main .grid img, main [data-testid="continue"] img, main .work-curation img',
          ),
        ]
        expect(imgs.length).toBeGreaterThan(0)
        await expect
          .poll(
            async () => (await servedImages.asked(held.imageRun!)).length,
            ASKED_WITHIN,
          )
          .toBeGreaterThan(0)
        await Promise.all(
          held.imageIds.map((id) => servedImages.release(held.imageRun!, id)),
        )
        await Promise.all(imgs.map((img) => img.decode()))
        await withoutAct(() => frames(3))
      } else if (held.resolveSecondary) {
        const previewRun = await whileSettling({
          observeShifts: false,
          quietFrames: 3,
          read: () => ({
            hasPreviewBody:
              host.querySelector('.config .preview-body') !== null,
          }),
          action: () => {
            held.resolveSecondary?.()
          },
          settled: (s) => s.hasPreviewBody,
          label: `slow preview ${route.path}`,
        })
        expect(previewRun.frames.at(-1)?.value.hasPreviewBody).toBe(true)
        await withoutAct(() => frames(2))
      } else {
        await withoutAct(() => frames(3))
      }

      const summary = shifts.stop()
      expectNoLayoutShift({ shifts: summary }, 0.001)

      if (held.imageRun) await servedImages.stop(held.imageRun)
    },
  )
})

describe('revisit stability from warm read store across all 12 routes', () => {
  it.each(SHELL_ROUTES)(
    'draws frame 1 from cache with zero Loading… and CLS === 0 on background re-read for $path',
    async (route) => {
      await prepareViewport()
      const runKey = `revisit-${route.path.replace(/[^a-z0-9]/gi, '-')}`
      resetDefaultMocks(runKey)
      if (
        route.path === '/' ||
        route.path === '/series/1' ||
        route.path === '/works/work-1'
      ) {
        await servedImages.serve(runKey, [])
        onTestFinished(() => servedImages.stop(runKey))
      }

      const { host, mountApp } = prepareHost()
      let navigate!: NavigateFunction
      const warmRun = await whileSettling({
        observeShifts: false,
        read: () => readSnapshot(host, route.settled),
        action: () => {
          mountApp(route.path, {
            targetPath: route.path,
            onReady: (nav) => {
              navigate = nav
            },
          })
        },
        settled: (s) =>
          s.bodySettled &&
          (route.path !== '/config/rules' ||
            host.querySelector('.config .preview-body') !== null),
        label: `warm visit ${route.path}`,
      })
      expect(warmRun.frames.at(-1)?.value.bodySettled).toBe(true)

      const siblingSpec = routeSpec(route.sibling)
      const awayRun = await whileSettling({
        observeShifts: false,
        read: () => readSnapshot(host, siblingSpec.settled),
        action: () => {
          navigate(route.sibling)
        },
        settled: (s) => s.bodySettled,
        label: `away ${route.path} -> ${route.sibling}`,
      })
      expect(awayRun.frames.at(-1)?.value.bodySettled).toBe(true)

      const held = route.holdApis(runKey)
      // Revisit reads `previewRules` from fresh mount; let it settle before re-read check.
      held.resolveSecondary?.()
      const backLink = host.querySelector<HTMLAnchorElement>(
        '[data-testid="test-nav-link"]',
      )
      expect(backLink).not.toBeNull()

      const backRun = await whileSettling({
        observeShifts: false,
        quietFrames: 3,
        read: () => readSnapshot(host, route.settled),
        mutation: mutationSnapshot(host, route.settled),
        action: () => {
          backLink!.click()
        },
        settled: (s) =>
          s.pathname === route.path &&
          s.bodySettled &&
          (route.path !== '/config/rules' ||
            host.querySelector('.config .preview-body') !== null),
        label: `revisit ${route.path}`,
      })

      const targetFrames = backRun.frames.filter(
        (f) => f.value.pathname === route.path,
      )
      expect(targetFrames.length).toBeGreaterThan(0)
      expect(
        targetFrames[0].value.bodySettled,
        `revisit first frame on ${route.path}`,
      ).toBe(true)
      expectNoIntermediate(
        backRun,
        (frame) =>
          !frame.shellPresent ||
          frame.hasEmptyState ||
          hasZeroCountFlash(frame.text) ||
          frame.loadingText !== '' ||
          (frame.pathname === route.path && !frame.bodySettled),
        `revisit ${route.path}`,
        (mutationText) => {
          const parsed = JSON.parse(mutationText) as FrameSnapshot
          return (
            !parsed.shellPresent ||
            parsed.hasEmptyState ||
            hasZeroCountFlash(parsed.text) ||
            parsed.loadingText !== '' ||
            (parsed.pathname === route.path && !parsed.bodySettled)
          )
        },
      )

      const shifts = observeLayoutShifts()
      held.resolvePrimary()
      await withoutAct(() => frames(5))
      const summary = shifts.stop()
      expect(summary.total, `CLS on background re-read of ${route.path}`).toBe(
        0,
      )

      if (
        route.path === '/' ||
        route.path === '/series/1' ||
        route.path === '/works/work-1'
      ) {
        await servedImages.stop(runKey)
      }
    },
  )
})

describe('proposals filter-switch stability', () => {
  it('keeps 2 open and 2 rows steady while Dismissed loads, then swaps atomically', async () => {
    await prepareViewport()
    const { host, mountApp } = prepareHost()
    const proposalsSpec = routeSpec('/proposals')
    const initRun = await whileSettling({
      observeShifts: false,
      read: () => readSnapshot(host, proposalsSpec.settled),
      action: () => {
        mountApp('/proposals')
      },
      settled: (s) => s.bodySettled,
      label: 'proposals initial open',
    })
    expect(initRun.frames.at(-1)?.value.bodySettled).toBe(true)

    const dismissedD = deferred<curationApi.Inbox>()
    listProposalsByState(
      () => Promise.resolve(OPEN_PROPOSALS_DATA),
      () => Promise.resolve(ACCEPTED_PROPOSALS_DATA),
      () => dismissedD.promise,
    )

    const readFilterState = () => ({
      heading: host.querySelector('.proposals h1')?.textContent ?? '',
      rowCount: host.querySelectorAll('.proposal-list > li').length,
      loading: host.querySelector('main [role="status"]')?.textContent ?? '',
      hasEmptyState: host.querySelector('main section.empty') !== null,
      text: host.querySelector('main')?.textContent ?? '',
    })

    const dismissedButton = [
      ...host.querySelectorAll<HTMLButtonElement>('.proposal-states button'),
    ].find((btn) => btn.textContent === 'Dismissed')
    expect(dismissedButton).toBeDefined()

    const heldRun = await whileSettling({
      observeShifts: false,
      quietFrames: 5,
      read: readFilterState,
      mutation: () => JSON.stringify(readFilterState()),
      action: () => {
        dismissedButton!.click()
      },
      settled: (s) => s.heading.includes('2 open') && s.rowCount === 2,
      label: 'proposals filter held',
    })

    expectNoIntermediate(
      heldRun,
      (s) =>
        !s.heading.includes('2 open') ||
        s.rowCount !== 2 ||
        s.loading.includes('Loading') ||
        s.hasEmptyState ||
        hasZeroCountFlash(s.text),
      'proposals filter held',
      (m) => {
        const s = JSON.parse(m) as ReturnType<typeof readFilterState>
        return (
          !s.heading.includes('2 open') ||
          s.rowCount !== 2 ||
          s.loading.includes('Loading') ||
          s.hasEmptyState ||
          hasZeroCountFlash(s.text)
        )
      },
    )

    const shifts = observeLayoutShifts()
    const settleRun = await whileSettling({
      observeShifts: false,
      quietFrames: 4,
      read: readFilterState,
      mutation: () => JSON.stringify(readFilterState()),
      action: () => {
        dismissedD.resolve(DISMISSED_PROPOSALS_DATA)
      },
      settled: (s) => s.heading.includes('1 dismissed') && s.rowCount === 1,
      label: 'proposals filter settle',
    })
    await withoutAct(() => frames(2))
    const summary = shifts.stop()

    const isValidTransitionState = (s: ReturnType<typeof readFilterState>) =>
      !s.loading.includes('Loading') &&
      !s.hasEmptyState &&
      !hasZeroCountFlash(s.text) &&
      ((s.heading.includes('2 open') && s.rowCount === 2) ||
        (s.heading.includes('1 dismissed') && s.rowCount === 1))

    expectNoIntermediate(
      settleRun,
      (s) => !isValidTransitionState(s),
      'proposals filter settle',
      (m) => !isValidTransitionState(JSON.parse(m)),
    )
    expect(settleRun.frames.at(-1)?.value.heading).toContain('1 dismissed')
    expect(settleRun.frames.at(-1)?.value.rowCount).toBe(1)
    expectNoLayoutShift({ shifts: summary }, 0.001)
  })

  it('draws cached OPEN_PROPOSALS on frame 1 from / and updates h1 and sidebar badge together on background re-read', async () => {
    await prepareViewport()
    const runKey = 'warm-home-to-proposals'
    resetDefaultMocks(runKey)
    await servedImages.serve(runKey, [])
    onTestFinished(() => servedImages.stop(runKey))

    const { host, mountApp } = prepareHost()
    const homeSpec = routeSpec('/')
    const homeRun = await whileSettling({
      observeShifts: false,
      read: () => ({
        settled: homeSpec.settled(host),
        badge: host.querySelector('.account-button .count')?.textContent ?? '',
      }),
      action: () => {
        mountApp('/', { targetPath: '/proposals', onReady: () => {} })
      },
      settled: (s) => s.settled && s.badge === '2',
      label: 'warm home badge before proposals',
    })
    expect(homeRun.frames.at(-1)?.value.badge).toBe('2')

    const reread = deferred<curationApi.Inbox>()
    const callsBefore = vi.mocked(curationApi.listProposals).mock.calls.length
    vi.mocked(curationApi.listProposals).mockReturnValueOnce(reread.promise)

    const proposalsLink = host.querySelector<HTMLAnchorElement>(
      '[data-testid="test-nav-link"]',
    )
    expect(proposalsLink).not.toBeNull()

    const readInboxState = () => ({
      pathname:
        host.querySelector('[data-testid="router-path"]')?.textContent ?? '',
      heading: host.querySelector('.proposals h1')?.textContent ?? '',
      badge: host.querySelector('.account-button .count')?.textContent ?? '',
      rowCount: host.querySelectorAll('.proposal-list > li').length,
      loading: host.querySelector('main [role="status"]')?.textContent ?? '',
    })

    const enterRun = await whileSettling({
      observeShifts: false,
      quietFrames: 3,
      read: readInboxState,
      mutation: () => JSON.stringify(readInboxState()),
      action: () => {
        proposalsLink!.click()
      },
      settled: (s) => s.heading.includes('2 open') && s.rowCount === 2,
      label: 'enter /proposals from warm home',
    })

    expect(vi.mocked(curationApi.listProposals)).toHaveBeenCalledTimes(
      callsBefore + 1,
    )
    const targetFrames = enterRun.frames.filter(
      (f) => f.value.pathname === '/proposals',
    )
    expect(targetFrames.length).toBeGreaterThan(0)
    expect(targetFrames[0].value.heading).toContain('2 open')
    expect(targetFrames[0].value.rowCount).toBe(2)
    expect(targetFrames[0].value.loading).toBe('')
    expectNoIntermediate(
      enterRun,
      (s) =>
        s.loading.includes('Loading') ||
        (s.pathname === '/proposals' &&
          (!s.heading.includes('2 open') || s.rowCount !== 2)),
      'enter /proposals from warm home',
      (m) => {
        const s = JSON.parse(m) as ReturnType<typeof readInboxState>
        return (
          s.loading.includes('Loading') ||
          (s.pathname === '/proposals' &&
            (!s.heading.includes('2 open') || s.rowCount !== 2))
        )
      },
    )

    const updatedOpen: curationApi.Inbox = {
      proposals: [
        ...OPEN_PROPOSALS_DATA.proposals,
        {
          id: 9,
          kind: 'edition-of',
          subject_id: 11,
          target_id: 12,
          subject_title: 'Series D - Colored',
          target_title: 'Series D',
          score: 2,
          reason: '"Series D - Colored" may be an edition of "Series D"',
          state: 'open',
          created_rule_id: null,
        },
      ],
      counts: { 'edition-of': 3 },
    }
    const shifts = observeLayoutShifts()
    const reconcileRun = await whileSettling({
      observeShifts: false,
      quietFrames: 3,
      read: readInboxState,
      mutation: () => JSON.stringify(readInboxState()),
      action: () => {
        reread.resolve(updatedOpen)
      },
      settled: (s) =>
        s.heading.includes('3 open') && s.badge === '3' && s.rowCount === 3,
      label: 'reconcile /proposals background re-read',
    })
    const summary = shifts.stop()

    expect(reconcileRun.frames.at(-1)?.value).toMatchObject({
      badge: '3',
      rowCount: 3,
      loading: '',
    })
    expect(reconcileRun.frames.at(-1)?.value.heading).toContain('3 open')
    expectNoLayoutShift({ shifts: summary }, 0.001)

    await servedImages.stop(runKey)
  })
})
