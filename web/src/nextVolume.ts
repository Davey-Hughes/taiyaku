import type { WorkCard } from './library'
import { volumeWords } from './readerTitle'

/**
 * Which reader is asking: the comic reader pages image editions, the book
 * reader reflows EPUB editions, and each steps only to volumes it can open.
 */
export type ReaderMediaKind = 'comic' | 'book'

export interface AdjacentVolumeHint {
  readonly slug: string
  readonly currentShortLabel: string
  readonly targetShortLabel: string
  readonly targetTitle: string
  /** Present, and true, only where the target is a comic issue. */
  readonly targetIsIssue?: true
  /**
   * The active edition's key, when the target has an edition of this
   * reader's media kind under the same key; absent otherwise, so the target
   * chooses among its own eligible editions.
   */
  readonly carriedEditionKey?: string
  /** Catalog media kinds are authoritative when the comic and EPUB share a sidecar. */
  readonly comicEditionKeys?: readonly string[]
}

export interface AdjacentVolumes {
  readonly currentShortLabel: string
  readonly previous?: AdjacentVolumeHint
  readonly next?: AdjacentVolumeHint
  /**
   * Whether no work this reader could open comes before the current one in the
   * series, or after it. A run can end with no `next` where the series goes on,
   * as with its annuals.
   */
  readonly startsSeries: boolean
  readonly endsSeries: boolean
}

/**
 * A work as the boundary pill names it: `Vol. 1`, `Vol. 1–3`, a comic issue's
 * `#236`, or its title.
 */
export function volumeShortLabel(
  work: Pick<WorkCard, 'volume' | 'volume_end' | 'title' | 'issue'>,
): string {
  if (work.volume !== null) return volumeWords(work.volume, work.volume_end)
  return work.issue?.tag ?? (work.title.trim() || 'this volume')
}

/**
 * Whether a reader goes from one of these to the other, as Continue does
 * (`next_volume.rs`): between issues of one track, but not to another cover of
 * the same issue, and between books that are in none.
 */
function runsOn(a: WorkCard, b: WorkCard): boolean {
  const track = (work: WorkCard) => work.issue?.track ?? work.issue_track
  // Titles that differ only in case are one, as the server has them.
  const cover = ({ issue }: WorkCard) =>
    issue && `${issue.number} ${issue.title.toLowerCase()}`
  return (
    track(a) === track(b) && (a.issue === undefined || cover(a) !== cover(b))
  )
}

function editionMatchesKind(
  edition: WorkCard['editions'][number],
  kind: ReaderMediaKind,
): boolean {
  return kind === 'book' ? edition.book === true : !edition.book
}

/**
 * The volumes either side of `currentSlug` that this reader's media kind can
 * open and that it [runs on]({@link runsOn}) with, in the series' own order.
 *
 * Volumes whose files are missing stay in the list: stepping into one
 * surfaces the recoverable missing-files error, where skipping it would
 * silently jump a gap in the series (spec 2026-12-15-web-next-volume §4.1).
 * The current work is kept even when it would not match, so a reader open on
 * it always finds its own position.
 */
export function resolveAdjacentVolumes(
  currentSlug: string,
  works: readonly WorkCard[],
  kind: ReaderMediaKind,
  activeEditionKey: string | undefined,
): AdjacentVolumes | undefined {
  const current = works.find((work) => work.slug === currentSlug)
  if (current === undefined) return undefined
  const readable = works.filter(
    (work) =>
      work === current ||
      work.editions.some((e) => editionMatchesKind(e, kind)),
  )
  const filtered = readable.filter(
    (work) => work === current || runsOn(current, work),
  )
  const index = filtered.indexOf(current)

  const currentShortLabel = volumeShortLabel(current)
  const hint = (
    target: WorkCard | undefined,
  ): AdjacentVolumeHint | undefined => {
    if (!target) return undefined
    const eligible = target.editions.filter((e) => editionMatchesKind(e, kind))
    const carries =
      activeEditionKey !== undefined &&
      eligible.some((e) => e.key === activeEditionKey)
    return {
      slug: target.slug,
      currentShortLabel,
      targetShortLabel: volumeShortLabel(target),
      targetTitle: target.title,
      ...(target.issue ? { targetIsIssue: true } : {}),
      ...(carries ? { carriedEditionKey: activeEditionKey } : {}),
      ...(kind === 'comic'
        ? { comicEditionKeys: eligible.map((e) => e.key) }
        : {}),
    }
  }

  return {
    currentShortLabel,
    previous: hint(filtered[index - 1]),
    next: hint(filtered[index + 1]),
    startsSeries: readable[0] === current,
    endsSeries: readable.at(-1) === current,
  }
}
