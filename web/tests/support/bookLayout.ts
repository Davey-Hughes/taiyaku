/**
 * The book reader's saved layout, for a test that opens a book in scroll or
 * in a layout of its own.
 *
 * A layout saved without the mark is moved to pages as the book opens
 * (`loadBookPrefs`), so a test that wrote `paged: false` by itself would
 * read in pages all the same.
 */
import { bookLayoutModule, MOVED_TO_PAGES } from '../../src/modules/bookLayout'

/** `layout` as the reader keeps it, in scroll unless it says otherwise. */
export function savedBookLayout(layout: object = {}): object {
  return { paged: false, ...layout, [MOVED_TO_PAGES]: true }
}

/** `savedBookLayout(layout)`, saved for the next book opened. */
export function saveBookLayout(layout: object = {}): void {
  localStorage.setItem(
    `taiyaku.prefs.${bookLayoutModule.id}`,
    JSON.stringify(savedBookLayout(layout)),
  )
}
