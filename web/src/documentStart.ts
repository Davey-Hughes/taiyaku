import { createElement, StrictMode } from 'react'
import { hydrateRoot, type Root } from 'react-dom/client'
import { BrowserRouter } from 'react-router'
import type { About } from './about'
import type { ApiKey, Me, SessionRow } from './api'
import type { Arrangement } from './arrangement'
import type { Backup } from './backup'
import type { Root as LibraryRoot } from './config'
import type { Inbox } from './curation'
import {
  DocumentPreferences,
  type DocumentPresentation,
} from './documentPreferences'
import { Gate } from './Gate.tsx'
import type { Library } from './libraries'
import type {
  Grid,
  HomeLists,
  LibraryStatus,
  Narrow,
  SeriesDetail,
  WorkCard,
} from './library'
import {
  ABOUT,
  ACCEPTED_PROPOSALS,
  BACKUPS,
  KEYS,
  LIBRARIES,
  LIBRARY_ARRANGEMENT,
  LIBRARY_STATUS,
  libraryReads,
  OPEN_PROPOSALS,
  ROOTS,
  RULES,
  SESSIONS,
  SPLIT_EDITIONS,
  seriesRead,
  USERS,
  workCurationRead,
} from './pageReads'
import { type PreparedReads, type Read, seedReads } from './reads'
import { preloadDocumentRoute } from './routeChunks'
import { AppRoutes, type InitialDocument } from './Routes'
import type { Rule } from './rules'
import { type ScanFeed, seedScanFeed } from './scanFeed'
import type { SplitEdition } from './splitEditions'
import type { User } from './users'
import type { WorkCuration } from './workCuration'

interface DocumentCommon {
  version: 1
  url: string
  account: Me
  status: LibraryStatus
  about: About
  presentation: DocumentPresentation
  scans?: ScanFeed
  openProposals?: Inbox
}

interface LibraryDocument {
  page: 'library'
  library: number | null
  group: number | null
  grid: Grid
  home: HomeLists
  titleOrder?: string[]
}

interface SeriesDocument {
  page: 'series'
  seriesId: number
  library: number | null
  group: number | null
  series: { series: SeriesDetail; works: WorkCard[] }
}

interface WorkCurationDocument {
  page: 'workCuration'
  slug: string
  curation: WorkCuration
}

interface ProposalsDocument {
  page: 'proposals'
  proposals: Inbox
}

interface AccountDocument {
  page: 'account'
  keys: ApiKey[]
  sessions: SessionRow[]
  /** What the page's Libraries section edits, so it draws with the page. */
  arrangement: Arrangement
  catalogOrigin: string
}

interface AboutDocument {
  page: 'about'
  catalogOrigin: string
}

interface ConfigLibrariesDocument {
  page: 'configLibraries'
  libraries: Library[]
}

interface ConfigRulesDocument {
  page: 'configRules'
  rules: { rules: Rule[]; complaints: string[] }
  roots: { roots: LibraryRoot[] }
  acceptedProposals: Inbox
}

interface ConfigUsersDocument {
  page: 'configUsers'
  users: { users: User[] }
  libraries: Library[]
}

interface ConfigBackupDocument {
  page: 'configBackup'
  backups: { backups: Backup[] }
}

interface ConfigSplitEditionsDocument {
  page: 'configSplitEditions'
  splitEditions: { editions: SplitEdition[] }
}

export type DocumentStart = DocumentCommon &
  (
    | LibraryDocument
    | SeriesDocument
    | WorkCurationDocument
    | ProposalsDocument
    | AccountDocument
    | AboutDocument
    | ConfigLibrariesDocument
    | ConfigRulesDocument
    | ConfigUsersDocument
    | ConfigBackupDocument
    | ConfigSplitEditionsDocument
  )

function hasPath(url: string, path: string): boolean {
  return url === path || url.startsWith(`${path}?`)
}

function isWorkCurationUrl(url: string, slug: string): boolean {
  const path = url.split('?')[0]
  if (!path.startsWith('/works/')) return false
  const raw = path.slice('/works/'.length)
  if (raw.length === 0 || raw.includes('/')) return false
  try {
    return decodeURIComponent(raw) === slug
  } catch {
    return false
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

function isValidScanFeed(scans: unknown): boolean {
  return (
    isRecord(scans) &&
    typeof scans.ended === 'number' &&
    Array.isArray(scans.libraries)
  )
}

function isId(value: unknown): boolean {
  return Number.isSafeInteger(value) && (value as number) > 0
}

/**
 * Whether a library or series seed names one narrowing at most, each an id
 * or null: the API refuses `library` and `group` together, so the server
 * never reads a page under both.
 */
function isNarrowing(start: { library: unknown; group: unknown }): boolean {
  const { library, group } = start
  return (
    (library === null || isId(library)) &&
    (group === null || isId(group)) &&
    (library === null || group === null)
  )
}

/** The narrowing a seed's reads were answered under, for their addresses. */
function narrowOf(start: LibraryDocument | SeriesDocument): Narrow | undefined {
  if (start.group !== null) return { group: start.group }
  return start.library === null ? undefined : { library: start.library }
}

function isValidArrangement(arrangement: unknown): boolean {
  return (
    isRecord(arrangement) &&
    Number.isSafeInteger(arrangement.revision) &&
    Array.isArray(arrangement.items)
  )
}

function isValidInbox(inbox: unknown): boolean {
  return (
    isRecord(inbox) && Array.isArray(inbox.proposals) && isRecord(inbox.counts)
  )
}

export function isDocumentStart(
  start: DocumentStart | null | undefined,
): start is DocumentStart {
  if (
    start?.version !== 1 ||
    typeof start.url !== 'string' ||
    !start.account ||
    !start.status ||
    !start.about ||
    !start.presentation ||
    (start.scans !== undefined && !isValidScanFeed(start.scans)) ||
    (start.openProposals !== undefined && !isValidInbox(start.openProposals))
  ) {
    return false
  }
  switch (start.page) {
    case 'library':
      return (
        hasPath(start.url, '/') &&
        isNarrowing(start) &&
        Boolean(start.grid && start.home)
      )
    case 'series':
      return (
        Number.isSafeInteger(start.seriesId) &&
        start.seriesId > 0 &&
        isNarrowing(start) &&
        hasPath(start.url, `/series/${start.seriesId}`) &&
        isRecord(start.series) &&
        isRecord(start.series.series) &&
        Array.isArray(start.series.works)
      )
    case 'workCuration':
      return (
        typeof start.slug === 'string' &&
        start.slug.length > 0 &&
        isWorkCurationUrl(start.url, start.slug) &&
        Boolean(
          start.curation &&
            start.curation.slug === start.slug &&
            Array.isArray(start.curation.editions),
        )
      )
    case 'proposals':
      return hasPath(start.url, '/proposals') && isValidInbox(start.proposals)
    case 'account':
      return (
        hasPath(start.url, '/account') &&
        Array.isArray(start.keys) &&
        Array.isArray(start.sessions) &&
        isValidArrangement(start.arrangement) &&
        typeof start.catalogOrigin === 'string'
      )
    case 'about':
      return (
        hasPath(start.url, '/about') && typeof start.catalogOrigin === 'string'
      )
    case 'configLibraries':
      return (
        hasPath(start.url, '/config/libraries') &&
        Array.isArray(start.libraries)
      )
    case 'configRules':
      return (
        hasPath(start.url, '/config/rules') &&
        Array.isArray(start.rules?.rules) &&
        Array.isArray(start.rules.complaints) &&
        Array.isArray(start.roots?.roots) &&
        isValidInbox(start.acceptedProposals)
      )
    case 'configUsers':
      return (
        hasPath(start.url, '/config/users') &&
        Array.isArray(start.users?.users) &&
        Array.isArray(start.libraries)
      )
    case 'configBackup':
      return (
        hasPath(start.url, '/config/backup') &&
        Array.isArray(start.backups?.backups)
      )
    case 'configSplitEditions':
      return (
        hasPath(start.url, '/config/split-editions') &&
        Array.isArray(start.splitEditions?.editions)
      )
    default:
      return false
  }
}

/** The gated route tree under either a static router or the tab's router. */
export function AppTree({ initial }: { initial?: InitialDocument }) {
  return createElement(
    Gate,
    { initialAccount: initial?.account },
    createElement(
      DocumentPreferences,
      { value: initial?.presentation },
      createElement(AppRoutes, { initial }),
    ),
  )
}

export function documentAnswers(
  start: DocumentStart,
): ReadonlyArray<readonly [Read<unknown>, unknown]> {
  const common: Array<readonly [Read<unknown>, unknown]> = [
    [LIBRARY_STATUS, start.status],
    [ABOUT, start.about],
  ]
  if (start.openProposals !== undefined && start.page !== 'proposals') {
    common.push([OPEN_PROPOSALS, start.openProposals])
  }
  switch (start.page) {
    case 'library': {
      const [grid, home] = libraryReads(narrowOf(start))
      return [...common, [grid, start.grid], [home, start.home]]
    }
    case 'series':
      return [
        ...common,
        [seriesRead(start.seriesId, narrowOf(start)), start.series],
      ]
    case 'workCuration':
      return [...common, [workCurationRead(start.slug), start.curation]]
    case 'proposals':
      return [...common, [OPEN_PROPOSALS, start.proposals]]
    case 'account':
      return [
        ...common,
        [KEYS, start.keys],
        [SESSIONS, start.sessions],
        [LIBRARY_ARRANGEMENT, start.arrangement],
      ]
    case 'about':
      return common
    case 'configLibraries':
      return [...common, [LIBRARIES, { libraries: start.libraries }]]
    case 'configRules':
      return [
        ...common,
        [RULES, start.rules],
        [ROOTS, start.roots],
        [ACCEPTED_PROPOSALS, start.acceptedProposals],
      ]
    case 'configUsers':
      return [
        ...common,
        [USERS, start.users],
        [LIBRARIES, { libraries: start.libraries }],
      ]
    case 'configBackup':
      return [...common, [BACKUPS, start.backups]]
    case 'configSplitEditions':
      return [...common, [SPLIT_EDITIONS, start.splitEditions]]
  }
}

/** Builds a snapshot without accessing the tab's read store. */
export function prepareDocument(start: DocumentStart): PreparedReads {
  return new Map(
    documentAnswers(start).map(([read, answer]) => [
      read.address,
      { answer, stale: false, failure: undefined },
    ]),
  )
}

export function initialDocument(
  start: DocumentStart,
  reads = prepareDocument(start),
): InitialDocument {
  const common: InitialDocument = {
    account: start.account,
    reads,
    presentation: start.presentation,
    scans: start.scans,
  }
  if (start.page === 'account' || start.page === 'about') {
    return { ...common, catalogOrigin: start.catalogOrigin }
  }
  if (start.page === 'library') {
    return {
      ...common,
      libraryOrder: start.titleOrder && {
        grid: start.grid,
        keys: start.titleOrder,
      },
    }
  }
  return common
}

export async function hydrateDocument(
  root: HTMLElement,
  start: DocumentStart,
): Promise<Root> {
  await preloadDocumentRoute(start.page)
  const reads = prepareDocument(start)
  seedReads(
    reads,
    documentAnswers(start).map(([read]) => read),
  )
  if (start.scans !== undefined) {
    seedScanFeed(start.scans)
  }
  return hydrateRoot(
    root,
    createElement(
      StrictMode,
      null,
      createElement(
        BrowserRouter,
        null,
        createElement(AppTree, {
          initial: initialDocument(start, reads),
        }),
      ),
    ),
  )
}

/** Takes the server's seed once. A missing or incompatible seed uses the SPA. */
export function takeDocumentStart(): DocumentStart | undefined {
  const element = document.getElementById('document-start')
  if (element === null) return undefined
  element.remove()
  try {
    const start = JSON.parse(element.textContent ?? '') as DocumentStart | null
    if (
      isDocumentStart(start) &&
      start.url === window.location.pathname + window.location.search
    ) {
      return start
    }
  } catch {
    // The ordinary app can still load without the document snapshot.
  }
}
