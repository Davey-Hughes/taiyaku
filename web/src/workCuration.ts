/**
 * The `/api/library/works/{slug}/curation` client, types, and formatting
 * helpers for `/works/:slug`.
 */
import { getJson } from './api'

/** The step of the pick that put a shown copy ahead of the next. */
export type ShownBy = 'pick' | 'height' | 'pages' | 'name'

/**
 * A pair of files matched by content: its id, which Split names, its V, and
 * whether an admin accepted it.
 */
export interface ContentMatch {
  id: number
  score: number
  accepted: boolean
}

/**
 * Provenance line for a file a content match brought: an admin's accept reads
 * apart from the scorer's (align suggestions spec §3, call 9).
 */
export function matchedLabel(pair: ContentMatch): string {
  const label = `Matched by content · ${pair.score.toFixed(2)}`
  return pair.accepted ? `${label} · accepted` : label
}

/** A chapter pair whose pages place a chapter in a volume: its id and its C. */
export interface ChapterPlacementPair {
  id: number
  c: number
}

/** A set of copies each shown as an edition of its own, as one edition names it. */
export interface CopySet {
  key: string
  sha256: string
  picked: boolean
  chapter: boolean
  path: string
  pages: number
  height: number | null
  how: 'name' | 'bytes' | 'content'
  pair: ContentMatch | null
}

/** How a chapter came to the volume work holding it (`null` in a chapter entry). */
export type ChapterPlacement =
  | { kind: 'pages'; pair_id: number; c: number }
  | { kind: 'copy_anchor'; pair_id: number; c: number }
  | { kind: 'hand'; series: string; volume: number }
  | { kind: 'name' }

/** One spare copy of a chapter in a chapter edition. */
export interface ChapterSpareCard {
  sha256: string
  path: string
  pages: number
  height: number | null
  how: 'name' | 'bytes' | 'content'
  pair: ContentMatch | null
  placed: ChapterPlacementPair | null
  picked: boolean
  can_pick: boolean
}

/** One logical chapter line of a chapter edition, in reading order. */
export interface ChapterLine {
  sha256: string
  path: string
  chapter_label: string
  pages: number
  start_page: number
  height: number | null
  picked: boolean
  shown_by: ShownBy | null
  placement: ChapterPlacement | null
  can_split: boolean
  split_pair_id: number | null
  can_undo_hand: boolean
  hand_sha256: string | null
  spares: ChapterSpareCard[]
}

/** One copy (or read-only volume-spare chapter) of a volume edition. */
export interface VolumeCopyCard {
  sha256: string
  path: string
  pages: number
  height: number | null
  shown: boolean
  shown_by?: ShownBy | null
  chapter: boolean
  how: 'name' | 'bytes' | 'content'
  pair: ContentMatch | null
  placed: ChapterPlacementPair | null
  picked: boolean
  can_pick: boolean
  chapter_label: string | null
  placement: ChapterPlacement | null
  can_split: boolean
  split_pair_id: number | null
  can_undo_hand: boolean
  hand_sha256: string | null
}

/** One edition in the `/curation` payload. */
export interface EditionCuration {
  key: string
  label: string
  is_chapter_edition: boolean
  matched: ContentMatch | null
  set: CopySet | null
  automatic: string | null
  copies?: VolumeCopyCard[]
  chapters?: ChapterLine[]
}

export interface KeptApartVolume {
  kind: 'volume'
  id: number
  split: number
  series: string
  volume: number | null
  volume_end?: number | null
  slug: string
}

export interface KeptApartChapter {
  kind: 'chapter'
  id: number
  split: number
  chapter_sha256: string
  chapter_path: string | null
  series: string
  volume: number | null
  volume_end?: number | null
  slug: string
  is_volume_side: boolean
}

export type KeptApartItem = KeptApartVolume | KeptApartChapter

/** One single-volume work across the library eligible for `Put in a volume`. */
export interface TargetVolume {
  /** Canonical `series.sort_title`, required by `PUT /api/library/chapters/{sha256}/placement`. */
  series: string
  /** Display series title for UI grouping and labels. */
  series_label: string
  volume: number
  title: string
  slug: string
  same_series: boolean
}

export interface WorkCuration {
  slug: string
  title: string
  volume: number | null
  volume_end: number | null
  chapter_entry: boolean
  between_volume: number | null
  between_side: -1 | 1 | null
  between_order: number | null
  between_extra: boolean
  between_end: number | null
  series: { id: number; title: string } | null
  editions: EditionCuration[]
  kept_apart: KeptApartItem[]
  target_volumes: TargetVolume[]
}

export const AUTOMATIC = 'automatic'

const copyPathOrder = new Intl.Collator('en', { numeric: true })

/**
 * Deterministic, selection-independent copy ordering (`path` natural order,
 * then code-unit `path`, then `sha256`) so picking a copy checks it in place
 * without shuffling the list.
 */
export function compareCopyOrder(
  a: { path: string; sha256: string },
  b: { path: string; sha256: string },
): number {
  const byPath = copyPathOrder.compare(a.path, b.path)
  if (byPath !== 0) return byPath
  if (a.path !== b.path) return a.path < b.path ? -1 : 1
  if (a.sha256 !== b.sha256) return a.sha256 < b.sha256 ? -1 : 1
  return 0
}

/** Reader destination for a work curation edition and optional 0-based page offset. */
export function readerCurationUrl(
  slug: string,
  edition: string,
  page?: number,
): string {
  const base = `/read/${encodeURIComponent(slug)}?edition=${encodeURIComponent(edition)}`
  return page === undefined ? base : `${base}&page=${page}`
}

export const fetchWorkCuration = (slug: string): Promise<WorkCuration> =>
  getJson<WorkCuration>(
    `/api/library/works/${encodeURIComponent(slug)}/curation`,
  )

/** Why the shown copy is shown: the step of the pick that put it ahead. */
export const SHOWN_WORDS: Record<ShownBy, string> = {
  pick: 'Shown: picked by hand',
  height: 'Shown: tallest pages',
  pages: 'Shown: most pages',
  name: 'Shown: first by name',
}

export function heightOf(height: number | null): string {
  return height === null ? 'height unknown' : `${height} px`
}

/** A volume number as the series screens write it: `v05`, `v05.5`, `v01–03`. */
export function volumeTag(volume: number, through?: number | null): string {
  const tag = (n: number) => {
    const text = String(n)
    const dot = text.indexOf('.')
    const whole = dot < 0 ? text : text.slice(0, dot)
    return `${whole.padStart(2, '0')}${dot < 0 ? '' : text.slice(dot)}`
  }
  return `v${tag(volume)}${through == null ? '' : `–${tag(through)}`}`
}

/** Display label for a `Put in a volume…` target option and chosen input text. */
export function targetVolumeOptionLabel(target: TargetVolume): string {
  const volume = `${volumeTag(target.volume)} — ${target.title}`
  return target.same_series ? volume : `${target.series_label} · ${volume}`
}

/**
 * Filters target volumes by whitespace-separated lowercase tokens matched
 * across series label, canonical sort key, formatted/raw volume, and title.
 */
export function filterTargetVolumes(
  targets: TargetVolume[],
  query: string,
): TargetVolume[] {
  const trimmed = query.trim()
  if (trimmed === '') return targets
  const tokens = trimmed.toLowerCase().split(/\s+/)
  return targets.filter((target) => {
    const haystack = [
      target.series_label,
      target.series,
      volumeTag(target.volume),
      String(target.volume),
      target.title,
    ]
      .join(' ')
      .toLowerCase()
    return tokens.every((token) => haystack.includes(token))
  })
}

/** Human-readable work label for the curation page header. */
export function workLabel(
  work: Pick<WorkCuration, 'chapter_entry' | 'volume' | 'volume_end' | 'title'>,
): string {
  if (work.chapter_entry) return 'Chapters'
  if (work.volume !== null) {
    return work.volume_end != null
      ? `Volumes ${work.volume}–${work.volume_end}`
      : `Volume ${work.volume}`
  }
  return work.title
}

/** Archive extensions a copy's name drops, as a directory's `v01.5` is no extension. */
const ARCHIVE = /\.(cbz|cbr|cb7|zip|rar|7z|epub|pdf)$/i

/**
 * Copy `path` named by as few of its last segments as tell it from every one
 * of `others`, without its archive's extension.
 */
export function shortName(path: string, others: string[]): string {
  const segments = path.split('/')
  for (let n = 1; n <= segments.length; n++) {
    const tail = segments.slice(-n).join('/')
    const clash = others.some(
      (other) =>
        other !== path && (other === tail || other.endsWith(`/${tail}`)),
    )
    if (!clash) return tail.replace(ARCHIVE, '')
  }
  return path
}

/**
 * Provenance label for a chapter line: `null` when unplaced in an entry so it
 * never falsely claims `"Found by its name"`. Both `pages` and `copy_anchor`
 * read `"Placed by its pages · C"`.
 */
export function placementText(
  placement: ChapterPlacement | null | undefined,
): string | null {
  if (placement == null) return null
  switch (placement.kind) {
    case 'pages':
    case 'copy_anchor':
      return `Placed by its pages · ${placement.c.toFixed(2)}`
    case 'hand':
      return 'Placed by hand'
    case 'name':
      return 'Found by its name'
  }
}

/** Provenance line for a volume copy or read-only volume-spare chapter. */
export function volumeCopyHow(
  c: Pick<VolumeCopyCard, 'how' | 'pair' | 'placed' | 'placement'>,
): string {
  if (c.how === 'bytes') return 'Same bytes as the shown copy'
  const placed = placementText(c.placement)
  if (placed !== null) return placed
  if (c.how === 'name') {
    return c.placed == null
      ? 'Found by its name'
      : `Placed by its pages · ${c.placed.c.toFixed(2)}`
  }
  return c.pair === null ? 'Came in with its set' : matchedLabel(c.pair)
}

/** Provenance line for a chapter spare. */
export function spareHow(
  s: Pick<ChapterSpareCard, 'how' | 'pair' | 'placed'>,
): string {
  if (s.how === 'bytes') return 'Same bytes as the shown copy'
  if (s.how === 'name') {
    return s.placed == null
      ? 'Found by its name'
      : `Placed by its pages · ${s.placed.c.toFixed(2)}`
  }
  return s.pair === null ? 'Came in with its set' : matchedLabel(s.pair)
}

/** Provenance line for an edition in a copy set. */
export function setHow(s: Pick<CopySet, 'how' | 'pair'>): string {
  if (s.how === 'name') return 'Found by its name'
  if (s.how === 'bytes') return 'Same bytes as the shown copy'
  return s.pair === null ? 'Came in with its set' : matchedLabel(s.pair)
}

/**
 * The currently picked copy digest for a chapter's copy set (checked on either
 * the shown member or one of its spares), used when `Automatic` unpicks it.
 */
export function chapterPickedSha(line: {
  sha256: string
  picked: boolean
  spares: readonly { sha256: string; picked: boolean }[]
}): string | undefined {
  if (line.picked) return line.sha256
  return line.spares.find((s) => s.picked)?.sha256
}

export interface KeptSplit {
  kind: 'volume' | 'chapter'
  split: number
  pairs: number[]
  slugs: string[]
  from: string[]
  chapterPath?: string | null
  chapterSha256?: string
  isVolumeSide?: boolean
}

/**
 * Groups `kept_apart` items by `(kind, split)` so numeric IDs in
 * `content_match` and `chapter_match` never collide.
 */
export function bySplit(kept: readonly KeptApartItem[]): KeptSplit[] {
  const splits: KeptSplit[] = []
  const byKey = new Map<string, KeptSplit>()
  for (const k of kept) {
    const key = `${k.kind}:${k.split}`
    let one = byKey.get(key)
    if (one === undefined) {
      one = {
        kind: k.kind,
        split: k.split,
        pairs: [],
        slugs: [],
        from: [],
        ...(k.kind === 'chapter'
          ? {
              chapterPath: k.chapter_path,
              chapterSha256: k.chapter_sha256,
              isVolumeSide: k.is_volume_side,
            }
          : {}),
      }
      byKey.set(key, one)
      splits.push(one)
    }
    one.pairs.push(k.id)
    if (!one.slugs.includes(k.slug)) {
      one.slugs.push(k.slug)
      one.from.push(
        k.volume === null
          ? k.series
          : `${k.series} ${volumeTag(k.volume, k.volume_end)}`,
      )
    }
  }
  return splits
}

/** `names` as a sentence lists them: `"a"`, `"a and b"`, `"a, b and c"`. */
export function listed(names: readonly string[]): string {
  if (names.length < 2) return names.join('')
  return `${names.slice(0, -1).join(', ')} and ${names[names.length - 1]}`
}

export type InSet = EditionCuration & { set: CopySet }

/** Each copy-edition set with 2+ editions, keeping the plain key first. */
export function setsOf(
  editions: readonly EditionCuration[],
): { key: string; editions: InSet[] }[] {
  const sets: { key: string; editions: InSet[] }[] = []
  for (const e of editions) {
    if (e.set === null) continue
    const key = e.set.key
    let one = sets.find((s) => s.key === key)
    if (one === undefined) {
      one = { key, editions: [] }
      sets.push(one)
    }
    if (e.key === key) one.editions.unshift(e as InSet)
    else one.editions.push(e as InSet)
  }
  return sets.filter((s) => s.editions.length > 1)
}

/** Content-match mark on a volume edition (direct or via a content spare). */
export function markOf(e: EditionCuration): ContentMatch | undefined {
  if (e.matched !== null) return e.matched
  return (
    e.copies?.find((c) => c.how === 'content' && c.pair !== null)?.pair ??
    undefined
  )
}

export function splitWords(
  e: EditionCuration,
  editions: readonly EditionCuration[],
  noun: string,
): { names: string; question: string } {
  const set = e.set
  const others =
    set === null
      ? []
      : editions
          .filter((o) => o.key !== e.key && o.set?.key === set.key)
          .map((o) => o.key)
  if (others.length > 0) {
    const go =
      others.length === 1 ? 'goes with it, as a copy' : 'go with it, as copies'
    return {
      names: listed([e.key, ...others]),
      question: `Split ${e.key} off this ${noun}? ${listed(others)} ${go} of the same ${noun}: their files go back to where their names put them, unless they match another book or volume.`,
    }
  }
  const files = e.copies?.length ?? 0
  if (files > 1) {
    return {
      names: e.key,
      question: `Split ${e.key} off this ${noun}? Its ${files} files go back to where their names put them, unless they match another book or volume.`,
    }
  }
  return {
    names: e.key,
    question: `Split ${e.key} off this ${noun}? Its file goes back to where its own name puts it, unless it matches another book or volume.`,
  }
}
