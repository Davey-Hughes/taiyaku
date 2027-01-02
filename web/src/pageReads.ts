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
  ALIGN_SUGGESTIONS_PREFIX,
  type AlignList,
  alignSuggestionsAddress,
  listAlignSuggestions,
} from './alignSuggestions'
import {
  listKeys,
  listSessions,
  OPENING_SAVE_WAIT_MS,
  progressSavedWithin,
} from './api'
import { libraryArrangement } from './arrangement'
import { listBackups } from './backup'
import { clearBookPreload } from './bookPreload'
import { listRoots } from './config'
import {
  INBOX_MIN_SCORE,
  type Inbox,
  listProposals,
  PROPOSAL_STATES,
  proposalsAddress,
  type ProposalsFilter,
  type ProposalState,
} from './curation'
import { libraryScanStatus, listLibraries } from './libraries'
import {
  grid,
  home,
  type Narrow,
  narrowedTo,
  narrowParam,
  oneSeries,
  search,
  status,
} from './library'
import { readingDirections } from './readingDirection'
import { invalidate, markStale, type Read, read, readsUnder } from './reads'
import { listRules } from './rules'
import { listSplitEditions } from './splitEditions'
import { listUsers } from './users'
import { fetchWorkCuration } from './workCuration'

/** Every library and its directories: Configuration → Libraries' list. */
export const LIBRARIES = read('/api/library/libraries', () => listLibraries())

/** The libraries this account may read, which the sidebar lists. */
export const LIBRARY_STATUS = read('/api/library/status', () => status())

/** This account's groups and order of its libraries: what Account → Libraries edits. */
export const LIBRARY_ARRANGEMENT = read('/api/me/library-arrangement', () =>
  libraryArrangement(),
)

/** The reading directions this account chose: what the View menus' control draws. */
export const READING_DIRECTIONS = read(
  '/api/me/reading-direction',
  (isResponseCurrent) => readingDirections(isResponseCurrent),
)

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

/**
 * A library's or a group's series grid, or every library's: the Library
 * view's grid.
 */
export const gridRead = (narrow: Narrow | undefined) =>
  read(narrowedTo('/api/library/series', narrow), (isResponseCurrent) =>
    afterSaves(() => grid(narrow, isResponseCurrent)),
  )

/** A library's or a group's Continue and Recently added lists, or every library's. */
export const homeRead = (narrow: Narrow | undefined) =>
  read(narrowedTo('/api/library/home', narrow), (isResponseCurrent) =>
    afterSaves(() => home(narrow, isResponseCurrent)),
  )

export const libraryReads = (narrow: Narrow | undefined) =>
  [gridRead(narrow), homeRead(narrow)] as const

/**
 * Series `id` and its works, or only what `narrow` holds of them: a series
 * page's body. The two are separate entries, as their addresses are.
 */
export const seriesRead = (id: number, narrow?: Narrow) =>
  read(narrowedTo(`/api/library/series/${id}`, narrow), () =>
    afterSaves(() => oneSeries(id, narrow)),
  )

/** A work's curation payload for `/works/:slug` (admin-only). */
export const workCurationRead = (slug: string) =>
  read(`/api/library/works/${encodeURIComponent(slug)}/curation`, () =>
    fetchWorkCuration(slug),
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
  // **The library or group the page was opened from** (spec §3.6): its tile
  // counted what that holds, so the page lists that. A narrowing the address
  // cannot name (a value that is no id, or both keys) names nothing that
  // exists, which answers as a series that does not exist, so nothing is asked.
  const narrow = narrowParam(params)
  return seriesId === undefined || narrow === 'invalid'
    ? undefined
    : seriesRead(seriesId, narrow)
}

/** The hits for `q` in a library or a group, or in every library: search's body. */
export const searchRead = (q: string, narrow: Narrow | undefined) =>
  read(
    narrowedTo(`/api/library/search?q=${encodeURIComponent(q)}`, narrow),
    () => afterSaves(() => search(q, narrow)),
  )

/**
 * The prefixes of every address the five reads above name, for
 * `readsUnder`. `/api/library/series` covers a series page as well as
 * the grid, and `/api/library/works` covers every work's curation payload.
 * No cover is here: a cover is an image the browser keeps by its
 * versioned address, not an entry of the store.
 */
export const LIBRARY_VIEWS: readonly string[] = [
  '/api/library/series',
  '/api/library/home',
  '/api/library/search',
  '/api/library/works',
]

/**
 * The kept Library view reads narrowed to a group, whose books an edit of
 * the arrangement changes. A query's own `&` is encoded, so no search for
 * the word is taken for one.
 */
export const groupViewReads = (): Read<unknown>[] =>
  readsUnder(...LIBRARY_VIEWS).filter(({ address }) =>
    /[?&]group=/.test(address),
  )

/**
 * Discards the book preload and marks every Library view read and the split
 * editions stale. A scan's end can include its other affected reads in the
 * same set so the page moves once where no read overtakes one.
 */
export function invalidateLibraryViews(
  ...otherReads: readonly Read<unknown>[]
): Promise<void> {
  clearBookPreload()
  return invalidate(
    ...otherReads,
    ...readsUnder(...LIBRARY_VIEWS),
    SPLIT_EDITIONS,
  )
}

/**
 * Discards the book preload, marks `skip` stale without re-reading it, and
 * invalidates every other Library view read and the split editions.
 * `/works/:slug` mutations fetch the current work's curation payload directly
 * to handle 404 retirement and inline-picker commit timing without sending a
 * duplicate GET for that work.
 */
export function invalidateLibraryViewsExcept(
  skip: Read<unknown>,
): Promise<void> {
  clearBookPreload()
  markStale(skip)
  return invalidate(
    ...readsUnder(...LIBRARY_VIEWS).filter((r) => r.address !== skip.address),
    SPLIT_EDITIONS,
  )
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

export const PROPOSALS_PREFIX = '/api/library/proposals'

export function proposalsRead(filter: ProposalsFilter): Read<Inbox> {
  return read(proposalsAddress(filter), () => listProposals(filter))
}

/** The pairs of volumes in `state`: what the Align tab lists. */
export const alignSuggestionsRead = (state: ProposalState): Read<AlignList> =>
  read(alignSuggestionsAddress(state), () => listAlignSuggestions(state))

/**
 * Everything the inbox draws from, for `readsUnder`: the proposals' counts
 * include the align suggestions, so a change to either reads both again.
 */
export const INBOX_PREFIXES: readonly string[] = [
  PROPOSALS_PREFIX,
  ALIGN_SUGGESTIONS_PREFIX,
]

/**
 * The open proposals at the inbox's default score threshold: what Shell's
 * badge reads, and what opening `/proposals` draws first.
 */
export const OPEN_PROPOSALS: Read<Inbox> = proposalsRead({
  state: 'open',
  min_score: INBOX_MIN_SCORE,
})

export interface ShownProposalsFilter {
  state: ProposalState | undefined
  kind: string | undefined
  showWeak: boolean
}

/** Parses the settled filter parameters of a proposals read address. */
export function proposalFilterOf(
  address: string | undefined,
): ShownProposalsFilter | undefined {
  if (address === undefined) return undefined
  const query = address.indexOf('?')
  if (query < 0) return undefined
  const params = new URLSearchParams(address.slice(query + 1))
  const rawState = params.get('state')
  const state = PROPOSAL_STATES.find((entry) => entry.state === rawState)?.state
  const rawKind = params.get('kind')
  const kind = rawKind !== null && rawKind !== '' ? rawKind : undefined
  const showWeak = params.get('min_score') === '0'
  return { state, kind, showWeak }
}

/**
 * The accepted proposals, each naming the rule it wrote: what marks a rule
 * on Rules as made from a proposal. A rules write changes which rule each
 * names, or reopens it.
 */
export const ACCEPTED_PROPOSALS: Read<Inbox> = proposalsRead({
  state: 'accepted',
})

/** This account's API keys: `/account`'s and the reader panel's key list. */
export const KEYS = read('/api/keys', () => listKeys())

/** Where this account is signed in: their Signed in list. */
export const SESSIONS = read('/api/sessions', () => listSessions())

/**
 * The build's facts, the catalog's path and the formats: what About draws,
 * the sidebar's build label names, and `/account` takes the catalog from.
 */
export const ABOUT = read('/api/about', () => about())
