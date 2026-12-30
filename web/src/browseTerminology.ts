import type { WorkPlace } from './library'
import { volumeWords } from './readerTitle'

/** Shared browse sidebar heading across Taiyaku Web and iOS. */
export const SIDEBAR_HEADING = 'Libraries'

/** "42 volumes", "1 volume": a series' `works`, as its tile says it. */
export function volumeCount(works: number): string {
  return works === 1 ? '1 volume' : `${works} volumes`
}

/** "Book", or "2 editions": the editions of a book this caller sees. */
export function editionCount(count: number): string {
  return count > 1 ? `${count} editions` : 'Book'
}

/**
 * How far into a part-read work this caller is, in the words both clients
 * share (O132): a book's percent, a comic's page, or "Up next" for a work
 * with no place of its own that follows a finished one. `null` says nothing.
 */
export function placeWords(
  place: WorkPlace | undefined,
  book: boolean,
  upNext: boolean,
): string | null {
  if (place) return book ? `${place.percent}%` : `page ${place.page}`
  return upNext ? 'Up next' : null
}

/** A Continue card's caption: the volume words, then the place words. */
export function continueCaption(
  volume: number | null,
  end: number | null,
  words: string | null,
): string {
  return caption(volume === null ? null : volumeWords(volume, end), words)
}

/** The same for a comic issue, whose tag (`#236`) stands for the volume. */
export function issueCaption(tag: string | null, words: string | null): string {
  return caption(tag, words)
}

function caption(which: string | null, words: string | null): string {
  return [which, words].filter((part) => part !== null).join(' · ')
}

/** A series tile's caption: its volume count, then "N read" when shown. */
export function seriesCaption(
  works: number,
  finished: number,
  showRead: boolean,
): string {
  return showRead && finished > 0
    ? `${volumeCount(works)} · ${finished} read`
    : volumeCount(works)
}
