/**
 * The `/api/library/*` browse API. Knows HTTP; knows nothing about screens.
 *
 * Spec C1 §5 and §5.5. Separate from `api.ts` — which is the *reader's* API,
 * sidecars and pages and positions — because the two share a session and
 * nothing else: no browse screen touches a resolver, and no reader screen
 * reads a series. They share `getJson`, so the 401 rule is one rule.
 *
 * The chip and sort helpers are here rather than in a component because
 * §7 declines a `?sort=` round trip, which makes "which series and books does
 * this chip keep" a pure function over data the browser already holds — and a
 * pure function is the part worth testing.
 */
import { getJson, sendJson } from './api'
import type { ArrangementItem } from './arrangement'
import type { CoverKey, MarkAction } from './coverSelection'
import type { SeriesTitle } from './metadata'
import { PHONE_LAYOUT_PARTS } from './phoneLayout'

export interface EditionCard {
  key: string
  label: string
  members: number
  pages: number
  /**
   * How many of `members` have left the disk since the last scan — O62,
   * spec C1 §8's empty state. `0` on every edition until a file actually
   * goes missing; never negative and never greater than `members`.
   */
  missing: number
  /** A reflowable EPUB, read as text; its `pages` count its text blocks. */
  book?: boolean
  /** Primary author extracted from book metadata, when present. */
  author?: string
  /**
   * Page 0's cover address, `/api/works/{work}/{edition}/pages/0/thumb?v=…`,
   * as the server builds it: `v` names the bytes, which lets the route mark
   * the image `immutable`, and `coverSources` adds the size. `null`: the
   * edition has no page.
   */
  cover: string | null
  /**
   * Whether this edition holds a custom cover of its own. Sent to an
   * administrator by `work()` alone, and absent everywhere else.
   */
  custom_cover?: boolean
}

/** One edition pair's alignment — only `work()` carries these. */
export interface AlignmentCard {
  from: string
  to: string
  verdict: string | null
  slots: number | null
  paired: number | null
}

/** Where a reader stands in an edition: the page, and how far through it is. */
export interface WorkPlace {
  page: number
  percent: number
}

/** The comic issue a work is: `browse.rs`'s `IssueCard`. */
export interface WorkIssue {
  /** Its number as shown: `236`, `23.1`, `24A` or `-1`. */
  number: string
  /** The title in its file's name, without the number. */
  title: string
  /** Which of its series' issues it runs on with, `null` in no series. */
  track: number | null
  /**
   * `#236`, which stands for it as `Vol. 4` does for a volume; `null` where
   * its series' issues have several titles, which only its title tells apart.
   */
  tag: string | null
}

export interface WorkCard {
  id: number
  slug: string
  title: string
  /** Primary author of the opening edition (or first edition carrying one). */
  author?: string
  volume: number | null
  /** A range's last volume (`v01–03` ends at 3), `null` for a single volume. */
  volume_end?: number | null
  aligned: boolean
  pages: number
  editions: EditionCard[]
  /**
   * The edition this caller's reader will open — O84, and **not** the hub.
   *
   * `startup.ts` restores the stored position's edition when the resolver
   * knows it and the hub otherwise, so the server computes the same rule and
   * sends the answer rather than the ingredients. It is a key of one of
   * `editions` whenever the grant shows that edition; see `unreadable`.
   */
  opens: string
  /**
   * Whether this reader holds no position on the work in any edition: the
   * Unread chip's question for a work, as `SeriesCard.unread` counts it for
   * a series.
   */
  unread: boolean
  /**
   * Whether this reader's newest position on the work proves the end of that
   * edition under the account's grant.
   */
  finished?: boolean
  /**
   * Where this reader stands in a part-read work's opening edition (O132).
   * Absent, never null, when the work is not part-read or has no place.
   */
  place?: WorkPlace
  /** Absent, never null, for a work that is no comic issue. */
  issue?: WorkIssue
  /**
   * `WorkIssue.track` for a book with no number that its directory's reading
   * order places among the issues. Absent for any other work and for an issue.
   */
  issue_track?: number
  /** The volume's mark-as-unread clear id, when one exists. */
  cleared?: string
  /**
   * Whether this work holds a custom cover of its own. Sent to an
   * administrator by `work()` alone, and absent everywhere else.
   */
  custom_cover?: boolean
}

export interface WorkDetail extends WorkCard {
  alignments: AlignmentCard[]
  /**
   * The series this work is filed in; `null` for an unfiled work, which has
   * no series page (spec C1 §5.4).
   */
  series: { id: number; title: string } | null
  /** Present and `true` for browser administrators, signaling `/works/:slug` curation. */
  curation?: boolean
}

export interface SeriesCard {
  id: number
  title: string
  /** Primary author of the series' cover edition, when present. */
  author?: string
  works: number
  editions: number
  /** Works with at least one alignment — §3's `⇄ 3` mark. */
  aligned: number
  /** The highest `work.id` in the series; §5.5's recency proxy. */
  added: number
  /** Works with no position for this reader. */
  unread: number
  /** Works in this series whose newest position is finished for this reader. */
  finished?: number
  /**
   * The cover address of the edition the series' cover is taken from, as
   * `EditionCard.cover`. `null`: no edition of the series is visible to this
   * caller, or the one the cover is taken from has no page; the tile draws
   * the missing-cover box and asks for nothing.
   */
  cover: string | null
  /**
   * Whether this series holds a custom cover of its own. Sent to an
   * administrator by `oneSeries()` alone, and absent everywhere else.
   */
  custom_cover?: boolean
}

/**
 * One series as `/api/library/series/{id}` answers it: the tile, and every
 * title the series holds (O83).
 *
 * `titles` is the list `metadata.ts`'s `patchSeries` sends and the server
 * replaces whole, in the order it was written, derivation's own title
 * included — `title` above is only the primary title. `primary` is
 * always present here, `false` included. The grid and search answer a
 * `SeriesCard`, without it.
 */
export interface SeriesDetail extends SeriesCard {
  titles: Required<SeriesTitle>[]
}

/** A grid, or a search over one: series, and the works that belong to none. */
export interface Grid {
  series: SeriesCard[]
  unfiled: WorkCard[]
}

/** One entry in a search response's interleaved relevance order. */
export type SearchHitRef =
  | { kind: 'series'; id: number }
  | { kind: 'unfiled'; slug: string }

export interface SearchHits extends Grid {
  /** Echoed back, so §8's empty state can name what was searched. */
  query: string
  /** Interleaved server relevance order; absent on older servers or minimal fixtures. */
  order?: readonly SearchHitRef[]
}

export interface HomeLists {
  continuing: WorkCard[]
  added: WorkCard[]
  read: WorkCard[]
}

/**
 * One library, as `/api/library/status` lists it — spec F §3. `scanned` says
 * whether any of its directories has been walked and holds a last scan, so a
 * library's page with nothing on it can say "not read yet" rather than
 * "nothing here".
 */
export interface LibraryEntry {
  id: number
  name: string
  scanned: boolean
}

export interface LibraryStatus {
  libraries: LibraryEntry[]
  /**
   * This account's arrangement of `libraries`, read against what it sees
   * now. It keeps an empty group and a group whose libraries are all hidden,
   * which `sidebarRows` leaves out.
   */
  arrangement: ArrangementItem[]
  /**
   * The account sees only the libraries granted to it. With no library
   * listed, this is what tells an account granted none from a server that
   * has none: the first waits on a grant, the second on a library being
   * made.
   */
  restricted: boolean
}

/**
 * The library a `?library=` value names: `undefined` where there is no
 * value, and `'invalid'` where the value is no library id.
 *
 * **Every screen that reads the parameter reads it through this**, the
 * library page, the sidebar's mark and Search's narrowing alike, so that no
 * two of them take one URL to mean different things. An id is a positive
 * decimal integer with no leading zero, the form the sidebar's links write;
 * `Number` would read `01` as 1, an empty value as 0 and `abc` as `NaN`.
 */
export function libraryParam(
  raw: string | null,
): number | undefined | 'invalid' {
  if (raw === null) return undefined
  return /^[1-9]\d*$/.test(raw) ? Number(raw) : 'invalid'
}

/**
 * What a page is narrowed to: one library, or one of the account's groups of
 * libraries, which the server answers for as the libraries in it together.
 */
export type Narrow = { library: number } | { group: number }

/**
 * The narrowing an address's `?library=` and `?group=` name: `undefined`
 * where neither is there, and `'invalid'` where a value is no id by
 * `libraryParam`'s rule or where both keys are there, whatever they hold,
 * since the API refuses the two together. The library and series pages,
 * their links and the reader read the two keys through this, so that none
 * of them takes one address to mean another narrowing.
 */
export function narrowParam(
  params: URLSearchParams,
): Narrow | undefined | 'invalid' {
  if (params.has('library') && params.has('group')) return 'invalid'
  const group = libraryParam(params.get('group'))
  if (group !== undefined) return group === 'invalid' ? group : { group }
  const library = libraryParam(params.get('library'))
  return typeof library === 'number' ? { library } : library
}

/** Whether `a` and `b` narrow to the same thing; `undefined` is none. */
export function sameNarrow(a?: Narrow, b?: Narrow): boolean {
  if (a === undefined || b === undefined) return a === b
  return 'group' in a
    ? 'group' in b && a.group === b.group
    : 'library' in b && a.library === b.library
}

/**
 * `path` narrowed to one library or group, or as it is for every library.
 * Exported for `pageReads.ts`, whose store addresses must be the paths these
 * calls send, and for `SeriesGrid.tsx`, whose tiles write a series page's
 * narrowing as the page sends it on.
 */
export const narrowedTo = (path: string, narrow?: Narrow) =>
  narrow === undefined
    ? path
    : `${path}${path.includes('?') ? '&' : '?'}${
        'group' in narrow
          ? `group=${narrow.group}`
          : `library=${narrow.library}`
      }`

export async function markCovers(
  action: MarkAction,
  keys: ReadonlySet<CoverKey>,
  narrow?: Narrow,
): Promise<void> {
  const works: number[] = []
  const series: number[] = []
  for (const key of keys) {
    const [kind, id] = key.split(':')
    if (kind === 'book') works.push(Number(id))
    else series.push(Number(id))
  }
  await sendJson(narrowedTo('/api/library/marks', narrow), 'POST', {
    action,
    works,
    series,
  })
}

export const home = (narrow?: Narrow, isResponseCurrent?: () => boolean) =>
  getJson<HomeLists>(narrowedTo('/api/library/home', narrow), isResponseCurrent)

export const grid = (narrow?: Narrow, isResponseCurrent?: () => boolean) =>
  getJson<Grid>(narrowedTo('/api/library/series', narrow), isResponseCurrent)

/**
 * Series `id`, or only what `narrow` holds of it: a series opened from a
 * library's or a group's page counts and lists what that page's tile
 * counted (spec §3.6).
 */
export const oneSeries = (id: number, narrow?: Narrow) =>
  getJson<{ series: SeriesDetail; works: WorkCard[] }>(
    narrowedTo(`/api/library/series/${id}`, narrow),
  )

/**
 * The long edges a library cover is offered at — O133. The browser picks one
 * by the width the cover is drawn at and the screen's density.
 *
 * **The server holds the same three** (`cover.rs`'s `COVER_LONG_EDGES`): the
 * tile route sizes page 0 to those and to nothing else, and answers any other
 * `w` with the 160 px tile, so a size added here alone would draw a blurry
 * cover rather than fail.
 */
const COVER_LONG_EDGES = [256, 512, 768] as const

/**
 * A cover address at each of `COVER_LONG_EDGES`, for an `<img>`'s `src` and
 * `srcSet`. Each is described by its width in a cover's 2:3 box: a cover is
 * drawn at whatever width the slider sets, so a density alone cannot say
 * which it needs, and `coverSizes` gives the width. The server's addresses
 * carry `?v=`, so the size goes after it.
 */
export function coverSources(url: string): { src: string; srcSet: string } {
  const at = (edge: number) => `${url}${url.includes('?') ? '&' : '?'}w=${edge}`
  return {
    src: at(COVER_LONG_EDGES[0]),
    srcSet: COVER_LONG_EDGES.map(
      (edge) => `${at(edge)} ${Math.round((edge * 2) / 3)}w`,
    ).join(', '),
  }
}

/**
 * `sizes` for a cover drawn `size` px wide. In the phone layout a cover fills
 * its column, a width `sizes` cannot write, so it names one the column never
 * reaches: a column two covers and a gap wide would hold a second cover, and
 * the gap is at most 1rem, which 32 px holds up to a 32 px root. A guess under
 * the column would draw a filled cover blurred. The layout's condition goes in
 * as one entry per part, since `or` inside `sizes` could not be checked in
 * every browser the app runs in.
 */
export function coverSizes(size: number): string {
  const filled = 2 * size + 32
  return [
    ...PHONE_LAYOUT_PARTS.map((part) => `${part} ${filled}px`),
    `${size}px`,
  ].join(', ')
}

/**
 * How many covers a page's first screen can show, in a window `width` by
 * `height` px with covers `coverSize` px wide: `grid` for a grid of tiles,
 * `row` for the Continue row's one row of cards. Those load eagerly, since a
 * page drawn hidden would show its first screen's covers missing when
 * revealed. A bound from the window, as a hidden page has no layout to
 * measure: a tile is at least the cover size wide (`library.css`'s
 * `--tile-min`) and a cover is 2:3, so no more columns fit, and a part-shown
 * row counts as a row. A window narrower than one cover still shows one.
 */
export function firstScreenCovers(
  coverSize: number,
  width: number,
  height: number,
): { grid: number; row: number } {
  const columns = Math.max(1, Math.floor(width / coverSize))
  const rows = Math.ceil(height / (coverSize * 1.5))
  return { grid: columns * rows, row: columns }
}

/**
 * One edition as a single CBZ — spec C2's download route.
 *
 * **A URL, not a fetch.** The series page links to it with a plain
 * `<a download>`: an anchor navigation carries the session cookie like every
 * other browser request, and the browser's own download manager takes the
 * file, where a `fetch`-to-blob would buffer the whole volume in the tab.
 */
export const editionDownload = (slug: string, edition: string) =>
  `/api/works/${encodeURIComponent(slug)}/${encodeURIComponent(edition)}/download`

export const work = (slug: string) =>
  getJson<WorkDetail>(`/api/library/works/${encodeURIComponent(slug)}`)

export const search = (q: string, narrow?: Narrow) =>
  getJson<SearchHits>(
    narrowedTo(`/api/library/search?q=${encodeURIComponent(q)}`, narrow),
  )

export const status = () => getJson<LibraryStatus>('/api/library/status')

export function hasBookEdition(w: WorkCard): boolean {
  return w.editions.some((e) => e.book)
}

/** Where a work opens: the book reader for a work with a book edition. */
export function readerPath(w: WorkCard): string {
  const reader = hasBookEdition(w) ? 'book' : 'read'
  return `/${reader}/${w.slug}`
}

/**
 * Whether nothing this caller can see of `w` can still be opened — O62,
 * spec C1 §8's last empty state.
 *
 * **Here, not on a component**, for the same reason `tileMatchesChip` and
 * `sortedTiles` are below: every reader link in the browse screens is offered
 * from a `WorkCard` a caller already holds, so this is a pure function over
 * data already in memory rather than a fetch, and it is shared because these
 * places need to agree on it — `VolumeTile` (volumes and books alike) and
 * `Series.tsx`'s table, the per-edition download beside each, and
 * `Library.tsx`'s Continue strip. A copy in each would drift the moment one
 * of them "simplified" the guard below without touching its siblings.
 *
 * **The edition that opens, not every edition — O84.** Asking
 * `editions.every(missing > 0)` is right about the case where one edition
 * loses its files and a sibling stays intact, so the volume is still readable
 * through the sibling, and wrong about the volume whose *own* opening edition
 * is the broken one. `w.opens` is the server's answer to "which edition will
 * this caller's reader open", computed from the same rule `reading.ts::restore`
 * applies — the stored position's edition, or the hub. So the guard can ask
 * the only question that matters.
 *
 * **Asking the hub instead would have been cheaper and wrong**, and the
 * Continue strip is where it shows: a reader part-way through the intact
 * sibling of a work whose hub has lost its files would find it gone from the
 * one list that exists to bring them back to it.
 *
 * **An `opens` naming no edition here is not unreadable-by-missing-files.**
 * That happens when the grant hides the hub itself, which leaves the reader
 * broken for an unrelated reason — the resolver has no slots for an edition
 * it was never sent — and is not this guard's question.
 */
export function unreadable(w: WorkCard): boolean {
  const opening = w.editions.find((e) => e.key === w.opens)
  return opening !== undefined && opening.missing > 0
}

/** A grid's tile: a series, or a work in no series (a book). */
export type Tile =
  | { kind: 'series'; series: SeriesCard }
  | { kind: 'book'; work: WorkCard }

/**
 * A grid's series in the answer's order, then its works in no series in
 * theirs: a sort's ties keep this order, a series before a same-titled book.
 */
export function tilesOf(grid: Grid): Tile[] {
  return [
    ...grid.series.map((series): Tile => ({ kind: 'series', series })),
    ...grid.unfiled.map((work): Tile => ({ kind: 'book', work })),
  ]
}

/**
 * Search hits as tiles in the server's interleaved relevance order.
 *
 * When `order` is absent (older server or minimal fixture), preserves the
 * response's `series` then `unfiled` order without alphabetical re-sorting.
 * Duplicate or unknown refs are ignored, and any unreferenced items are
 * appended defensively in response order.
 */
export function searchTilesOf(hits: SearchHits): Tile[] {
  if (!Array.isArray(hits.order)) return tilesOf(hits)
  const remainingSeries = new Map(hits.series.map((s) => [s.id, s]))
  const remainingUnfiled = new Map(hits.unfiled.map((w) => [w.slug, w]))
  const out: Tile[] = []
  for (const ref of hits.order) {
    if (ref === null || typeof ref !== 'object') continue
    if (ref.kind === 'series') {
      const series = remainingSeries.get(ref.id)
      if (series === undefined) continue
      remainingSeries.delete(ref.id)
      out.push({ kind: 'series', series })
    } else if (ref.kind === 'unfiled') {
      const work = remainingUnfiled.get(ref.slug)
      if (work === undefined) continue
      remainingUnfiled.delete(ref.slug)
      out.push({ kind: 'book', work })
    }
  }
  for (const series of remainingSeries.values()) {
    out.push({ kind: 'series', series })
  }
  for (const work of remainingUnfiled.values()) {
    out.push({ kind: 'book', work })
  }
  return out
}

/** The grid's filter chips — §2. */
export type Chip = 'all' | 'multi' | 'unread'

/**
 * Whether a chip keeps this tile. A series' `multi` is `editions > works`
 * **exactly**: a work with no edition is not counted, so the two differ if and
 * only if some work here has a second edition. Its `unread` is
 * `unread === works`, nothing started: `unread > 0` would keep a 14-volume
 * series in the chip after volume 1. A book's `multi` asks for a second
 * edition this caller sees, and its `unread` is the work's own.
 */
export function tileMatchesChip(tile: Tile, chip: Chip): boolean {
  if (tile.kind === 'book') {
    if (chip === 'multi') return tile.work.editions.length > 1
    if (chip === 'unread') return tile.work.unread
    return true
  }
  const { series } = tile
  if (chip === 'multi') return series.editions > series.works
  if (chip === 'unread') return series.unread === series.works
  return true
}

export type Sort = 'title' | 'added'

const titleOf = (tile: Tile) =>
  tile.kind === 'series' ? tile.series.title : tile.work.title

export const coverKeyOfTile = (tile: Tile): CoverKey =>
  tile.kind === 'series' ? `series:${tile.series.id}` : `book:${tile.work.id}`

// First paint matches these against keys read as strings from the document.
export const tileKey: (tile: Tile) => string = coverKeyOfTile

const addedOf = (tile: Tile) =>
  tile.kind === 'series' ? tile.series.added : tile.work.id

/**
 * Titles in the locale's order, with a digit run compared by its value, so
 * `v2` comes before `v10` (O724). Reuse the default collator for client sorts.
 */
const titleOrder = new Intl.Collator(undefined, { numeric: true })

/**
 * A sorted copy, never the caller's array reordered under it. The first
 * paint supplies the browser's locale for `title`. `added` is newest first,
 * by a series' newest work id or a book's own. Ties keep order.
 */
export function sortedTiles(
  tiles: readonly Tile[],
  sort: Sort,
  locale?: string,
): Tile[] {
  if (sort === 'added')
    return [...tiles].sort((a, b) => addedOf(b) - addedOf(a))
  const collator =
    locale === undefined
      ? titleOrder
      : new Intl.Collator(locale, { numeric: true })
  return [...tiles].sort((a, b) => collator.compare(titleOf(a), titleOf(b)))
}

/**
 * The Library view's chip and sort, which its address holds as `?show=` and
 * `?sort=` so that Back, a link and the sidebar's library switch bring them
 * back (spec `2026-10-28-loading-library-design.md` §5.1).
 */
export interface View {
  chip: Chip
  sort: Sort
}

/**
 * The chip and the sort `params` name. A value missing, or naming no chip or
 * sort, is the default, All or Title: an address cannot select what the
 * buttons do not offer.
 */
export function viewIn(params: URLSearchParams): View {
  const show = params.get('show')
  return {
    chip: show === 'multi' || show === 'unread' ? show : 'all',
    sort: params.get('sort') === 'added' ? 'added' : 'title',
  }
}

/**
 * A copy of `params` naming `view`, every other parameter kept. A default is
 * left out, so choosing All or Title gives the address the view had before
 * anything was chosen. The parameters are put in the order of their names,
 * so one view has one address whichever was pressed first: the sidebar's
 * link to the view shown, which this writes too, is then the address shown,
 * and React Router makes it a replace, which adds no entry.
 */
export function withView(params: URLSearchParams, view: View): URLSearchParams {
  const next = new URLSearchParams(params)
  if (view.chip === 'all') next.delete('show')
  else next.set('show', view.chip)
  if (view.sort === 'title') next.delete('sort')
  else next.set('sort', view.sort)
  next.sort()
  return next
}
