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
  readonly inSeries: boolean
}

/** A volume as the boundary pill names it: `Vol. 1`, `Vol. 1–3`, or its title. */
export function volumeShortLabel(
  work: Pick<WorkCard, 'volume' | 'volume_end' | 'title'>,
): string {
  if (work.volume !== null) return volumeWords(work.volume, work.volume_end)
  return work.title.trim() || 'this volume'
}

function editionMatchesKind(
  edition: WorkCard['editions'][number],
  kind: ReaderMediaKind,
): boolean {
  return kind === 'book' ? edition.book === true : !edition.book
}

/**
 * The volumes either side of `currentSlug` that this reader's media kind can
 * open, in the series' own order.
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
  const filtered = works.filter(
    (work) =>
      work.slug === currentSlug ||
      work.editions.some((e) => editionMatchesKind(e, kind)),
  )
  const index = filtered.findIndex((work) => work.slug === currentSlug)
  if (index === -1) return undefined

  const currentShortLabel = volumeShortLabel(filtered[index])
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
    inSeries: true,
  }
}
