import {
  BOOK_LAYOUT_WORDS,
  BOOK_LAYOUTS,
  type BookLayout,
  PAGED_WORDS,
} from '../layouts'
import type { ReaderModule } from '../module'

/** Page turn transition style in paged book mode, matching iOS `BookPageTransition`. */
export const PAGE_TRANSITIONS = ['slide', 'fade', 'instant'] as const
export type PageTransition = (typeof PAGE_TRANSITIONS)[number]

/**
 * How a book is laid out: one edition, two compared, or interlinear; in pages,
 * or scrolled where that is chosen (O853); when paged, one or two pages side by
 * side, chapter breaks, and the page-turn transition; and whether interlinear
 * translations wait for a tap.
 * `paged` declares the top bar's name (`PAGED_WORDS`, O603).
 */
export interface BookLayoutPrefs {
  mode: BookLayout
  paged: boolean
  twoPages: boolean
  chapterBreaks: boolean
  hideTranslation: boolean
  pageTransition: PageTransition
}

/** In the saved slice once it has been moved to pages. Not a setting: not in BookLayoutPrefs or defaults. */
export const MOVED_TO_PAGES = 'movedToPages'

/** F, for facing pages. */
export const TWO_PAGES_KEY = 'F'
export const TWO_PAGES_INTENT = 'book-layout:two-pages'

export const bookLayoutModule: ReaderModule<BookLayoutPrefs> = {
  id: 'book-layout',
  label: 'Layout',
  defaults: {
    mode: 'scroll',
    paged: true,
    twoPages: false,
    chapterBreaks: true,
    hideTranslation: false,
    pageTransition: 'instant',
  },
  keys: [
    {
      key: TWO_PAGES_KEY,
      intent: TWO_PAGES_INTENT,
      label: 'two pages side by side, while page turning is on',
    },
  ],
  options: {
    mode: [...BOOK_LAYOUTS],
    pageTransition: [...PAGE_TRANSITIONS],
  },
  optionWords: { mode: BOOK_LAYOUT_WORDS },
  fieldLabels: {
    paged: PAGED_WORDS,
    chapterBreaks: 'Start chapters on a new page',
    pageTransition: 'Page transition',
  },
}
