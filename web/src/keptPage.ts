import {
  type Context,
  type ContextType,
  createContext,
  useCallback,
  useContext,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from 'react'
import {
  type Location,
  matchPath,
  matchRoutes,
  NavigationType,
  parsePath,
  UNSAFE_LocationContext,
} from 'react-router'
import { beneathAddress } from './back'
import { readsSeriesUnder } from './browseModule'
import {
  ABOUT,
  LIBRARY_STATUS,
  seriesPageRead,
  workCurationRead,
} from './pageReads'
import { drawnAddresses, hold, type Read, readSet } from './reads'

/**
 * How many library pages stay mounted, hidden, under a reader. In effect a
 * switch, 0 or not: a reader is entered from a library page on show, never a
 * hidden one, so any value from 1 keeps that one page, and 2 would not keep
 * the Library view under a series page as well ("C" in spec
 * `2026-11-28-page-under-reader-design.md`).
 */
export const KEPT_PAGES = 1

export const COMIC_READER_PATH = '/read/:work'
export const BOOK_READER_PATH = '/book/:work'
const READER_PATHS = [COMIC_READER_PATH, BOOK_READER_PATH] as const

/** Whether `pathname` is a reader's. */
export function readerAt(pathname: string): boolean {
  return READER_PATHS.some((path) => matchPath(path, pathname) !== null)
}

/** The work the reader at `pathname` shows, as the address spells it. */
function workRead(pathname: string): string | undefined {
  for (const path of READER_PATHS) {
    const work = matchPath(path, pathname)?.params.work
    if (work !== undefined) return work
  }
}

/** What the router hands a render: a location and how it was reached. */
export type LocationValue = ContextType<typeof UNSAFE_LocationContext>

/** A location the router delivered, with its history entry's `idx` where the router set one. */
export interface Arrival {
  readonly at: LocationValue
  readonly idx: number | undefined
}

/**
 * The page slot's page. `id` keys its tree, so a new id is a new mount. A
 * hidden page reads `at` as its location: the entry it was kept from, or one
 * built from `address`, the whole address a reader's mark named.
 */
export interface Page {
  readonly id: number
  readonly hidden: boolean
  readonly at?: LocationValue
  readonly address?: string
}

/**
 * The page slot's state: its page; `pending`, the address a reader's mark
 * names that no page is built for yet; `drawn`, whether the reader on screen
 * has drawn its first page; `reveals`, how many times a hidden page was shown
 * again; `nextId`, the id the next new page takes; `last`, the arrival the
 * next one comes from.
 */
export interface Pages {
  readonly page?: Page
  readonly pending?: string
  readonly drawn: boolean
  readonly reveals: number
  readonly nextId: number
  readonly last: Arrival
}

/** The page slot's state for the location a tab opens at. */
export function firstPages(arrival: Arrival): Pages {
  const start = { drawn: false, reveals: 0, nextId: 0, last: arrival }
  if (!readerAt(arrival.at.location.pathname))
    return { ...start, page: { id: 0, hidden: false }, nextId: 1 }
  // A mark without its address is an older build's, and keeps nothing: the
  // path alone would draw the page without the query that picks what it shows.
  return { ...start, pending: beneathAddress(arrival.at.location.state) }
}

/** The page slot's state once the router delivers `arrival`. */
export function arrive(
  pages: Pages,
  arrival: Arrival,
  putsUnder: boolean,
): Pages {
  const { location } = arrival.at
  const next = readerAt(location.pathname)
    ? marked(underReader(pages, arrival, putsUnder), location.state)
    : atLibraryPage(pages, arrival)
  return { ...next, last: arrival }
}

/** `pages` once the reader on screen has drawn its first page. */
export function readerDrew(pages: Pages): Pages {
  return { ...pages, drawn: true }
}

/** `pages` with the page pending at `address` built, hidden; unchanged where it is no longer pending. */
export function buildPage(pages: Pages, address: string): Pages {
  // The reads behind a build land after the router may have moved on: a Back
  // shows the page as an arrival does, and a mark naming another address
  // waits for its own reads.
  if (pages.pending !== address || !readerAt(pages.last.at.location.pathname))
    return pages
  const { pathname = '/', search = '' } = parsePath(address)
  return {
    ...pages,
    page: {
      id: pages.nextId,
      hidden: true,
      address,
      // The entry was never drawn here (O431's replace, or a reload), so its
      // key is unknown and the return to it is matched by `address`.
      at: {
        location: { pathname, search, hash: '', state: null, key: 'kept' },
        navigationType: NavigationType.Pop,
      },
    },
    pending: undefined,
    nextId: pages.nextId + 1,
  }
}

/** The state under a reader just arrived at, before its mark is read. */
function underReader(pages: Pages, to: Arrival, putsUnder: boolean): Pages {
  const from = pages.last.at.location.pathname
  // The same reader's own replace (its mark's stamp) and push (O431's
  // rewrite) leave what is under it, and what it has drawn. A replace by the
  // work's other reader leaves what is under it too, but has drawn nothing.
  if (from === to.at.location.pathname) return pages
  let page = pages.page
  if (!readerAt(from)) page = pushedOver(pages, to, putsUnder)
  else {
    const address = beneathAddress(to.at.location.state)
    const kept =
      address === undefined
        ? to.at.navigationType === NavigationType.Replace &&
          workRead(from) === workRead(to.at.location.pathname)
        : page !== undefined && address === addressOf(page)
    if (!kept) page = undefined
  }
  return {
    ...pages,
    page,
    pending: undefined,
    drawn: false,
  }
}

/** The page a reader arriving from a library page hides under itself, if it keeps it. */
function pushedOver(
  pages: Pages,
  to: Arrival,
  putsUnder: boolean,
): Page | undefined {
  const { page, last: from } = pages
  if (page === undefined) return undefined
  const hidden = page.hidden ? 1 : 0
  if (hidden >= KEPT_PAGES) return undefined
  if (!keepable(from.at.location.pathname, putsUnder)) return undefined
  if (!entered(from, to)) return undefined
  return { id: page.id, hidden: true, at: from.at }
}

/**
 * Whether a library page stays under a reader opened from it: a series page,
 * or the Library view under "Where you came from". Under "Series page" a
 * reader opened from the Library view puts its series page under itself
 * (O431), so the view is not the entry under it.
 */
function keepable(pathname: string, putsUnder: boolean): boolean {
  return (
    matchPath('/series/:id', pathname) !== null ||
    matchPath('/works/:slug', pathname) !== null ||
    (pathname === '/' && !putsUnder)
  )
}

/** Whether `to` is a reader entered over `from`, so that `from` is the entry under it. */
function entered(from: Arrival, to: Arrival): boolean {
  switch (to.at.navigationType) {
    case NavigationType.Push:
      return true
    // Only a Forward, one entry on, comes back over the entry the reader
    // was pushed from; any other POP leaves an entry under it that the app
    // did not keep, and a replace leaves none.
    case NavigationType.Pop:
      return (
        from.idx !== undefined &&
        to.idx !== undefined &&
        from.idx === to.idx - 1
      )
    default:
      return false
  }
}

/**
 * `pages` once the reader's mark is read: a page kept or pending for another
 * address than the mark's is not the entry under the reader, and would show
 * on a Back to an entry it is not. A mark naming the address already pending
 * leaves it pending, as no page is built while one is.
 */
function marked(pages: Pages, state: unknown): Pages {
  const address = beneathAddress(state)
  if (address === undefined) return pages
  if (pages.page !== undefined && addressOf(pages.page) === address)
    return pages
  return { ...pages, page: undefined, pending: address }
}

/** The state at a library page just arrived at. */
function atLibraryPage(pages: Pages, to: Arrival): Pages {
  const { page } = pages
  const fromReader = readerAt(pages.last.at.location.pathname)
  if (fromReader && page?.hidden && returnsTo(page, to))
    return {
      ...pages,
      page: { id: page.id, hidden: false },
      pending: undefined,
      drawn: false,
      reveals: pages.reveals + 1,
    }
  if (!fromReader && page !== undefined && !page.hidden) return pages
  return {
    ...pages,
    page: { id: pages.nextId, hidden: false },
    pending: undefined,
    drawn: false,
    nextId: pages.nextId + 1,
  }
}

/**
 * Whether `to` is a POP back to the entry `page` stands for. A page kept from
 * an entry the app drew is known by that entry's key; a built page's entry
 * was never drawn here, so only its address names it.
 */
function returnsTo(page: Page, to: Arrival): boolean {
  if (to.at.navigationType !== NavigationType.Pop) return false
  const { location } = to.at
  return page.address === undefined
    ? page.at?.location.key === location.key
    : page.address === pathAndQuery(location)
}

/** The address a page stands for. */
function addressOf(page: Page): string | undefined {
  return page.address ?? (page.at && pathAndQuery(page.at.location))
}

function pathAndQuery(location: Location): string {
  return `${location.pathname}${location.search}`
}

/** The page slot as `AppRoutes` draws it. */
export interface KeptPages {
  /**
   * The slot's page, with the location its routes read: the router's while
   * it is shown, the one it was kept or built at while it is hidden.
   */
  readonly page: (Page & { at: LocationValue }) | undefined
  /** `Pages.reveals`, for `pageSlot.ts`'s `Reveals`. */
  readonly reveals: number
  /** What the reader on screen calls once it has drawn its first page. */
  readonly readerDrawn: () => void
}

/**
 * The page slot, carried through each location the router delivers. The
 * arrival is applied in render, so the commit that draws a reader already
 * hides the page under it and the one that leaves it already shows the
 * page: from an effect, a frame would draw both, or the page's old tree.
 */
export function useKeptPages(): KeptPages {
  const routed = useContext(UNSAFE_LocationContext)
  const [pages, setPages] = useState(() => firstPages(arrivalAt(routed)))
  let now = pages
  if (pages.last.at !== routed) {
    now = arrive(pages, arrivalAt(routed), readsSeriesUnder())
    setPages(now)
  }
  const readerDrawn = useCallback(() => setPages(readerDrew), [])
  const build = useCallback(
    (address: string) => setPages((current) => buildPage(current, address)),
    [],
  )
  useBuild(now.drawn ? now.pending : undefined, build)
  useHeldWhileHidden(now.page)
  const { page } = now
  return {
    // A shown page carries no `at`: it reads the router's location.
    page: page && { ...page, at: page.at ?? routed },
    reveals: now.reveals,
    readerDrawn,
  }
}

/** `at` with its history entry's `idx`, which `BrowserRouter` writes into `window.history.state`. */
function arrivalAt(at: LocationValue): Arrival {
  const idx =
    typeof window === 'undefined'
      ? undefined
      : (window.history.state as { idx?: unknown } | null)?.idx
  return { at, idx: typeof idx === 'number' ? idx : undefined }
}

/**
 * What a series page at `address` draws from the store in its first render:
 * its series, and the shell's library status and version label. A page
 * mounted hidden runs no effect, so it reads nothing itself until shown; one
 * of these missing would draw a loading state there, or pop in on the reveal.
 * View's reading direction is left out: its menu is closed on the reveal.
 */
function builtReads(address: string): Read<unknown>[] {
  const { pathname = '/', search = '' } = parsePath(address)
  const id = matchPath('/series/:id', pathname)?.params.id
  // `matchRoutes` decodes `%XX` params identically to `<Routes>` / `useParams()`,
  // whereas `matchPath` leaves non-slash percent escapes encoded.
  const slug = matchRoutes([{ path: '/works/:slug' }], pathname)?.[0]?.params
    .slug
  const reads: (Read<unknown> | undefined)[] = [
    seriesPageRead(id, new URLSearchParams(search)),
    slug ? workCurationRead(slug) : undefined,
    LIBRARY_STATUS,
    ABOUT,
  ]
  return reads.filter((r) => r !== undefined)
}

/**
 * Builds the page pending at `address` once its reads have landed, holding
 * them past the idle bound meanwhile; `address` is `undefined` until the
 * reader on screen has drawn its first page, so the page's reads and covers
 * never hold up the reader's own. `buildPage` refuses reads that land once
 * the reader has gone or the address has changed, so a Back before they land
 * draws the page as an arrival does, and the reads still out mount nothing.
 */
function useBuild(
  address: string | undefined,
  build: (address: string) => void,
): void {
  useEffect(() => {
    if (address === undefined) return
    const reads = builtReads(address)
    const release = hold(reads.map((r) => r.address))
    void readSet(reads).then(() => build(address))
    return release
  }, [address, build])
}

/**
 * Keeps the reads of a page hidden under a reader past the store's idle
 * bound while it is hidden: its subscriptions go as it is hidden, yet it
 * draws those entries again when shown.
 */
function useHeldWhileHidden(page: Page | undefined): void {
  const hidden = page?.hidden ? page.id : undefined
  const built = page?.hidden ? page.address : undefined
  const taken = useRef<() => void>(undefined)
  // Taken in a layout effect: the hiding commit runs layout effects before
  // its passive cleanups unsubscribe the page, so `drawnAddresses` still
  // names a kept page's addresses. A built page has drawn nothing, and what
  // is drawn as it is built is the reader's, so it holds the addresses it
  // was built from, before the build's own hold lets go in that commit's
  // passive cleanups.
  useLayoutEffect(() => {
    if (hidden === undefined) return
    taken.current = hold(
      built === undefined
        ? drawnAddresses()
        : builtReads(built).map((r) => r.address),
    )
  }, [hidden, built])
  // Let go in a passive cleanup, which React runs in the same flush as the
  // shown page's subscriptions, just before them, so no landing can trim
  // between the two.
  // biome-ignore lint/correctness/useExhaustiveDependencies: `hidden` and `built` are the trigger: the hold lasts while that page is hidden.
  useEffect(() => {
    const release = taken.current
    taken.current = undefined
    return release
  }, [hidden, built])
}

/** What a reader calls once it has drawn its first page; a no-op outside `AppRoutes`. */
export const ReaderDrawn: Context<() => void> = createContext<() => void>(
  () => undefined,
)
