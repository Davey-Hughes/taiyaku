/**
 * Every `Read` the pages draw from, each named once, so that two screens
 * reading one address share its entry in `reads.ts`. The address is the one
 * its client function sends, query included.
 *
 * **Each wraps its client call in an arrow**, `() => listLibraries()`, never
 * `listLibraries` itself. The arrow looks the function up in its module when
 * the store reads, not when this module is first evaluated, so whatever a
 * test's `vi.mock` of the client module puts there is the function called.
 * The client function is also what turns a 401 into a sign-out and a failure
 * into the sentence the screen draws, which is why the store calls it rather
 * than sending the `GET` itself.
 */
import { about } from './about'
import {
  listKeys,
  listSessions,
  OPENING_SAVE_WAIT_MS,
  progressSavedWithin,
} from './api'
import { listBackups } from './backup'
import { listRoots } from './config'
import { listProposals } from './curation'
import { libraryScanStatus, listLibraries } from './libraries'
import {
  grid,
  home,
  libraryParam,
  narrowedTo,
  oneSeries,
  search,
  status,
} from './library'
import { invalidate, type Read, read, readsUnder } from './reads'
import { listRules } from './rules'
import { listSplitEditions } from './splitEditions'
import { listUsers } from './users'

/** Every library and its directories: Configuration → Libraries' list. */
export const LIBRARIES = read('/api/library/libraries', () => listLibraries())

/** The libraries this account may read, which the sidebar lists. */
export const LIBRARY_STATUS = read('/api/library/status', () => status())

/**
 * Whether a scan of library `id`, or of one of its directories, is running:
 * what a library's page draws in its first body, and what its poll reads.
 */
export const libraryScan = (id: number) =>
  read(`/api/library/libraries/${id}/scan`, () => libraryScanStatus(id))

/**
 * `client`'s answer, asked for once the progress saves sent before the call
 * have settled, or once `OPENING_SAVE_WAIT_MS` has passed, as the readers
 * wait. A read sent as the reader closes would otherwise answer with the
 * position from before its last page turn, and since a progress save marks
 * nothing stale, the view drawn from that answer would not be read again to
 * correct it. The bound accepts that: a save the network holds open must not
 * keep a view on its wait, so a view read at the bound may draw the place
 * before that save until the next arrival at it reads again.
 */
async function afterSaves<T>(client: () => Promise<T>): Promise<T> {
  await progressSavedWithin(OPENING_SAVE_WAIT_MS)
  return client()
}

/** A library's series grid, or every library's: the Library view's grid. */
export const gridRead = (library: number | undefined) =>
  read(narrowedTo('/api/library/series', library), () =>
    afterSaves(() => grid(library)),
  )

/** A library's Continue and Recently added lists, or every library's. */
export const homeRead = (library: number | undefined) =>
  read(narrowedTo('/api/library/home', library), () =>
    afterSaves(() => home(library)),
  )

/**
 * Series `id` and its works, or only what `library` holds of them: a series
 * page's body. The two are separate entries, as their addresses are.
 */
export const seriesRead = (id: number, library?: number) =>
  read(narrowedTo(`/api/library/series/${id}`, library), () =>
    afterSaves(() => oneSeries(id, library)),
  )

/**
 * The read a series page at `/series/{id}` with the query `params` draws its
 * body from, or none where the address names no series to ask for. The page
 * and `keptPage.ts`, which builds the page hidden under a reader, both read
 * the address through this, so the read built for is the one drawn.
 */
export function seriesPageRead(
  id: string | undefined,
  params: URLSearchParams,
): ReturnType<typeof seriesRead> | undefined {
  // **Parsed before it is read.** `Number('not-a-number')` is `NaN`, and
  // `/api/library/series/NaN` is a request the server answers with a 400
  // that says nothing useful to the person who mistyped a URL.
  //
  // **Digits alone are not enough.** `/^\d+$/` accepts a string of any
  // length, but `Number` on one longer than `Number.MAX_SAFE_INTEGER`'s 16
  // digits either rounds to a *different*, wrong-but-plausible integer
  // (`Number('9007199254740993') === 9007199254740992`) or, further out,
  // loses integer shape entirely (`Number('9'.repeat(26)) === 1e+26`) — the
  // latter would even reach `seriesRead` and produce a request to
  // `/api/library/series/1e+26`. Real ids are small auto-increment integers,
  // so this only guards against an id no server could have issued; the
  // `Number.isSafeInteger` check turns that into the same honest "is not a
  // series" path a non-numeric `id` already takes, rather than a silently
  // wrong lookup.
  const seriesId =
    id !== undefined && /^\d+$/.test(id) && Number.isSafeInteger(Number(id))
      ? Number(id)
      : undefined
  // **The library the page was opened from** (spec §3.6): its tile counted
  // what that library holds, so the page lists that. A `?library=` that is no
  // library id names a library that does not exist, which answers as a series
  // that does not exist, so nothing is asked.
  const library = libraryParam(params.get('library'))
  return seriesId === undefined || library === 'invalid'
    ? undefined
    : seriesRead(seriesId, library)
}

/** The hits for `q` in a library, or in every library: search's body. */
export const searchRead = (q: string, library: number | undefined) =>
  read(
    narrowedTo(`/api/library/search?q=${encodeURIComponent(q)}`, library),
    () => afterSaves(() => search(q, library)),
  )

/**
 * The prefixes of every address the four reads above name, for
 * `readsUnder`. `/api/library/series` covers a series page as well as
 * the grid. No cover is here: a cover is an image the browser keeps by its
 * versioned address, not an entry of the store.
 */
export const LIBRARY_VIEWS: readonly string[] = [
  '/api/library/series',
  '/api/library/home',
  '/api/library/search',
]

/**
 * Every Library view read kept, and the split editions with them: every write
 * that changes which works a library's views hold changes which editions are
 * split as well. A list, so that a scan's end can send them in one set with
 * the other reads it changes.
 */
export function libraryViewReads(): Read<unknown>[] {
  return [...readsUnder(...LIBRARY_VIEWS), SPLIT_EDITIONS]
}

/**
 * Marks every Library view read kept stale, and the split editions, and reads
 * now the ones drawn as one set, so a page drawn from a view and the split
 * editions moves once where no read overtakes one. Resolves as `invalidate`
 * does.
 */
export function invalidateLibraryViews(): Promise<void> {
  return invalidate(...libraryViewReads())
}

/**
 * Every account, with what it may do and what it sees: Configuration →
 * Users' list, and what an account's page is drawn from.
 */
export const USERS = read('/api/library/users', () => listUsers())

/** The backups the server holds: Configuration → Backup's list. */
export const BACKUPS = read('/api/library/backups', () => listBackups())

/**
 * The editions split between libraries: Configuration → Split editions'
 * list. Each opening of the tab asks again, as `usePage` reads an address on
 * every arrival; `invalidateLibraryViews` marks it, so an opening after a
 * scan waits for the new list rather than drawing the one from before.
 */
export const SPLIT_EDITIONS = read('/api/library/split-editions', () =>
  listSplitEditions(),
)

/** The rule list as stored: what Configuration → Rules edits. */
export const RULES = read('/api/library/rules', () => listRules())

/** Every directory a rule may be scoped to: Rules' choice of root. */
export const ROOTS = read('/api/library/roots', () => listRoots())

/**
 * The accepted proposals, each naming the rule it wrote: what marks a rule
 * on Rules as made from a proposal. A rules write changes which rule each
 * names, or reopens it.
 */
export const ACCEPTED_PROPOSALS = read(
  '/api/library/proposals?state=accepted',
  () => listProposals({ state: 'accepted' }),
)

/** This account's API keys: `/account`'s and the reader panel's key list. */
export const KEYS = read('/api/keys', () => listKeys())

/** Where this account is signed in: their Signed in list. */
export const SESSIONS = read('/api/sessions', () => listSessions())

/**
 * The build's facts, the catalog's path and the formats: what About draws,
 * the sidebar's build label names, and `/account` takes the catalog from.
 */
export const ABOUT = read('/api/about', () => about())
