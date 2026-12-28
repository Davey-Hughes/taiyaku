/**
 * The align suggestions client: stored pairs of volumes whose pages match too
 * little to join by themselves, which an administrator may accept, dismiss, or
 * take back (align suggestions spec
 * `2026-12-20-content-matching-align-suggestions-design.md`, §8), and the pure
 * functions that word one for a screen.
 */
import { getJson, sendJson } from './api'
import { expectBody } from './config'
import { count } from './count'
import type { ProposalState } from './curation'
import type { Rule } from './rules'
import { volumeTag } from './workCuration'

/** One file of a pair, where the library holds it now. */
export interface AlignSide {
  sha256: string
  /** Its work's slug. */
  slug: string
  series: string
  volume: number | null
  volume_end: number | null
  /** Its edition's key. */
  key: string
  kind: string | null
  path: string
  pages: number
  /** Pages with each spread counted as its two halves: what V is a share of. */
  slots: number
}

/** Why an accept would join nothing, as the Open list names it. */
export type AlignRefusal =
  | 'key-taken'
  | 'held-by-rule'
  | 'held-by-hand'
  | 'split'
  | 'part-of-a-copy'

/** One row of the Align tab. */
export interface AlignSuggestion {
  /** The pair's id, which every decision names. */
  id: number
  v: number
  /** Slots in paired runs long enough to count: V's numerator. */
  long_paired: number
  a: AlignSide
  b: AlignSide
  decided_at: string | null
  /** Whether one work holds both files now. */
  in_effect: boolean
  /**
   * Why an accept would join nothing, where the Open list can say: what
   * derive would refuse, which the preview names in full. Absent elsewhere.
   */
  cannot_apply?: AlignRefusal
  /**
   * The directory holding the file that refusal names, the one that would
   * move where a key is taken: what tells two rows refused for one directory.
   */
  blocked_in?: string | null
}

/** The pairs of one state, best match first while they are open. */
export interface AlignList {
  suggestions: AlignSuggestion[]
  counts: { volume: number }
}

/** Where a file sits: `work` is a slug and `edition` a key. */
export interface AlignPlacement {
  series: string | null
  work: string
  edition: string
  /** The work's volume, which only a move's `after` carries. */
  volume?: number | null
  volume_end?: number | null
}

/** One file an accept would move. */
export interface AlignMove {
  path: string
  before: AlignPlacement
  after: AlignPlacement
}

/** A file a refusal names, and the volume holding it. */
export interface AlignNamed {
  sha256: string
  slug: string
  series: string
  volume: number | null
  volume_end: number | null
  key: string
  path: string
  /** The directory (root) holding it, `null` where none does now. */
  root_id: number | null
}

/**
 * Why no rule's series would file the moving file beside the holder and do
 * nothing else: a hand value holds it, the holder's name does not give the
 * volume it is in, the two files' names give two volumes, the rule would
 * take apart the moving file's volume, that of others it matches, or that of a
 * file it does not match, or a file waits to be hashed, so the last is not
 * known.
 */
export type NoSeries =
  | 'hand'
  | 'holder'
  | 'volume'
  | 'moving'
  | 'others'
  | 'unmatched'
  | 'waiting'

/** What the join step found in an accept's way, by the refusal's word. */
export type AlignBlocked =
  | {
      kind: 'key-taken'
      key: string
      holder: AlignNamed
      moving: AlignNamed
      /**
       * What a rule matches to reach the moving edition's files and no
       * other's, within the moving file's root: its directory, `/`-ended, or
       * its own path. `null` where nothing does.
       */
      pattern: string | null
      /** A key no edition of the volumes such a rule touches holds. */
      suggested_key: string
      /**
       * The title whose runs the rule giving that key would make one series
       * again, `null` where it ends no split.
       */
      ends_split: string | null
      /**
       * The series a rule sets to file it as another copy, as the server
       * finds one: `holder.series` is the title shown, which may differ.
       */
      set_series: string | null
      /** Why `set_series` is `null`, else `null`. */
      no_series: NoSeries | null
    }
  | {
      kind: 'held-by-rule'
      file: AlignNamed
      rule: {
        id: number
        kind: string
        pattern: string
        set_series: string | null
      } | null
    }
  | {
      kind: 'held-by-hand'
      file: AlignNamed
      hand: {
        title: string | null
        volume: number | null
        series: string | null
      }
    }
  | { kind: 'split'; files: [AlignNamed, AlignNamed]; pair: number | null }
  | { kind: 'part-of-a-copy'; part: AlignNamed; copy: AlignNamed[] }

/** What an accept would change, or why it would change nothing. */
export interface AlignPreview {
  moves: AlignMove[]
  reason: string | null
  /** The volumes it would leave with no file and with places or notes saved in them. */
  stranded?: Titled[]
  /**
   * Library updates would go on moving files after the accept, so `moves` is
   * empty (O1040).
   */
  moves_again?: boolean
  /** Where derive refused the join, what it found in the way. */
  blocked_by?: AlignBlocked
}

/** The expanded row. `preview` is `null` once the pair is decided. */
export interface AlignDetail {
  suggestion: AlignSuggestion
  /** 0-based pages that pair, as `[a, b]`. */
  pages: [number, number][]
  preview: AlignPreview | null
}

export const ALIGN_SUGGESTIONS_PREFIX = '/api/library/align-suggestions'

export const alignSuggestionsAddress = (state: ProposalState): string =>
  `${ALIGN_SUGGESTIONS_PREFIX}?state=${state}`

export const listAlignSuggestions = (state: ProposalState) =>
  getJson<AlignList>(alignSuggestionsAddress(state))

export const alignSuggestionDetail = (id: number) =>
  getJson<AlignDetail>(`/api/library/matches/${id}/suggestion`)

/** Answers the sequence of the library update that joins the files. */
export const acceptAlignSuggestion = (
  id: number,
): Promise<{ sequence: number }> =>
  expectBody(
    sendJson<{ sequence: number }>(`/api/library/matches/${id}/accept`, 'POST'),
  )

/** Answers the sequence of the library update that puts the files back. */
export const unacceptAlignSuggestion = (
  id: number,
): Promise<{ sequence: number }> =>
  expectBody(
    sendJson<{ sequence: number }>(
      `/api/library/matches/${id}/accept`,
      'DELETE',
    ),
  )

/** Hides the pair. It changes nothing in the library and keeps nothing apart. */
export const dismissAlignSuggestion = (id: number) =>
  sendJson<void>(`/api/library/matches/${id}/dismiss`, 'POST')

export const reopenAlignSuggestion = (id: number) =>
  sendJson<void>(`/api/library/matches/${id}/dismiss`, 'DELETE')

// --- pure helpers ------------------------------------------------------------

/** The directory holding `path`, as the panel shows paths. */
export const directoryOf = (path: string): string =>
  path.slice(0, Math.max(0, path.lastIndexOf('/')))

/**
 * The two rules a taken key offers, both matching the server's `pattern`: an
 * edition key of its own, or the holder's series, so its files join the
 * holder's edition as copies. One is `undefined` where its rule would not do
 * that: both where no pattern reaches those files alone, and the second where
 * no series would file them there.
 */
export function waysOut(
  id: number,
  blocked: Extract<AlignBlocked, { kind: 'key-taken' }>,
): { ownKey?: Partial<Rule>; sameEdition?: Partial<Rule> } {
  const { moving, holder, pattern, suggested_key, set_series } = blocked
  if (moving.root_id === null || pattern === null) return {}
  const matching: Partial<Rule> = {
    root_id: moving.root_id,
    kind: 'prefix',
    pattern,
    match_on: 'path',
  }
  return {
    ownKey: {
      ...matching,
      set_edition_key: suggested_key,
      note: `An edition of its own for ${pattern}, from align suggestion m${id}`,
    },
    sameEdition:
      set_series === null
        ? undefined
        : {
            ...matching,
            set_series,
            note: `Another copy of ${holder.series}, from align suggestion m${id}`,
          },
  }
}

/** Whether `pattern` matches one file, by its own path, and not a directory. */
export const matchesFileAlone = (pattern: string): boolean =>
  !pattern.endsWith('/')

/**
 * How many other rows of `listed` an accept cannot apply for a file in the
 * directory `row`'s refusal names, as this list answer says: a count, not a
 * promise that one rule clears them all.
 */
export function refusedBeside(
  listed: AlignSuggestion[],
  row: AlignSuggestion,
): number {
  const at = row.blocked_in
  if (row.cannot_apply === undefined || at == null) return 0
  return listed.filter(
    (other) =>
      other.id !== row.id &&
      other.cannot_apply !== undefined &&
      other.blocked_in === at,
  ).length
}

/** A refusal in the few words a collapsed row has room for. */
const CANNOT_APPLY: Record<AlignRefusal, string> = {
  'key-taken': 'edition key taken',
  'held-by-rule': 'held by a rule',
  'held-by-hand': 'held by hand',
  split: 'kept apart by a Split',
  'part-of-a-copy': 'part of a copy in several files',
}

/**
 * What a collapsed row says of an accept that would join nothing, or
 * `undefined` where it would join. A word this build does not know still says
 * the accept cannot apply.
 */
export function cannotApply({
  cannot_apply,
}: Pick<AlignSuggestion, 'cannot_apply'>): string | undefined {
  if (cannot_apply === undefined) return undefined
  const words = CANNOT_APPLY[cannot_apply]
  return words === undefined ? 'cannot apply' : `cannot apply: ${words}`
}

type Titled = Pick<AlignSide, 'series' | 'volume' | 'volume_end'>

/** The volume a file holds, as the series screens name it: `Oshinoko v03`. */
export const sideTitle = (side: Titled): string =>
  side.volume === null
    ? side.series
    : `${side.series} ${volumeTag(side.volume, side.volume_end)}`

/** The moves of files other than the pair's own two. */
export const followingMoves = (
  { a, b }: AlignSuggestion,
  { moves }: AlignPreview,
): AlignMove[] => moves.filter(({ path }) => path !== a.path && path !== b.path)

/**
 * The volume `placement` names: by its title where it is one of the pair's,
 * else by its series and volume. Only a work in no series goes by its slug.
 */
export function placedIn(
  { a, b }: AlignSuggestion,
  { series, work, volume = null, volume_end = null }: AlignPlacement,
): string {
  const side = [a, b].find(({ slug }) => slug === work)
  if (side !== undefined) return sideTitle(side)
  return series === null ? work : sideTitle({ series, volume, volume_end })
}

/**
 * What an accept would do, in a sentence that names the pair's own files. The
 * files that follow them are counted here and listed beside it, as one accept
 * can bring a directory's other volumes after it (spec §2).
 */
export function previewSentence(
  suggestion: AlignSuggestion,
  preview: AlignPreview,
): string {
  if (preview.moves_again === true) {
    return 'Accepting would make library updates keep moving these files.'
  }
  if (preview.moves.length === 0) {
    return preview.reason === null
      ? 'Accepting would change nothing.'
      : `Accepting would change nothing: ${preview.reason}.`
  }
  const { a, b } = suggestion
  const own = [a, b].flatMap((side) => {
    const move = preview.moves.find(({ path }) => path === side.path)
    if (move === undefined) return []
    const host = placedIn(suggestion, move.after)
    return [`${sideTitle(side)} the ${move.after.edition} edition of ${host}`]
  })
  const following = followingMoves(suggestion, preview).length
  if (own.length === 0) {
    return `Accepting moves ${count(following, 'file', 'files')}.`
  }
  const makes = `Accepting makes ${own.join(' and ')}`
  return following === 0
    ? `${makes}.`
    : `${makes}, and ${count(following, 'more file moves', 'more files move')}.`
}

/** What an accept does to places and notes saved in the volumes it leaves empty, if any. */
export const strandedSentence = ({
  stranded = [],
}: AlignPreview): string | undefined =>
  stranded.length === 0
    ? undefined
    : `After this, places or notes saved in ${stranded.map(sideTitle).join(' and ')} open nothing. Undo accept usually brings them back.`

/**
 * The title the shell's status names an accept by: the pair's volume that
 * moves, as the one it joins stays as it was. Files that move with it can come
 * first in the preview, so the first move that is the pair's own names it.
 */
export function acceptedTitle(
  { a, b }: AlignSuggestion,
  preview: AlignPreview,
): string {
  const own = preview.moves.find(
    ({ path }) => path === a.path || path === b.path,
  )
  return sideTitle(own?.path === b.path ? b : a)
}

/**
 * The title the shell's status names an undone accept by. An accept in effect
 * gave both sides one title. One that was not left them two, and no preview
 * says which of them the accept was to move, so both are named.
 */
export function undoneTitle({ a, b }: AlignSuggestion): string {
  const [ofA, ofB] = [sideTitle(a), sideTitle(b)]
  return ofA === ofB ? ofA : `${ofA} ⇄ ${ofB}`
}
