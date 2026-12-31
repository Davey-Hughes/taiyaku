/**
 * The `/api/library/roots*` and scan-control API, and the settings area's own
 * tab list — spec C4 §2 and §3.
 *
 * **Separate from `library.ts`** for the reason that file gives for being
 * separate from `api.ts`: the two share a session and nothing else. Every
 * route here is admin-gated and all but two of them write; nothing in browse
 * does either. The Libraries screen's own client is `libraries.ts`.
 *
 * **`TABS` lives here rather than in `Config.tsx`** so that the sub-nav which
 * draws it and the index redirect which picks a landing screen read one list.
 * Two lists is a tab with no route behind it, or a redirect into nothing —
 * and neither shows up until somebody clicks.
 *
 * **`regimeFacts` is a pure function over a `Root`**, for the reason
 * `library.ts` keeps its chip and sort helpers rather than inlining them: the
 * part worth testing is the facts, not the `<dl>` they land in.
 */
import { getJson, sendJson } from './api'
import { NEW_ACCOUNT, NEW_LIBRARY } from './configAddress'
import { JOINING_DOT } from './joiningDot'
import type { ScanStep } from './scanFeed'
import { inUtc } from './utc'

/** One tab of the settings area. */
export interface Tab {
  /** The path segment under `/config`. */
  path: string
  label: string
  /**
   * The tab has pages beneath its path, which its screen routes itself. A
   * tab without them sends a path beneath it to the leading tab, as any
   * other path that names nothing.
   */
  pages?: true
  /**
   * The path segment under `/config` of the page that makes one of the
   * tab's things. Outside the tab's own path, whose segments are the things'
   * names, so that no name is reserved; the tab is still the current one
   * there.
   */
  make?: string
}

/** `address`'s path under `/config`, as a `Tab` names one. */
const underConfig = (address: string): string =>
  address.replace(/^\/config\//, '')

/**
 * The settings area's tabs, in the order the sub-nav draws them.
 *
 * **Read twice** — by `Config.tsx`'s sub-nav, and by its index redirect, which
 * sends a bare `/config` to `TABS[0]`. So the landing screen is whichever tab
 * leads this list, not a separate decision somewhere else.
 */
export const TABS: Tab[] = [
  {
    path: 'libraries',
    label: 'Libraries',
    pages: true,
    make: underConfig(NEW_LIBRARY),
  },
  {
    path: 'users',
    label: 'Users',
    pages: true,
    make: underConfig(NEW_ACCOUNT),
  },
  { path: 'rules', label: 'Rules' },
  { path: 'backup', label: 'Backup' },
  { path: 'split-editions', label: 'Split editions' },
]

/**
 * Which tab `pathname` belongs to, including its `make` page, case-folded
 * as the router matches paths.
 */
export function activeConfigTab(pathname: string): Tab | undefined {
  const at = pathname.toLowerCase()
  const under = (path: string) =>
    at === `/config/${path}` || at.startsWith(`/config/${path}/`)
  return TABS.find(
    (tab) => under(tab.path) || (tab.make !== undefined && under(tab.make)),
  )
}

/** One `root` row, as `GET /api/library/roots` sends it. */
export interface Root {
  id: number
  path: string
  edition_key: string | null
  default_kind: string | null
  default_language: string | null
  /**
   * Patterns a scan skips, one gitignore pattern per line — **stored, read
   * back and applied.** `scan_root_inner` compiles them into an `Excluder`
   * and `measure_dir` consults it before descending: O92.
   */
  exclude_globs: string | null
  /** `null` for Automatic, `0` for Off, otherwise Every's interval. */
  scan_interval_secs: number | null
  /** Whether `<root>/.taiyaku/` is kept — migration 012, off by default. */
  keeps_documents: boolean
  /** `null` until this root has been scanned once. */
  last_scan_at: string | null
  /**
   * `ok`, `refused` or `failed`; `waiting` from the server's scan while
   * another job holds the job lock or another derive the lease (O51),
   * `deriving` until its derive ends, `interrupted` where a restart found
   * either (O186), and `cancelled` where a cancelled job had not finished
   * it, which leaves `last_scan_at` as it was — `null` before any of these.
   */
  last_scan_status: string | null
  /**
   * When a cancel paused it, or a start that gave up on a scan that kept
   * ending the server (O456), UTC as the store writes `datetime('now')`: the
   * scheduler leaves it alone until Scan is pressed. `null` while not paused.
   */
  paused_at: string | null
  /**
   * `last_scan_at` plus the interval the scheduler scans it at: `null` for
   * Off, and for a directory the scheduler takes at its next tick, one never
   * scanned or scanned at a time it cannot read. `scan_interval_secs` tells
   * the two apart.
   */
  next_scan_at: string | null
}

/**
 * What `watch::probe` found — an *experiment*, per spec B §8, not a lookup.
 *
 * **Only the two routes that add a directory carry this**:
 * `POST /api/library/libraries` and `POST /api/library/libraries/{id}/dirs`.
 * The list route does not, and re-probing every directory on every page load
 * would turn a page load into N filesystem experiments. Spec §3.1: a stated gap beats an invented number.
 */
export interface Probe {
  watching: boolean
  watch_reason: string | null
}

/**
 * The row a directory's adding minted or linked, and the probe it ran. A
 * library's make route answers a list of these, and a directory's own add
 * route answers one.
 *
 * **A link runs no probe**, so `watching` and `interval_secs` are `null` for
 * a directory another library already held: the probe writes a file into the
 * directory, and the directory was probed when it was first added.
 */
export interface Added {
  root: Root
  watching: boolean | null
  watch_reason: string | null
  /** The interval the probe implies, reported and not stored. */
  interval_secs: number | null
  /** The libraries, by name, that held it before this add: none for a new one. */
  also_in: string[]
  /**
   * The add asked for a schedule other than the one the row keeps: only a
   * link's can, as its directory's schedule is shared by every library that
   * holds it (O275).
   */
  schedule_kept: boolean
}

/**
 * A root's editable columns.
 *
 * **Absent and `null` mean different things**, which is why every field is
 * optional *and* nullable: the server reads an absent key as "leave this
 * column alone" and an explicit `null` as "clear it". `config_api`'s
 * `patch_nullable_text` is the other end of this.
 */
export interface RootPatch {
  edition_key?: string | null
  default_kind?: string | null
  default_language?: string | null
  exclude_globs?: string | null
  scan_interval_secs?: number | null
  keeps_documents?: boolean
}

/** One `DeriveReport::orphan_documents` entry. */
export interface Orphan {
  path: string
  title: string | null
  absorbed_into: { slug: string; title: string } | null
}

/**
 * `DeriveReport::kept_seed_rule`: seeded rule 1 as the person edited or turned
 * it off, which the migration to the directory rule kept.
 */
export interface KeptSeedRule {
  id: number
  /** 1-based, in the order the rule list shows the rules. */
  position: number
  /** Its note, else its pattern. */
  name: string
  enabled: boolean
}

/** One `DeriveReport::declined_documents` entry. */
export interface Declined {
  path: string
  title: string | null
}

/** `scan::ScanReport` — what the walk found. */
export interface Walk {
  root: string
  dirs: number
  files: number
  added: number
  updated: number
  gone: number
  /** Spec B §8.1's refusal, or `null` where the scan was applied. */
  refused: string | null
  unreadable_dirs: string[]
  /** Directories `root.exclude_globs` named, never descended into. */
  excluded_dirs: string[]
  /** Files a pattern named. A count, not a list — a library may exclude thousands. */
  excluded_files: number
  /**
   * Lines of `exclude_globs` that `ignore` refused, each naming itself, and
   * one entry, naming none, if the set then would not compile, when the whole
   * set goes.
   */
  bad_exclude_patterns: string[]
  /** Rows dropped because a pattern now covers them — not because a file vanished. */
  forgotten_by_exclusion: number
  /** Rows taken over from the directories around this one, whose files it now governs. */
  taken_over: number
}

/**
 * `derive::Unreadable` — why derivation made nothing of an entry, one field
 * per cause (O90).
 *
 * `total` and `refused_format` are the server's own sums, sent so this
 * client draws them rather than re-implementing either.
 */
export interface Unreadable {
  /** Every entry counted for any cause. */
  total: number
  /** `by_format`'s counts, summed. */
  refused_format: number
  /**
   * Entries in a format taiyaku does not read, by `scan_entry.format` token
   * (`unknown` for a file no signature matched). A format that refused
   * nothing has no key.
   */
  by_format: Record<string, number>
  /**
   * Containers whose pages the walk could not count, each by its full path:
   * an archive that would not open, or one holding no page image taiyaku
   * reads.
   */
  uncounted: string[]
  /** Files gone before they could be hashed or measured, by full path. */
  vanished: string[]
  /** Copies whose file is there but would not open to measure its page height, by full path. */
  unmeasured: string[]
  /** Containers holding no page images of their own — a layout, not a fault. */
  no_pages: number
}

/**
 * `derive::DeriveReport` — what derivation made of the walk.
 *
 * **Every field, because the server sends every one.** The
 * route destructures both reports with no `..` precisely so a field cannot go
 * missing on the way out; a client type that omitted one would undo that at
 * the last step. C4 §3's discipline is that a scan names what it did not do.
 */
export interface Derived {
  series: number
  works: number
  editions: number
  members: number
  chapters_in_entries: number
  /** Extras and chapter ranges split out of chapter entries between volumes. */
  between_volumes: number
  /** Chapters placed in a volume by their pages, as a member or a spare. */
  chapters_by_pages: number
  /** Chapters placed in a volume by hand (`chapter_placement`). */
  chapters_by_hand: number
  chapters_by_name: number
  /**
   * Each chapter series read as the one volume series its name matches
   * without punctuation (O884), as `Bocchi the Rock → Bocchi the Rock! (72
   * chapters)`.
   */
  folded_series: string[]
  /**
   * Each title filed as several series because its numbering restarts (O962),
   * as `X-Force → X-Force (2002), X-Force (2014)`.
   */
  split_series: string[]
  /**
   * Entries left unread as Titletree's covers: a `thumbnails` directory
   * beside a `mangas` one, and each entry beneath it.
   */
  titletree_thumbnails: number
  unreadable: Unreadable
  suppressed: number
  rekeyed: number
  kept_editions: number
  emptied_works: number
  unfolded_works: number
  unfoldable: string[]
  unreadable_hand: string[]
  repaired_documents: number
  unwritable_documents: string[]
  orphan_documents: Orphan[]
  declined_documents: Declined[]
  stale_documents: string[]
  moved_positions: number
  lost_positions: number
  moved_notes: number
  dropped_notes: number
  /**
   * Reading positions and notes that could not follow their page to another
   * work or key (design §7), and positions a newer one pushed to another key.
   * Counted on every derive that finds them, so a steady number is rows still
   * waiting, but a volume's once. One the same derive then sent to the edition
   * that shows its file is left out. The count also holds rows whose page left
   * the library, a chapter replaced or deleted: a position until its reader
   * saves a new place there, a note until its reader moves or deletes it.
   */
  waiting_rows: number
  /**
   * Volumes marked read because a reader's position on the chapter entry lay
   * past every page the volume took from that entry.
   */
  read_through: number
  moved_truth_pages: number
  moved_truth_collisions: number
  discarded_rows: number
  uncarried_alignments: number
  series_holding_no_work: number
  merged: number
  unrecognised_kinds: number
  raised: number
  root_removed_mid_derive: number
  marked_missing: number
  found_again: number
  /**
   * Files that joined another group's work as an edition because their pages
   * matched one of its volumes. Counted on every derive: a join is a standing
   * fact of the files and the match rows.
   */
  joined: number
  /**
   * Works that joined nothing and moved into the series their directory's
   * joined files went to. Counted on every derive, as `joined` is.
   */
  followed: number
  /**
   * Pairs joined by content whose alignment the derive did not write, so a
   * join without its ⇄ says why. Counted on every derive.
   */
  unwritten_alignments: number
  /** Editions a join, an unjoin or a Split moved onto the work holding their file. */
  moved_editions: number
  /**
   * Editions whose move was refused, left standing on both works, each named
   * in `unfoldable`. Counted on every derive, which tries the move again.
   */
  unmoved_editions: number
  /**
   * Files filed as spares: a copy of a volume its edition does not show, or
   * a member's bytes again elsewhere. Counted on every derive.
   */
  spares: number
  /**
   * Copies shown as editions of their own (`raw-2`, …), by a library's
   * switch or because a library reaching one does not reach the best.
   * Counted on every derive.
   */
  copy_editions: number
  /** Works whose name is a range of volumes, each a book of its own. Counted on every derive. */
  ranged: number
  /** Works shown as a comic's issues, each a book with a number of its own. Counted on every derive. */
  issues: number
  /**
   * Editions this derive did not write, each of whose files is a spare, shown
   * by an edition it wrote, or gone, so deleted rather than left serving a
   * spare's pages or a file twice. Their readers' rows follow their page where
   * a file became a spare, or the files went to another key or a chapter's to
   * another work, and wait on the old key where another directory's copy is
   * shown for one of them, among other cases, unless the file is shown.
   */
  retired_editions: number
  /**
   * Editions left standing though they hold a file filed as a spare, as
   * another of their files is one the derive cannot account for. Counted on
   * every derive.
   */
  unretired_editions: number
  /**
   * Page flags dropped because the copy they marked is no longer the one shown
   * there, or because another file took their file's place.
   */
  dropped_page_flags: number
  /**
   * Solver alignments dropped where no stored pair names the two copies their
   * editions show now, or names them with other page counts.
   */
  dropped_alignments: number
  /**
   * The rule 1 the migration to the directory rule kept, or `null` where it
   * kept none. Named on every derive, on or off: a standing fact about the
   * rules. Where both it and the directory rule give a book a series, the
   * later of the two decides, and a drag can change which that is, so nothing
   * here says which. A book only one of them gives a series to keeps that
   * series in either order, and the directory rule gives none to a book alone
   * in its own directory.
   */
  kept_seed_rule: KeptSeedRule | null
}

/** A scan that ran to the end. */
export interface FinishedScan {
  scan: Walk
  derive: Derived
}

/** A scan that failed or panicked, or whose walk was refused. */
export interface FailedScan {
  error: string
}

/**
 * A directory a cancelled job had not finished, with the job's step. One
 * whose walk was refused before the cancel keeps its `FailedScan`.
 */
export interface CancelledScan {
  cancelled: { step: ScanStep }
}

export type ScanOutcome = FinishedScan | FailedScan | CancelledScan

/**
 * Whether `report` holds a failure; `scanCancelled` tells the third shape.
 *
 * A type guard rather than a field: the server sends different objects
 * under one key and none carries a discriminant, so the narrowing has to
 * be structural. Written once here so no screen invents a second test for it.
 */
export function scanFailed(outcome: ScanOutcome): outcome is FailedScan {
  return 'error' in outcome
}

/** Whether `report` is a cancelled job's, by the key only that shape has. */
export function scanCancelled(outcome: ScanOutcome): outcome is CancelledScan {
  return 'cancelled' in outcome
}

/** `GET /api/library/roots/{id}/scan`. */
export interface ScanStatus {
  root_id: number
  running: boolean
  /** Present only while the registry holds an entry for this root. */
  elapsed_secs?: number
  /** `null` while running — `ScanProgress` has nothing to report until done. */
  report: ScanOutcome | null
  last_scan_at: string | null
  last_scan_status: string | null
}

/** What removing a root costs. */
export interface Removal {
  works: number
  positions: number
  notes: number
  /**
   * The in-progress positions on works this removal keeps whose page it
   * takes: each whose stored page the layout holds before the removal and
   * not after its re-derive. One on a work that goes is in `positions`
   * instead.
   */
  positions_page_gone: number
  /**
   * `positions_page_gone` for notes, which resolve only on the page and half
   * they were written on: a note whose half is gone counts here, where a
   * position on it would not.
   */
  notes_page_gone: number
  /**
   * The accounts, by name, every one of whose grants is of a library this
   * removal deletes (`libraries_removed`), and who will see no library after
   * it. Empty where no library goes. An administrator is never named: it sees
   * every library whatever its grants say.
   */
  left_with_no_library: string[]
  /**
   * Every library, by name, the removal empties, which the server deletes
   * with its last directory: a directory several libraries hold can empty
   * each of them.
   */
  libraries_removed: string[]
  /**
   * The directories a library's removal leaves standing, because another
   * library holds each too, with the libraries, by name, that keep it. Always
   * empty for a directory's removal, which takes it out of every library.
   */
  kept: { path: string; libraries: string[] }[]
}

/**
 * `DELETE /api/library/roots/{id}`'s answer, for a dry run and a real removal
 * alike — the same body either way, with `dry_run` saying which it was.
 */
export interface RemovalAnswer {
  removed: Removal
  derive: Derived
  dry_run: boolean
}

// --- the client -----------------------------------------------------------

/**
 * `sendJson` resolves `T | undefined` because a 204 has nothing to parse, and
 * `patchRoot` below is this module's one route that answers one. Narrowed
 * here rather than by overloading `sendJson`, for the reason `curation.ts`'s
 * own copy of this helper gives: teaching the shared plumbing that a body
 * argument implies a non-empty reply would be a lie told to every caller.
 * Exported for `scanFeed.ts`'s cancel, rather than copied there too.
 */
export async function expectBody<T>(sent: Promise<T | undefined>): Promise<T> {
  const body = await sent
  if (body === undefined)
    throw new Error('expected a JSON body, got an empty 204')
  return body
}

export const listRoots = () => getJson<{ roots: Root[] }>('/api/library/roots')

/** Change only the columns `patch` names. Answers 204. */
export const patchRoot = (id: number, patch: RootPatch) =>
  sendJson<void>(`/api/library/roots/${id}`, 'PATCH', patch)

/**
 * What removing root `id` would cost, without removing anything.
 *
 * **`?dry_run=true` spelled exactly.** The server refuses an unknown query
 * key rather than dropping it — `deny_unknown_fields` — since a dropped
 * `?dryrun=true` would answer 200 and run the real, committed removal.
 */
export const removalCost = (id: number): Promise<RemovalAnswer> =>
  expectBody(
    sendJson<RemovalAnswer>(`/api/library/roots/${id}?dry_run=true`, 'DELETE'),
  )

/** The real thing. C4 §2 calls this the most destructive action in the product. */
export const removeRoot = (id: number): Promise<RemovalAnswer> =>
  expectBody(sendJson<RemovalAnswer>(`/api/library/roots/${id}`, 'DELETE'))

/**
 * Start a scan. Answers 202 and the status URL; a scan already running
 * against this root answers 409 naming the one in flight.
 *
 * **`library` is the library whose page asks**, which must hold the
 * directory. The scan is filed under it, so another library holding the
 * directory says whose page started it; one asked for with none is filed
 * under no library where several hold the directory.
 */
export const startScan = (
  id: number,
  library?: number,
): Promise<{ root_id: number; status_url: string }> =>
  expectBody(
    sendJson<{ root_id: number; status_url: string }>(
      library === undefined
        ? `/api/library/roots/${id}/scan`
        : `/api/library/roots/${id}/scan?library=${library}`,
      'POST',
    ),
  )

export const scanStatus = (id: number) =>
  getJson<ScanStatus>(`/api/library/roots/${id}/scan`)

/**
 * How often the scan feed (`scanFeed.ts`) is asked while a job runs, and a
 * hold a page drew from a status read is read again: a held removal on
 * `LibraryPage` and `DirPage` while the feed shows no job to end it, and a
 * derive or the job lock in `deriveHold.ts`.
 *
 * **One second, and it is a guess**, chosen against the cost of asking
 * rather than against the scan being watched, whose cost O210 records.
 */
export const SCAN_POLL_MS = 1000

/**
 * How many failed reads of a hold in a row (`SCAN_POLL_MS`'s) are survived
 * before the page gives the hold up and says so.
 *
 * **One blip must not free what still holds**: a proxy 502, or `SQLITE_BUSY`
 * while a scan's writes hold the file, would free buttons the server still
 * refuses. Three is chosen, not measured: long enough to ride out a blip at
 * a second apiece, short enough that a broken route says so.
 */
export const POLL_MISSES_ALLOWED = 3

// --- pure helpers ---------------------------------------------------------

export const SCAN_INTERVAL_UNIT_SECS = {
  minutes: 60,
  hours: 3600,
  days: 86400,
} as const

export type ScanIntervalUnit = keyof typeof SCAN_INTERVAL_UNIT_SECS

/** The largest exact unit for a positive interval, falling back to minutes. */
export function scanIntervalUnit(secs: number): ScanIntervalUnit {
  if (secs > 0) {
    if (secs % SCAN_INTERVAL_UNIT_SECS.days === 0) return 'days'
    if (secs % SCAN_INTERVAL_UNIT_SECS.hours === 0) return 'hours'
  }
  return 'minutes'
}

/**
 * A scan interval in the editor's units, rounding minutes down. A legacy
 * interval under a minute reads in seconds.
 */
export function humanInterval(secs: number): string {
  if (secs >= SCAN_INTERVAL_UNIT_SECS.minutes) {
    const unit = scanIntervalUnit(secs)
    return `${Math.floor(secs / SCAN_INTERVAL_UNIT_SECS[unit])}${unit[0]}`
  }
  return `${secs}s`
}

/**
 * Whether a stored interval is Off: the scheduler reads 0 or less so
 * (`schedule::every`), and a page that drew a negative one as an interval would
 * promise a scan that never comes.
 */
const isOff = (secs: number | null) => secs !== null && secs <= 0

/**
 * How often a directory is scanned, in the words its facts and the library
 * page's Scan every column share: `automatic`, `off`, or the interval as it is
 * stored, even one under the minimum, which `nextScan` shows the scheduler
 * reading as the minimum.
 */
export function scanEvery(root: Pick<Root, 'scan_interval_secs'>): string {
  if (root.scan_interval_secs === null) return 'automatic'
  if (isOff(root.scan_interval_secs)) return 'off'
  return humanInterval(root.scan_interval_secs)
}

/**
 * The schedule a link kept where its add asked for another, as a sentence
 * ends with it, or `undefined` where it kept none. An unticked add asked for
 * Automatic, so it is said there too: a shared Off means no scan comes (O275).
 */
export function keptSchedule(
  added: Pick<Added, 'schedule_kept' | 'root'>,
): string | undefined {
  if (!added.schedule_kept) return undefined
  const every = scanEvery(added.root)
  const secs = added.root.scan_interval_secs
  return secs !== null && secs > 0 ? `every ${every}` : every
}

/**
 * What a never-scanned directory set to Off says after "never": neither the
 * scheduler nor startup scans it, so a bare "never" would read as a first
 * scan still to come (O275). Nothing while a pressed scan waits: its status
 * is `waiting`, as that scan waits only for the job lock.
 */
const untilPressed = (
  root: Pick<Root, 'last_scan_status'> &
    Partial<Pick<Root, 'scan_interval_secs'>>,
): string[] =>
  isOff(root.scan_interval_secs ?? null) && root.last_scan_status !== 'waiting'
    ? ['until Scan is pressed']
    : []

/**
 * When a directory is next scanned: `off`, `due` where the server sends no
 * time for a directory it scans, or the time.
 *
 * **Off is read from the interval**, as the server sends `null` for Off and
 * for due alike.
 */
export function nextScan(
  root: Pick<Root, 'scan_interval_secs' | 'next_scan_at'>,
): string {
  if (isOff(root.scan_interval_secs)) return 'off'
  return root.next_scan_at === null ? 'due' : inUtc(root.next_scan_at)
}

/**
 * When a directory was last scanned, part by part, for a cell whose line may
 * wrap between them: the time alone where the scan went well, and its
 * outcome after it where it did not.
 */
export function lastScanParts(
  root: Pick<Root, 'last_scan_at' | 'last_scan_status'> &
    Partial<Pick<Root, 'scan_interval_secs'>>,
): string[] {
  if (root.last_scan_at === null) return ['Never', ...untilPressed(root)]
  return root.last_scan_status === 'ok'
    ? [inUtc(root.last_scan_at)]
    : [inUtc(root.last_scan_at), root.last_scan_status ?? 'outcome unrecorded']
}

/**
 * `lastScanParts` as one piece of text, its dots held to the words either
 * side (`JOINING_DOT`), so that a line wrapping in it neither starts nor
 * ends with one.
 */
export function lastScan(
  root: Pick<Root, 'last_scan_at' | 'last_scan_status'> &
    Partial<Pick<Root, 'scan_interval_secs'>>,
) {
  return lastScanParts(root).join(JOINING_DOT)
}

/**
 * C4 §3's regime facts, from what this client knows — watch, interval, and
 * last and next scan, in Part C §4.3's order — each beside what it is *about*.
 *
 * The spec's example would now read
 * `watching 156 directories · scanning every 1d · last scan 2h ago, 0 changes`.
 * Two of those figures are not available here: the directory count and the
 * change count both belong to a scan report, not to a `root` row, so this
 * draws the facts the row does carry and `ScanReport` draws the rest.
 *
 * **A sentence is the wrong shape for them.** Joined with `·`, they would put
 * one more `·`-separated piece on the line than there are facts — the last
 * scan appending its own outcome — and a bare value does not say what it is:
 * `unknown — probed when a directory is added` is only legible beside the word
 * `watch`, `never` beside `last scan`, and `due` beside `next scan`. Each arm
 * has a fallback, as labels rather than omission are what make a missing fact
 * readable (spec §11.6); only a paused directory's next scan is left out.
 *
 * **`probe` is optional and its absence is stated, not defaulted.** Only
 * the two routes that add a directory run the probe, so a directory loaded from
 * the list has no watch state at all — and "watching" would be a claim, while
 * "not watching" would be a different one.
 */
export function regimeFacts(
  root: Root,
  probe?: Probe,
  scanning = false,
): Array<{ label: string; value: string }> {
  const watch =
    probe === undefined
      ? 'unknown — probed when a directory is added'
      : probe.watching
        ? 'watching'
        : probe.watch_reason === null
          ? 'probe failed'
          : `probe failed: ${probe.watch_reason}`

  const last = scanning
    ? // The step line under the facts says what the scan is doing: the last
      // scan's word beside it would read as the running scan's outcome, and
      // a first scan's `never` would deny the scan the line shows (O455).
      'scanning…'
    : root.last_scan_at === null
      ? ['never', ...untilPressed(root)].join(JOINING_DOT)
      : `${inUtc(root.last_scan_at)}${JOINING_DOT}${root.last_scan_status ?? 'outcome unrecorded'}`

  return [
    { label: 'watch', value: watch },
    { label: 'scan every', value: scanEvery(root) },
    { label: 'last scan', value: last },
    // The scheduler passes a paused directory over until Scan is pressed, as
    // the page's paused line says: `due` or a time would promise a scan that
    // never comes.
    ...(root.paused_at === null
      ? [{ label: 'next scan', value: nextScan(root) }]
      : []),
  ]
}

/**
 * The HTTP status inside one of this module's thrown messages, if it carries
 * one.
 *
 * `api.ts` throws `` `${path}: ${status} ${body}` ``, and a caller that needs
 * to act on the status — a directory's row treats a 409 from `startScan` as
 * proof a scan is running — would be fooled by `message.includes('409')`,
 * which is satisfied by a 409 *anywhere*: removing root 409 from another tab
 * produces a 404 whose body reads `there is no directory 409`, and the screen
 * would enter a fake running state on the strength of the id. Anchored to the
 * start, where the path (which never contains a space) is followed by `: ` and
 * the status.
 */
export function statusOf(message: string): number | undefined {
  const found = /^\S+: (\d{3})\b/.exec(message)
  return found === null ? undefined : Number(found[1])
}
