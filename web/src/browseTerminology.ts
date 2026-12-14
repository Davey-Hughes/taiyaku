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
