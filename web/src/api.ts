/**
 * The `taiyaku serve` API. Knows HTTP; knows nothing about reading.
 *
 * Page and thumbnail are URLs rather than fetches: both go straight into an
 * `<img src>`, so the browser's own cache and decoding handle them, and
 * fetching them into memory first would defeat both.
 */
import { parseDirection, type SentDirection } from './modules/direction'
import type { NotesDoc } from './notes'
import type { KnewMap } from './positionSaves'
import type { At } from './resolver'
import type { TruthDoc } from './truth'

const seg = (s: string) => encodeURIComponent(s)

/**
 * A 401 from any of this module's calls.
 *
 * **A state change rather than an error to show.** Being signed out is not
 * something a reader can act on by reading a message; it is something
 * `Gate.tsx` routes on. Raised as its own type from one place — `request`
 * below — because a branch in every call is one more chance for the next call
 * site to forget, and that one is exactly the one that would ship signed-out
 * readers a stack trace where a login screen belongs.
 */
export class Unauthenticated extends Error {
  constructor() {
    super('not signed in')
    this.name = 'Unauthenticated'
  }
}

/**
 * Called once, from anywhere, the first time a 401 arrives.
 *
 * **Routing a 401 cannot be left to each call site.** A write that ends in
 * `.catch(console.error)` would, once a session was revoked from another
 * browser, leave the reader turning pages while every position and note write
 * is discarded into a console nobody has open, with no login screen and
 * nothing on screen wrong. Routing it only from the two load-time effects
 * would catch exactly the calls that happen when a session is *least* likely
 * to have just died.
 *
 * A module-level hook rather than a parameter threaded through each call's
 * signature: the answer is the same for every call, and a signature a caller
 * can decline to pass is how a 401 goes unrouted.
 *
 * **One slot, so exactly one component may register.** A second registration
 * replaces the first with nothing said, which is why this belongs to
 * `Gate.tsx` — the one component above the router, mounted for the whole page
 * load — and not to a screen: `main.tsx` renders the router, `/` is the
 * library, and `App` mounts on `/read/:work` alone, so a signed-out visitor on
 * `/` would reach a screen where this hook was never registered at all.
 */
let onUnauthenticated: (() => void) | undefined

export function whenSignedOut(handler: () => void): void {
  onUnauthenticated = handler
}

/**
 * `fetch`, with the one status this module answers structurally.
 *
 * Foreground calls go through this rather than calling `fetch` directly,
 * except `login` (its doc says why), `logout`, and the two a signed-out page
 * makes to a demo, `askDemo` and `startVisit`. `pageUrl` and `thumbUrl`
 * do not fetch: they return URLs for an `<img src>`, so the browser fetches
 * them and a 401 there shows as a broken image rather than reaching any code
 * here — which is why `Gate.tsx` asks `me()` on load instead of waiting to be
 * told by a page that failed to draw.
 */
export const request = async (
  input: string,
  init?: RequestInit,
  isResponseCurrent?: () => boolean,
) => {
  // Forwarded without an explicit `undefined` when there is no init, so the
  // call `fetch` sees is byte-for-byte a direct `fetch(input)`.
  const res = init === undefined ? await fetch(input) : await fetch(input, init)
  // An obsolete response must not sign out the current session, even if
  // a delayed expiry timer hasn't aborted the request yet.
  init?.signal?.throwIfAborted()
  if (isResponseCurrent?.() === false)
    throw new DOMException('The response is no longer current', 'AbortError')
  if (res.status === 401) {
    // Fired before the throw, so a caller that swallows the rejection — a
    // progress write does, deliberately, since a failed position write is not
    // something to show a reader — still hands the app the one fact it must
    // act on.
    onUnauthenticated?.()
    throw new Unauthenticated()
  }
  return res
}

/**
 * **A non-2xx throws the body along with the status, the same as `sendJson`
 * below:** that preserves the server's explanation for readers who reach
 * `/proposals` without the permissions to see the inbox.
 */
async function checkedResponse(path: string, res: Response): Promise<Response> {
  if (!res.ok) throw new Error(`${path}: ${res.status} ${await res.text()}`)
  return res
}

/** Ask the server to check access and return the raw validator result. */
export async function revalidateResponse(
  path: string,
  tag: string,
  signal: AbortSignal,
  isResponseCurrent: () => boolean,
): Promise<Response> {
  const res = await request(
    path,
    { headers: { 'If-None-Match': tag }, cache: 'no-store', signal },
    isResponseCurrent,
  )
  return res.status === 304 ? res : checkedResponse(path, res)
}

export async function getJson<T>(
  path: string,
  isResponseCurrent?: () => boolean,
): Promise<T> {
  const res = await checkedResponse(
    path,
    await request(path, undefined, isResponseCurrent),
  )
  return (await res.json()) as T
}

/**
 * A guarded write returning JSON, or `undefined` for a 204.
 *
 * Exported for the same reason `getJson` is: `curation.ts` is a third
 * module of calls against the same server and the same session, and a
 * second `fetch` wrapper there would be a second place for the 401 rule to
 * be forgotten.
 *
 * A non-2xx throws the path, the status and the body together — the shape
 * `patchAlignment` and `putNotes` throw, and for the same reason
 * `patchAlignment`'s own doc gives: the status is what tells a caller a
 * stale-validator refusal apart from one it cannot fix by retrying. The body
 * matters here specially: the proposals API refuses an accept by *naming the
 * series it would have moved*, and a caller shown only the status would
 * throw away the whole point of the refusal.
 */
export async function sendJson<T>(
  path: string,
  method: 'POST' | 'PUT' | 'DELETE' | 'PATCH',
  body?: unknown,
): Promise<T | undefined> {
  const res = await request(path, {
    method,
    ...(body === undefined
      ? {}
      : {
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify(body),
        }),
  })
  if (!res.ok) throw new Error(`${path}: ${res.status} ${await res.text()}`)
  if (res.status === 204) return undefined
  return (await res.json()) as T
}

/** Who the server resolved this browser to, or `Unauthenticated`. */
export interface Me {
  user_id: number
  admin: boolean
  can_download: boolean
  can_stream: boolean
  /**
   * **Not implied by `admin`.** Every other capability here reads
   * `admin || column` in `Principal::from_account`; this one reads the column
   * alone — the one documented exception to O86, because it decides whether an
   * account may rewrite files taiyaku does not own. A screen that treated an
   * administrator as holding it would offer a control the server answers 403.
   */
  can_stamp: boolean
  /**
   * A demo's visitor: a temporary account with no password and no API keys,
   * deleted as it signs out or once it is no longer used. Absent is false.
   */
  visitor?: boolean
  /**
   * An ordinary account of a demo, whose login several people may share: the
   * server refuses it a password change, and a Revoke of a key or of another
   * session, and lists neither to it. Absent is false.
   */
  shared_login?: boolean
  /**
   * The server's half of a page's and a tile's `?v=` (`assetVersion.ts`).
   * Absent, the reader builds no `v`, and every page and tile is
   * revalidated as an address without one is.
   */
  asset_versions?: AssetVersions
}

/**
 * The reader uses `page` and `tile` after `{sha256}-{offset}-` in asset URLs,
 * appending the matching `render_tags` value (keyed by lowercase dot-prefixed
 * extension) so rendered formats match server cache keys. The response also
 * carries `jxl`, the server's version for the JPEG it makes from a JPEG XL
 * page; the reader doesn't read that field separately.
 */
export interface AssetVersions {
  page: string
  tile: string
  jxl: string
  render_tags?: Record<string, string>
}

export async function me(): Promise<Me> {
  const res = await request('/api/me')
  if (!res.ok) throw new Error(`reading the account: ${res.status}`)
  return (await res.json()) as Me
}

/**
 * Exchange a name and password for a session cookie.
 *
 * The cookie is `HttpOnly`, so nothing here ever sees it — the browser holds it
 * and sends it, and this function's whole output is whether it worked. That is
 * the point of `HttpOnly`: a script that cannot read the session cannot leak it.
 *
 * **Not routed through `request`**, because a 401 here is the ordinary answer to
 * a wrong password rather than a signed-out state to route on.
 */
export async function login(name: string, password: string): Promise<void> {
  const res = await fetch('/api/session', {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ name, password }),
  })
  if (res.status === 401)
    throw new Error('That name and password did not match.')
  if (res.status === 429)
    throw new Error('Too many attempts from here. Try again shortly.')
  if (res.status === 403)
    throw new Error(
      'The server refused this request\u2019s origin. If it sits behind a proxy, that proxy has to pass the Origin header through.',
    )
  // A 500 here means the password was accepted and the session could not be
  // recorded — see the server's `Attempt::Failed`. Distinct from the 401 above
  // so a reader is not told their correct password is wrong.
  if (res.status === 500)
    throw new Error(
      'The password was right, but the server could not record the session. Try again in a moment.',
    )
  if (!res.ok) throw new Error(`signing in: ${res.status} ${await res.text()}`)
}

/** What a server says of itself as a demo. */
export interface DemoAnswer {
  /** It lets anybody in as a visitor. */
  open: boolean
  /** Its privacy policy, where whoever runs it has given one. */
  privacyUrl?: string
}

/**
 * Whether the server lets anybody in as a demo's visitor, and the policy it
 * names, or `undefined` where it did not say: the request failed, or was
 * answered with an error or with something other than the route's own answer. A
 * server without the route has said no.
 */
export async function askDemo(): Promise<DemoAnswer | undefined> {
  try {
    const res = await fetch('/api/demo')
    if (res.status === 404) return { open: false }
    if (!res.ok) return undefined
    const { open, privacy_url } = (await res.json()) as {
      open?: unknown
      privacy_url?: string
    }
    return { open: open === true, privacyUrl: privacy_url }
  } catch {
    return undefined
  }
}

/**
 * Make a temporary account and sign this browser in to it.
 *
 * **The caller sends one at a time.** The server cannot tell two sent together
 * from two people's, and makes an account for each.
 */
export async function startVisit(): Promise<void> {
  const res = await fetch('/api/demo', { method: 'POST' })
  if (res.status === 429 || res.status === 503)
    throw new Error('The demo is busy. Try again later.')
  // The page was drawn while the server was a demo, and it no longer is one.
  if (res.status === 404) throw new Error('The demo has ended.')
  if (!res.ok) throw new Error(`/api/demo: ${res.status} ${await res.text()}`)
}

/** One API key as the account screen lists it — never its secret. */
export interface ApiKey {
  id: number
  name: string
  created: string
  last_used: string | null
}

export async function listKeys(): Promise<ApiKey[]> {
  const res = await request('/api/keys')
  if (!res.ok) throw new Error(`listing keys: ${res.status}`)
  return (await res.json()) as ApiKey[]
}

/**
 * Create an API key and return its secret.
 *
 * **The only time the secret exists outside the browser's memory.** The server
 * stores its sha256 and nothing else, so a caller that drops this string cannot
 * ask for it again — which the account screen has to say plainly rather than
 * leave a reader to discover.
 */
export async function createKey(name: string): Promise<string> {
  const res = await request('/api/keys', {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ name }),
  })
  if (!res.ok) throw new Error(`/api/keys: ${res.status} ${await res.text()}`)
  return ((await res.json()) as { secret: string }).secret
}

export async function revokeKey(id: number): Promise<void> {
  const path = `/api/keys/${id}`
  const res = await request(path, { method: 'DELETE' })
  if (!res.ok) throw new Error(`${path}: ${res.status} ${await res.text()}`)
}

/**
 * Change this account's password.
 *
 * Every *other* session of this account ends server-side; this one does not, so
 * a reader who changes their password is not signed out of the browser they
 * changed it from.
 */
export async function changePassword(
  current: string,
  next: string,
): Promise<void> {
  const res = await request('/api/password', {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ current, next }),
  })
  // A wrong current password is refused in plain text. A refusal in JSON is of
  // something else, and says what.
  const json = res.headers.get('content-type')?.startsWith('application/json')
  if (res.status === 403 && !json)
    throw new Error('That current password did not match.')
  if (!res.ok)
    throw new Error(`/api/password: ${res.status} ${await res.text()}`)
}

/** One open session as the account screen lists it. */
export interface SessionRow {
  id: string
  created: string
  last_seen: string
  user_agent: string | null
  ip: string | null
  /** Whether this is the browser doing the asking. */
  current: boolean
}

export async function listSessions(): Promise<SessionRow[]> {
  const res = await request('/api/sessions')
  if (!res.ok) throw new Error(`listing sessions: ${res.status}`)
  return (await res.json()) as SessionRow[]
}

export async function revokeSession(id: string): Promise<void> {
  const path = `/api/sessions/${encodeURIComponent(id)}`
  const res = await request(path, { method: 'DELETE' })
  if (!res.ok) throw new Error(`${path}: ${res.status} ${await res.text()}`)
}

/** End this session. Answers 204 whether or not there was one. */
export async function logout(): Promise<void> {
  const res = await fetch('/api/session', { method: 'DELETE' })
  if (!res.ok)
    throw new Error(`/api/session: ${res.status} ${await res.text()}`)
}

/**
 * `index` is a *page* index into the server's flattened page sequence — not
 * a *slot* index from the reading model (`Resolver.slotAt`, `ReadingState`).
 * A joined spread is one page but two slots, so the two only coincide up to
 * the first spread. A caller holding a slot must convert first, via
 * `Resolver.slotAt(edition, slot).page`. Same goes for `thumbUrl` below.
 */
/**
 * `longEdge` asks the server to fit the page inside that many pixels — see
 * `pageSize.ts` for how the reader chooses one and why. Omitted means the
 * member's own bytes at full size, which is what zoom asks for and what every
 * caller wanting the original gets.
 *
 * The parameter is part of the URL rather than a header, so the browser's own
 * cache keys on it: two sizes of one page are two cache entries, which is what
 * lets a zoom-in and a zoom-out both be instant on a page already fetched at
 * both sizes.
 */
export const pageUrl = (
  work: string,
  edition: string,
  index: number,
  longEdge?: number,
  version?: string,
) =>
  `/api/works/${seg(work)}/${seg(edition)}/pages/${index}${query(longEdge, version)}`

/**
 * A filmstrip tile for one page, at `longEdge` if one is given — O134.
 *
 * **The query goes after `/thumb`, and cannot come from `pageUrl`.** That
 * helper appends its own `?w=` to the page path, which this route hangs
 * `/thumb` off: reusing it would build `…/pages/3?w=320/thumb`, a path no
 * route matches. The two sizes are deliberately different parameters of
 * different routes — a page's `w` is what the reader draws, a tile's is one
 * of `tileSize.ts`'s three rungs.
 *
 * Without one it is the 160 px tile — what `CreditsPanel.tsx` asks for (its
 * thumbnails are 56 px tall, so even a 3× screen wants only 168 and a rung
 * there would fetch 320 to fix nothing), and what an account that may not
 * stream is given whatever it asks for.
 *
 * A library cover does **not** come through here at all: the server sends its
 * address on the same tile route, `?v=` included, and `library.ts`'s
 * `coverSources` adds a cover-size `w` to it. Two callers of one route, sized
 * by two different ladders.
 */
export const thumbUrl = (
  work: string,
  edition: string,
  index: number,
  longEdge?: number,
  version?: string,
) => `${pageUrl(work, edition, index)}/thumb${query(longEdge, version)}`

/**
 * `?w=` then `v=`, each where given; `v` is an `assetVersion`, which makes
 * the address one the browser keeps for good. One spelling for every caller:
 * the browser keys its caches on the whole address, so a prefetch and the
 * cell it warms must put the same two in the same order (O110).
 */
function query(longEdge?: number, version?: string): string {
  const params = [
    ...(longEdge === undefined ? [] : [`w=${longEdge}`]),
    ...(version === undefined ? [] : [`v=${encodeURIComponent(version)}`]),
  ]
  return params.length === 0 ? '' : `?${params.join('&')}`
}

/**
 * One entry of `GET /api/works` — enough to identify a work, group it under
 * a series and show its cover, without shipping the sidecar itself.
 *
 * **`series` and `volume` come from the server's library rows, not from the
 * sidecar** — there is no field for either on the sidecar document, because
 * a series grouping and a volume number are spec B's scanner's job, not
 * the aligner's.
 *
 * `slug` is the permalink and can outlive `title`: `taiyaku-library`'s
 * `import::update_work` updates a re-imported work's title but leaves its
 * slug alone on purpose, so a bookmark survives a rename. A stale slug
 * beside a fresh title is therefore expected, not a bug.
 */
export interface WorkSummary {
  slug: string
  title: string
  series: string | null
  volume: number | null
  editions: string[]
  cover: string
}

export async function listWorks(): Promise<WorkSummary[]> {
  const res = await request('/api/works')
  if (!res.ok)
    throw new Error(`listing works: ${res.status} ${await res.text()}`)
  return res.json()
}

/**
 * A 404 from the sidecar read, unless its JSON says `missing` — O179.
 *
 * **A type, so that the one screen with words of its own for this can ask
 * what was thrown rather than read it.** `ReaderFailed.tsx` says "The
 * server found no work named …" for a `/read/<slug>` the server answers 404,
 * and `App`'s load effect tells that failure from every other with
 * `instanceof`, as it tells `Unauthenticated`.
 *
 * **The message is the one `getSidecarWithEtag` builds for every non-2xx**: it
 * hands that string here for a 404, so `messageOf` reads from this what it
 * reads from a plain `Error`. `Labeller.tsx`'s notice is that string,
 * through `getSidecar`.
 *
 * `work` is the slug the caller asked for, as it was given and not as the URL
 * escapes it. The response's body is in the message and nowhere else.
 */
export class WorkNotFound extends Error {
  readonly work: string

  constructor(work: string, message: string) {
    super(message)
    this.name = 'WorkNotFound'
    this.work = work
  }
}

/**
 * A 404 from the sidecar read for a work marked missing — O91.
 *
 * The server sends it as JSON, `{"error": …, "missing": true}`, and only once
 * the account's grant shows the work: a work the account may read, whose
 * files a scan found in no directory that held them. Not a `WorkNotFound`, so
 * `ReaderFailed.tsx` can say that rather than "no work"; `work` and the
 * message are as `WorkNotFound`'s are.
 */
export class WorkMissing extends Error {
  readonly work: string

  constructor(work: string, message: string) {
    super(message)
    this.name = 'WorkMissing'
    this.work = work
  }
}

/** Whether a 404's body is the server's JSON for a work marked missing. */
function saysMissing(body: string): boolean {
  let parsed: unknown
  try {
    parsed = JSON.parse(body)
  } catch {
    return false
  }
  return (
    typeof parsed === 'object' &&
    parsed !== null &&
    (parsed as { missing?: unknown }).missing === true
  )
}

export interface FetchedSidecar {
  json: string
  /** Absent only from a server older than the correction route. */
  etag?: string
  /**
   * The direction the account reads the book in. Absent from an older server,
   * and where the server could not read the account's choices: the reader then
   * goes by the document's `work.reading`.
   */
  direction?: SentDirection
}

/**
 * The sidecar, and the validator a correction has to be written against.
 *
 * Separate from `getSidecar` rather than replacing it: a caller that only
 * wants to read the document should not have to know a correction path exists,
 * and the validator is meaningless to it. `getSidecar` below delegates here
 * rather than repeating the fetch, so there is one implementation of "load
 * the sidecar" and not two that have to be kept in step.
 *
 * A non-2xx that reaches here — a 401 does not, `request` throws it as
 * `Unauthenticated` — throws `loading`, the slug, status and body in one
 * message; a 404 is a `WorkMissing` if its JSON says so, else `WorkNotFound`.
 */
export async function getSidecarWithEtag(
  work: string,
): Promise<FetchedSidecar> {
  const res = await request(`/api/works/${seg(work)}`)
  if (!res.ok) {
    const body = await res.text()
    const message = `loading ${work}: ${res.status} ${body}`
    if (res.status !== 404) throw new Error(message)
    throw saysMissing(body)
      ? new WorkMissing(work, message)
      : new WorkNotFound(work, message)
  }
  return {
    json: await res.text(),
    etag: res.headers.get('etag') ?? undefined,
    direction: parseDirection(res.headers.get('taiyaku-reading-direction')),
  }
}

/** The sidecar, verbatim, as text — `wasmResolver` parses it, not JSON.parse. */
export async function getSidecar(work: string): Promise<string> {
  return (await getSidecarWithEtag(work)).json
}

export type EndObservation =
  | { kind: 'comic'; at: At }
  | { kind: 'epub'; revision: string }

export interface StoredProgress {
  edition: string
  slot: number
  /**
   * The page `slot` showed when the position was recorded: the server places
   * the position by it ahead of `slot`, so a renumbering before the write
   * cannot move it (O240). `getProgress` does not return this resume anchor.
   */
  at?: At
  end?: EndObservation
}

/** One position per edition, as the server stores them. */
export interface ServerPosition extends StoredProgress {
  updated: string
  save?: string
}

export interface ProgressState {
  positions: ServerPosition[]
  cleared?: string
}

export interface PutProgressBody extends StoredProgress {
  save?: string
  knew?: KnewMap
  knew_clear?: string | null
}

export type PutProgressResult =
  | { kind: 'saved' }
  | { kind: 'conflict'; positions: ServerPosition[]; cleared?: string }

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

function isNonNegativeInt(value: unknown): value is number {
  return typeof value === 'number' && Number.isInteger(value) && value >= 0
}

function isAt(value: unknown): value is At {
  if (!isRecord(value)) return false
  if (typeof value.sha256 !== 'string') return false
  if (!isNonNegativeInt(value.nth) || !isNonNegativeInt(value.page))
    return false
  if (
    value.half !== undefined &&
    value.half !== 'left' &&
    value.half !== 'right'
  )
    return false
  return true
}

function isEndObservation(end: unknown): end is EndObservation {
  if (!isRecord(end)) return false
  if (end.kind === 'comic') return isAt(end.at)
  if (end.kind === 'epub') return typeof end.revision === 'string'
  return false
}

function isServerPosition(item: unknown): item is ServerPosition {
  if (!isRecord(item)) return false
  if (typeof item.edition !== 'string' || item.edition.length === 0)
    return false
  if (!isNonNegativeInt(item.slot)) return false
  if (typeof item.updated !== 'string') return false
  if (item.save !== undefined && typeof item.save !== 'string') return false
  if (item.at !== undefined && !isAt(item.at)) return false
  if (item.end !== undefined && !isEndObservation(item.end)) return false
  return true
}

function parseProgressState(body: unknown, context: string): ProgressState {
  if (!isRecord(body) || !Array.isArray(body.positions)) {
    throw new Error(`${context}: missing positions array`)
  }
  if (!body.positions.every(isServerPosition)) {
    throw new Error(`${context}: malformed position entry`)
  }
  if (
    body.cleared !== undefined &&
    (typeof body.cleared !== 'string' || body.cleared.length === 0)
  ) {
    throw new Error(`${context}: malformed cleared id`)
  }
  return body.cleared === undefined
    ? { positions: body.positions }
    : { positions: body.positions, cleared: body.cleared }
}

/**
 * `{ positions: [] }` where nothing is recorded — the server answers 204 when
 * both positions and `cleared` are absent, and 200 with `cleared` after a
 * mark-as-unread.
 *
 * The server answers **every** edition's position: newest first among the
 * editions the work has, then any on a key it no longer has. The reader opens
 * one edition at a time and resumes into the head, the one it was last in of
 * those the work has. The rest are not discarded server-side — switching
 * edition and coming back finds the place that edition held.
 */
export async function getProgressState(work: string): Promise<ProgressState> {
  const res = await request(`/api/works/${seg(work)}/progress`)
  if (res.status === 204) return { positions: [] }
  if (!res.ok)
    throw new Error(`reading progress: ${res.status} ${await res.text()}`)
  return parseProgressState(await res.json(), 'reading progress')
}

export async function getProgressPositions(
  work: string,
): Promise<ServerPosition[]> {
  return (await getProgressState(work)).positions
}

export async function getProgress(
  work: string,
): Promise<StoredProgress | undefined> {
  const [newest] = await getProgressPositions(work)
  if (!newest) return undefined
  const { edition, slot, end } = newest
  return end === undefined ? { edition, slot } : { edition, slot, end }
}

/**
 * `keepalive: true` is what lets this survive the page going away —
 * `App.tsx`'s `visibilitychange`/`pagehide` handlers flush a pending write
 * exactly when the page might not run another line of JS, and a plain
 * `fetch` there is liable to be cancelled by the browser before the request
 * leaves. `navigator.sendBeacon` is the usual tool for that moment, but it
 * always sends a `POST`, and this route is registered as `GET`/`PUT` only
 * (`taiyaku-serve`'s `routes.rs`) — a `sendBeacon` call here would 405
 * against a route that was never taught to accept it, so `fetch` with
 * `keepalive: true` is the one that actually works. The body here is a few
 * bytes of JSON, well under the keepalive request's ~64 KiB total-body
 * budget, so there is no reason to reserve this flag for only the unload
 * path — every write gets the same resilience.
 *
 * Each save is held in `savesOut` until it settles, so `progressSaved` can
 * wait for it.
 */
export function putProgress(
  work: string,
  progress: PutProgressBody,
  { afterPending = false }: { afterPending?: boolean } = {},
): Promise<PutProgressResult> {
  // A volume handoff can flush a partial save and then send completion. The
  // partial save must not reach storage after completion, or vice versa on
  // a quick return and turn in the outgoing volume.
  const prior = [...savesOut]
    .filter(
      ([, pending]) =>
        pending.work === work && (afterPending || pending.ordered),
    )
    .map(([save]) => save)
  const save = prior.length
    ? Promise.allSettled(prior).then(() => sendProgress(work, progress))
    : sendProgress(work, progress)
  savesOut.set(save, { work, ordered: afterPending || prior.length > 0 })
  const settled = () => {
    savesOut.delete(save)
  }
  void save.then(settled, settled)
  return save
}

async function sendProgress(
  work: string,
  progress: PutProgressBody,
): Promise<PutProgressResult> {
  const res = await request(`/api/works/${seg(work)}/progress`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify(progress),
    keepalive: true,
  })
  if (res.status === 409) {
    return {
      kind: 'conflict',
      ...parseProgressState(await res.json(), 'writing progress 409'),
    }
  }
  if (!res.ok)
    throw new Error(`writing progress: ${res.status} ${await res.text()}`)
  return { kind: 'saved' }
}

/** The progress saves sent and not yet settled. */
const savesOut = new Map<
  Promise<PutProgressResult>,
  { work: string; ordered: boolean }
>()

/**
 * Settles once every progress save sent before the call has settled; never
 * rejects. A reader as it opens and the Library views' reads wait on it,
 * through `progressSavedWithin`, so a read after reading answers with the
 * position just saved, where that save settles within the bound, rather than
 * the one before it; a failed save has nothing more to wait for, and a save
 * sent after the call is not this read's to wait for.
 */
export async function progressSaved(): Promise<void> {
  await Promise.allSettled(savesOut.keys())
}

/**
 * How long a reader opening, or a Library view's read (`pageReads.ts`), waits
 * for the progress saves still out before it reads anyway: a save the network
 * holds open, as a half-open connection can, must not keep the reader from
 * opening or a view on its wait. It stays under `scanFeed.ts`'s
 * `SCAN_END_HOLD_MS`, so a held save alone delays a scan's end by this and a
 * round trip, rather than holding it to that cap. A book opened again waits as
 * long for its notes writes still out, and a page reader whose address names an
 * edition for the library to say whether it is a book.
 */
export const OPENING_SAVE_WAIT_MS = 2000

/** `progressSaved`, or `ms` after the call, whichever comes first; never rejects. */
export async function progressSavedWithin(ms: number): Promise<void> {
  let timer: ReturnType<typeof setTimeout> | undefined
  const late = new Promise<void>((resolve) => {
    timer = setTimeout(resolve, ms)
  })
  try {
    await Promise.race([progressSaved(), late])
  } finally {
    clearTimeout(timer)
  }
}

/** How many progress saves are out: exported for its tests. */
export function progressSavesOut(): number {
  return savesOut.size
}

/** The notes document and the validator a write has to be conditional on. */
export interface FetchedNotes {
  doc: NotesDoc
  /** Absent only from a server older than the notes route. */
  etag?: string
}

/**
 * Every note on a work.
 *
 * A work nobody has annotated answers with an empty document rather than a
 * 204, unlike `getProgress` above — writing notes requires `If-Match`, and a
 * client that had never seen a document would have no validator to send for
 * its first write. So there is no "nothing recorded" case to handle here:
 * there is always a document and always a tag.
 */
export async function getNotes(
  work: string,
  signal?: AbortSignal,
): Promise<FetchedNotes> {
  const res = await request(
    `/api/works/${seg(work)}/notes`,
    signal && { signal },
  )
  if (!res.ok)
    throw new Error(`reading notes: ${res.status} ${await res.text()}`)
  return {
    doc: (await res.json()) as NotesDoc,
    etag: res.headers.get('etag') ?? undefined,
  }
}

/**
 * Replace a work's notes, conditionally.
 *
 * `If-Match` is required by the server rather than optional here, the same as
 * `patchAlignment` below: two devices annotating one work is the same shape as
 * two correcting it, and last-write-wins would discard a note with nothing
 * anywhere saying so. The response body is the stored document, so a caller
 * refreshes from this rather than making a second request that could already
 * be out of date again.
 *
 * No `keepalive`, unlike `putProgress`: a note is a deliberate act the reader
 * is watching the result of, not a background write that has to survive the
 * tab going away.
 *
 * **The returned `etag` is `undefined` where the response carried no `ETag`,
 * and that is not a shrug.** `routes.rs`'s `put_notes` always sends one on a
 * success, so reaching it means a proxy stripped the header or the server is
 * older than this route — and either way the caller is now holding a document
 * it has no validator for. `notesWrite.ts`'s `writeGate` is what that answer
 * runs into: the next write is refused and the reader is told, rather than
 * every write from here on being a silent no-op.
 */
export async function putNotes(
  work: string,
  etag: string,
  doc: NotesDoc,
  signal?: AbortSignal,
): Promise<FetchedNotes> {
  const res = await request(`/api/works/${seg(work)}/notes`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json', 'if-match': etag },
    body: JSON.stringify(doc),
    signal,
  })
  if (!res.ok)
    throw new Error(`writing notes: ${res.status} ${await res.text()}`)
  return {
    doc: (await res.json()) as NotesDoc,
    etag: res.headers.get('etag') ?? undefined,
  }
}

export interface CorrectionRequest {
  from: string
  to: string
  /** A slot of `from`, in span notation — see `correction.ts`'s `spanOf`. */
  a: string
  /** A slot of `to`, or `null` to unpair `a`. */
  b: string | null
  note?: string
}

/**
 * Write one hand correction, and get the document it produced.
 *
 * `If-Match` is required by the server, not optional here: two devices
 * correcting one work is the same shape as two writing progress, and last
 * write wins would discard the other one's correction with nothing anywhere
 * saying so. The response body is the updated sidecar, so a caller refreshes
 * its resolver from this rather than making a second request that could
 * already be out of date again.
 *
 * No `keepalive` here, unlike `putProgress`: a correction is a deliberate act
 * a reader is watching the result of, not a background write that has to
 * survive the tab going away.
 *
 * The thrown message carries `res.status` ahead of the body, as most writes
 * in this file do — a caller telling a stale-validator `412` apart from a
 * malformed-body `400` or a missing-`If-Match` `428` needs the status, not
 * just the server's prose. The body text still comes along too: on a `412`
 * it names the fresh `ETag`, which is what a caller needs to retry.
 * (`listKeys` and `listSessions` throw on status alone: the account screen
 * draws the last good list over a failed one and says nothing of it.)
 */
export async function patchAlignment(
  work: string,
  etag: string,
  correction: CorrectionRequest,
): Promise<FetchedSidecar> {
  const res = await request(`/api/works/${seg(work)}/alignments`, {
    method: 'PATCH',
    headers: { 'content-type': 'application/json', 'if-match': etag },
    body: JSON.stringify(correction),
  })
  if (!res.ok)
    throw new Error(`correcting ${work}: ${res.status} ${await res.text()}`)
  return { json: await res.text(), etag: res.headers.get('etag') ?? undefined }
}

export interface FetchedTruth {
  doc: TruthDoc
  /** Absent only from a server older than the truth route, or a proxy that stripped it. */
  etag?: string
}

/** Every labelled box on a work. */
export async function getTruth(work: string): Promise<FetchedTruth> {
  const res = await request(`/api/works/${seg(work)}/truth`)
  if (!res.ok)
    throw new Error(`reading truth: ${res.status} ${await res.text()}`)
  return {
    doc: (await res.json()) as TruthDoc,
    etag: res.headers.get('etag') ?? undefined,
  }
}

/**
 * Replace a work's truth document, conditionally.
 *
 * `If-Match` is required by the server rather than optional here, as for
 * `putNotes`. The stakes are higher than notes: a labelling session is hours
 * of human work that exists nowhere else, and last-write-wins would discard
 * it silently.
 */
export async function putTruth(
  work: string,
  etag: string,
  doc: TruthDoc,
): Promise<FetchedTruth> {
  const res = await request(`/api/works/${seg(work)}/truth`, {
    method: 'PUT',
    headers: { 'content-type': 'application/json', 'if-match': etag },
    body: JSON.stringify(doc),
  })
  if (!res.ok)
    throw new Error(`writing truth: ${res.status} ${await res.text()}`)
  return {
    doc: (await res.json()) as TruthDoc,
    etag: res.headers.get('etag') ?? undefined,
  }
}

/** What a dictionary says of a word: its headword, part of speech and senses, and the form looked up where that is not the headword. */
export interface DictionaryEntry {
  word: string
  pos: string
  glosses: string[]
  via: string | null
}

/**
 * `word` looked up in this server's dictionary for `lang`, the reader's word
 * never leaving the server; `undefined` where it has none for the language,
 * which is the server's 404.
 */
export async function lookUpWord(
  lang: string,
  word: string,
): Promise<DictionaryEntry[] | undefined> {
  const res = await request(
    `/api/dictionary/${encodeURIComponent(lang)}/${encodeURIComponent(word)}`,
  )
  if (res.status === 404) return undefined
  if (!res.ok) {
    throw new Error(`looking up ${word}: ${res.status} ${await res.text()}`)
  }
  return (await res.json()) as DictionaryEntry[]
}

/**
 * The longest word `text` begins with in this server's dictionary for `lang`,
 * for a language written without spaces: its `length` in UTF-16 units, none
 * matched where it is 0, and its entries; `undefined` where the server has no
 * dictionary for the language. `text` is at most 16 code points, the most the
 * server takes.
 */
export async function lookUpAt(
  lang: string,
  text: string,
): Promise<{ length: number; entries: DictionaryEntry[] } | undefined> {
  const res = await request(
    `/api/dictionary/${encodeURIComponent(lang)}/at/${encodeURIComponent(text)}`,
  )
  if (res.status === 404) return undefined
  if (!res.ok) {
    throw new Error(`looking up ${text}: ${res.status} ${await res.text()}`)
  }
  return (await res.json()) as { length: number; entries: DictionaryEntry[] }
}
