import {
  BOOK_LAYOUT_WORDS,
  BOOK_LAYOUTS,
  type BookLayout,
  PAGED_WORDS,
} from '../layouts'
import type { ReaderModule } from '../module'

/**
 * How a book is laid out, kept as the page reader's `layout` is: one edition,
 * two compared, or one interlinear, either scrolled or turned page by page;
 * paged, one page at a time or two side by side as an open book shows them,
 * each chapter on a new page or run on from the last; and whether an
 * interlinear translation waits for a tap, to test oneself.
 * The settings panel labels a field from its key, so `twoPages` reads as
 * "two pages", the top bar's name for its switch. `paged` would read as
 * "paged", so it declares the top bar's name, `PAGED_WORDS` (O603).
 */
export interface BookLayoutPrefs {
  mode: BookLayout
  paged: boolean
  twoPages: boolean
  chapterBreaks: boolean
  hideTranslation: boolean
}

/** f, for facing pages. */
export const TWO_PAGES_KEY = 'f'
export const TWO_PAGES_INTENT = 'book-layout:two-pages'

export const bookLayoutModule: ReaderModule<BookLayoutPrefs> = {
  id: 'book-layout',
  label: 'Layout',
  defaults: {
    mode: 'scroll',
    paged: false,
    twoPages: false,
    chapterBreaks: true,
    hideTranslation: false,
  },
  keys: [
    {
      key: TWO_PAGES_KEY,
      intent: TWO_PAGES_INTENT,
      label: 'two pages side by side, while page turning is on',
    },
  ],
  options: { mode: [...BOOK_LAYOUTS] },
  optionWords: { mode: BOOK_LAYOUT_WORDS },
  fieldLabels: {
    paged: PAGED_WORDS,
    chapterBreaks: 'Start chapters on a new page',
  },
}
