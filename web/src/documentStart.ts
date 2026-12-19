import { createElement, StrictMode } from 'react'
import { hydrateRoot, type Root } from 'react-dom/client'
import { BrowserRouter } from 'react-router'
import type { About } from './about'
import type { ApiKey, Me, SessionRow } from './api'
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
  SeriesDetail,
  WorkCard,
} from './library'
import {
  ABOUT,
  KEYS,
  LIBRARIES,
  LIBRARY_STATUS,
  libraryReads,
  SESSIONS,
  seriesRead,
  workCurationRead,
} from './pageReads'
import { type PreparedReads, seedReads } from './reads'
import { preloadDocumentRoute } from './routeChunks'
import { AppRoutes, type InitialDocument } from './Routes'
import { type ScanFeed, seedScanFeed } from './scanFeed'
import type { WorkCuration } from './workCuration'

interface DocumentCommon {
  version: 1
  url: string
  account: Me
  status: LibraryStatus
  about: About
  presentation: DocumentPresentation
}

interface LibraryDocument {
  page: 'library'
  library: number | null
  grid: Grid
  home: HomeLists
  scans?: ScanFeed
  titleOrder?: string[]
}

interface SeriesDocument {
  page: 'series'
  id: number
  library: number | null
  series: SeriesDetail
  works: WorkCard[]
  scans?: ScanFeed
}

interface WorkCurationDocument {
  page: 'workCuration'
  slug: string
  curation: WorkCuration
  scans?: ScanFeed
}

interface AccountDocument {
  page: 'account'
  keys: ApiKey[]
  sessions: SessionRow[]
  catalogOrigin: string
}

interface ConfigLibrariesDocument {
  page: 'configLibraries'
  libraries: Library[]
  scans: ScanFeed
}

export type DocumentStart = DocumentCommon &
  (
    | LibraryDocument
    | SeriesDocument
    | WorkCurationDocument
    | AccountDocument
    | ConfigLibrariesDocument
  )

function isSeriesUrl(url: string, id: number): boolean {
  const path = url.split('?')[0]
  if (!path.startsWith('/series/')) return false
  const raw = path.slice('/series/'.length)
  return /^\d+$/.test(raw) && Number(raw) === id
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

export function isDocumentStart(
  start: DocumentStart | null | undefined,
): start is DocumentStart {
  if (
    start?.version !== 1 ||
    typeof start.url !== 'string' ||
    !start.account ||
    !start.status ||
    !start.about ||
    !start.presentation
  ) {
    return false
  }
  switch (start.page) {
    case 'library':
      return (
        (start.url === '/' || start.url.startsWith('/?')) &&
        Boolean(start.grid && start.home)
      )
    case 'series':
      return (
        typeof start.id === 'number' &&
        Number.isSafeInteger(start.id) &&
        start.id >= 0 &&
        (start.library === null ||
          (typeof start.library === 'number' &&
            Number.isSafeInteger(start.library) &&
            start.library > 0)) &&
        isSeriesUrl(start.url, start.id) &&
        Boolean(start.series && Array.isArray(start.works))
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
    case 'account':
      return (
        (start.url === '/account' || start.url.startsWith('/account?')) &&
        Array.isArray(start.keys) &&
        Array.isArray(start.sessions) &&
        typeof start.catalogOrigin === 'string'
      )
    case 'configLibraries':
      return (
        (start.url === '/config/libraries' ||
          start.url.startsWith('/config/libraries?')) &&
        Array.isArray(start.libraries) &&
        typeof start.scans?.ended === 'number' &&
        Array.isArray(start.scans.libraries)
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

function documentAnswers(start: DocumentStart) {
  const common = [
    [LIBRARY_STATUS, start.status],
    [ABOUT, start.about],
  ] as const
  if (start.page === 'account') {
    return [...common, [KEYS, start.keys], [SESSIONS, start.sessions]] as const
  }
  if (start.page === 'configLibraries') {
    return [...common, [LIBRARIES, { libraries: start.libraries }]] as const
  }
  if (start.page === 'series') {
    return [
      ...common,
      [
        seriesRead(start.id, start.library ?? undefined),
        { series: start.series, works: start.works },
      ],
    ] as const
  }
  if (start.page === 'workCuration') {
    return [...common, [workCurationRead(start.slug), start.curation]] as const
  }
  const [grid, home] = libraryReads(start.library ?? undefined)
  return [...common, [grid, start.grid], [home, start.home]] as const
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
  const common = {
    account: start.account,
    reads,
    presentation: start.presentation,
  }
  if (start.page === 'account') {
    return { ...common, catalogOrigin: start.catalogOrigin }
  }
  if (
    start.page === 'configLibraries' ||
    start.page === 'series' ||
    start.page === 'workCuration'
  ) {
    return { ...common, scans: start.scans }
  }
  return {
    ...common,
    scans: start.scans,
    libraryOrder: start.titleOrder && {
      grid: start.grid,
      keys: start.titleOrder,
    },
  }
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
  if (start.page !== 'account' && start.scans !== undefined) {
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
