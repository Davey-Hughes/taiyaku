import type { Edition } from './book'
import { isJapanese } from './bookSearch'
import {
  bookLayoutModule,
  MOVED_TO_PAGES,
  PAGE_TRANSITIONS,
  type PageTransition,
} from './modules/bookLayout'
import {
  type BookTextPrefs,
  bookTextModule,
  LARGEST,
  NARROWEST,
  SMALLEST,
  WIDEST,
  WRITING_DIRECTIONS,
  type WritingDirection,
} from './modules/bookText'
import { type MotionPrefs, motionModule } from './modules/motion'
import { loadPrefs } from './prefs'

export const TYPEFACES = [
  'publisher',
  'literata',
  'ebGaramond',
  'libreBaskerville',
  'lora',
  'sourceSerif4',
  'inter',
  'dmSans',
  'atkinsonHyperlegible',
  'shipporiMincho',
  'zenKakuGothic',
  'jetbrainsMono',
] as const
export type BookTypeface = (typeof TYPEFACES)[number]

export const PAGES = [
  'paper',
  'warmPaper',
  'sepia',
  'sage',
  'slate',
  'dusk',
  'midnight',
  'oledBlack',
] as const
export type BookPage = (typeof PAGES)[number]

export const MARGINS = ['narrow', 'normal', 'wide'] as const
export type Margins = (typeof MARGINS)[number]

const LEGACY_PAGES: Record<string, BookPage> = {
  dark: 'oledBlack',
  gray: 'dusk',
}

const LEGACY_TYPEFACES: Record<string, BookTypeface> = {
  serif: 'lora',
  sans: 'inter',
  iowanOldStyle: 'literata',
  palatino: 'ebGaramond',
  baskerville: 'libreBaskerville',
  charter: 'sourceSerif4',
  georgia: 'lora',
  newYork: 'lora',
  sanFrancisco: 'inter',
  avenirNext: 'dmSans',
  verdana: 'atkinsonHyperlegible',
  hiraginoMincho: 'shipporiMincho',
  hiraginoSans: 'zenKakuGothic',
  sfMono: 'jetbrainsMono',
}

/**
 * The book reader's motion: the page reader's usual fade, or none where the
 * device asks for less. The book reader has no setting of its own for it, so
 * the device's is the only say.
 */
export function bookMotion(reduced: boolean): MotionPrefs {
  return { animate: !reduced, ms: motionModule.defaults.ms }
}

/**
 * The text's settings as they are drawn: a size in `[SMALLEST, LARGEST]` and a
 * column width in `[NARROWEST, WIDEST]`, whatever is stored: a flow's budget
 * (`bookFlows.ts`) was set at `LARGEST`, on a page `NARROWEST` keeps the text
 * from going under. Legacy theme and typeface ids map to their canonical web
 * ids, and a value no longer offered, or a size, spacing or width that is no
 * number, falls back to the default, so an old or hand-edited value never
 * leaves the text unstyled or throws where the panel writes it out.
 */
export function drawnText(prefs: BookTextPrefs): BookTextPrefs & {
  typeface: BookTypeface
  page: BookPage
  margins: Margins
} {
  const {
    typeface,
    page,
    writingDirection,
    margins,
    textSize,
    lineSpacing,
    columnWidth,
  } = bookTextModule.defaults
  const mappedTypeface = Object.hasOwn(LEGACY_TYPEFACES, prefs.typeface)
    ? LEGACY_TYPEFACES[prefs.typeface]
    : prefs.typeface
  const mappedPage = Object.hasOwn(LEGACY_PAGES, prefs.page)
    ? LEGACY_PAGES[prefs.page]
    : prefs.page
  return {
    ...prefs,
    textSize: Math.min(
      LARGEST,
      Math.max(SMALLEST, numberOr(prefs.textSize, textSize)),
    ),
    lineSpacing: numberOr(prefs.lineSpacing, lineSpacing),
    columnWidth: Math.min(
      WIDEST,
      Math.max(NARROWEST, numberOr(prefs.columnWidth, columnWidth)),
    ),
    typeface: isTypeface(mappedTypeface)
      ? mappedTypeface
      : isTypeface(typeface)
        ? typeface
        : 'lora',
    page: isPage(mappedPage) ? mappedPage : isPage(page) ? page : 'oledBlack',
    writingDirection: isWritingDirection(prefs.writingDirection)
      ? prefs.writingDirection
      : writingDirection,
    margins: [prefs.margins, margins].find(isMargins) ?? 'normal',
  }
}

const numberOr = (value: unknown, fallback: number): number =>
  typeof value === 'number' && Number.isFinite(value) ? value : fallback

const isMargins = (value: string): value is Margins =>
  (MARGINS as readonly string[]).includes(value)

const isPage = (value: string): value is BookPage =>
  (PAGES as readonly string[]).includes(value)

const isTypeface = (value: string): value is BookTypeface =>
  (TYPEFACES as readonly string[]).includes(value)

const isWritingDirection = (value: unknown): value is WritingDirection =>
  typeof value === 'string' &&
  (WRITING_DIRECTIONS as readonly string[]).includes(value)

/** The range of the line spacing slider, as a multiple of the text size, and its step. */
export const LINE_SPACING = [1.2, 2.2] as const
export const LINE_SPACING_STEP = 0.1

export const MARGIN_WORDS: Record<Margins, string> = {
  narrow: 'Narrow',
  normal: 'Normal',
  wide: 'Wide',
}

export const PAGE_WORDS: Record<BookPage, string> = {
  paper: 'Paper',
  warmPaper: 'Warm',
  sepia: 'Sepia',
  sage: 'Sage',
  slate: 'Slate',
  dusk: 'Dusk',
  midnight: 'Midnight',
  oledBlack: 'Black',
}

export const TYPEFACE_WORDS: Record<BookTypeface, string> = {
  publisher: 'Publisher Default',
  literata: 'Literata',
  ebGaramond: 'EB Garamond',
  libreBaskerville: 'Libre Baskerville',
  lora: 'Lora',
  sourceSerif4: 'Source Serif 4',
  inter: 'Inter',
  dmSans: 'DM Sans',
  atkinsonHyperlegible: 'Atkinson Hyperlegible',
  shipporiMincho: 'Shippori Mincho',
  zenKakuGothic: 'Zen Kaku Gothic',
  jetbrainsMono: 'JetBrains Mono',
}

export const TYPEFACE_CATEGORIES: Record<BookTypeface, string> = {
  publisher: 'Book CSS',
  literata: 'Serif',
  ebGaramond: 'Serif',
  libreBaskerville: 'Serif',
  lora: 'Serif',
  sourceSerif4: 'Serif',
  inter: 'Sans-Serif',
  dmSans: 'Sans-Serif',
  atkinsonHyperlegible: 'Sans-Serif',
  shipporiMincho: 'Japanese Serif',
  zenKakuGothic: 'Japanese Sans',
  jetbrainsMono: 'Monospace',
}

export const TYPEFACE_CSS: Record<BookTypeface, string | null> = {
  publisher: null,
  literata: '"Literata", Georgia, serif',
  ebGaramond: '"EB Garamond", Georgia, serif',
  libreBaskerville: '"Libre Baskerville", Georgia, serif',
  lora: '"Lora", Georgia, serif',
  sourceSerif4: '"Source Serif 4", Georgia, serif',
  inter: '"Inter", system-ui, sans-serif',
  dmSans: '"DM Sans", system-ui, sans-serif',
  atkinsonHyperlegible: '"Atkinson Hyperlegible", system-ui, sans-serif',
  shipporiMincho: '"Shippori Mincho B1", serif',
  zenKakuGothic: '"Zen Kaku Gothic New", sans-serif',
  jetbrainsMono: '"JetBrains Mono", ui-monospace, monospace',
}

// A bundled Japanese face supplies vertical glyph metrics before the system
// fallbacks, while the selected face still draws the characters it covers.
const VERTICAL_TYPEFACE_CSS: Record<BookTypeface, string | null> = {
  publisher: '"Shippori Mincho B1", ui-serif, Georgia, serif',
  literata: '"Literata", "Shippori Mincho B1", Georgia, serif',
  ebGaramond: '"EB Garamond", "Shippori Mincho B1", Georgia, serif',
  libreBaskerville: '"Libre Baskerville", "Shippori Mincho B1", Georgia, serif',
  lora: '"Lora", "Shippori Mincho B1", Georgia, serif',
  sourceSerif4: '"Source Serif 4", "Shippori Mincho B1", Georgia, serif',
  inter: '"Inter", "Zen Kaku Gothic New", system-ui, sans-serif',
  dmSans: '"DM Sans", "Zen Kaku Gothic New", system-ui, sans-serif',
  atkinsonHyperlegible:
    '"Atkinson Hyperlegible", "Zen Kaku Gothic New", system-ui, sans-serif',
  shipporiMincho: TYPEFACE_CSS.shipporiMincho,
  zenKakuGothic: TYPEFACE_CSS.zenKakuGothic,
  jetbrainsMono:
    '"JetBrains Mono", "Zen Kaku Gothic New", ui-monospace, monospace',
}

export function readingFontFamily(
  typeface: BookTypeface,
  vertical: boolean,
): string | null {
  return (vertical ? VERTICAL_TYPEFACE_CSS : TYPEFACE_CSS)[typeface]
}

export const TYPEFACE_GROUPS: ReadonlyArray<{
  label: string
  options: readonly BookTypeface[]
}> = [
  { label: 'Default', options: ['publisher'] },
  {
    label: 'Serif',
    options: [
      'literata',
      'ebGaramond',
      'libreBaskerville',
      'lora',
      'sourceSerif4',
    ],
  },
  {
    label: 'Sans-Serif',
    options: ['inter', 'dmSans', 'atkinsonHyperlegible'],
  },
  {
    label: 'Japanese & Monospace',
    options: ['shipporiMincho', 'zenKakuGothic', 'jetbrainsMono'],
  },
]

export const WRITING_WORDS: Record<WritingDirection, string> = {
  auto: 'Auto',
  horizontal: 'Horizontal',
  vertical: 'Vertical',
}

export const PAGE_TRANSITION_WORDS: Record<PageTransition, string> = {
  slide: 'Slide',
  fade: 'Fade',
  instant: 'Instant',
}

/** Normalizes a stored page transition value to a known `PageTransition`. */
export function drawnPageTransition(value: unknown): PageTransition {
  return typeof value === 'string' &&
    (PAGE_TRANSITIONS as readonly string[]).includes(value)
    ? (value as PageTransition)
    : bookLayoutModule.defaults.pageTransition
}

/**
 * Whether any shown edition is Japanese (`isJapanese`), and so can be set
 * vertically or given furigana.
 */
export function showsJapanese(editions: readonly Edition[]): boolean {
  return editions.some(isJapanese)
}

/** Why Vertical text does nothing for the layout in use, if it does nothing. */
export function verticalIdle(
  comparing: boolean,
  interlinear: boolean,
): string | undefined {
  if (comparing) return 'not while editions are compared'
  if (interlinear) return 'not in interlinear view'
  return undefined
}

/**
 * `loadPrefs` for the book reader, which moves a saved layout to pages once,
 * whatever it says (O853): the reader saves every slice as soon as a book is
 * open, so a saved scroll does not show that anybody chose it.
 *
 * The mark is in the slice and not under a key of its own, so that the two are
 * written together: a tab that loaded its slice without the mark saves over
 * both, and the next open moves the slice again rather than take that tab's
 * scroll for a choice. This only reads; the reader's own save writes the mark.
 */
export function loadBookPrefs(id: string, defaults: object): object {
  const slice: Record<string, unknown> = { ...loadPrefs(id, defaults) }
  if (id !== bookLayoutModule.id || slice[MOVED_TO_PAGES] === true) return slice
  return { ...slice, paged: true, [MOVED_TO_PAGES]: true }
}

/** Layout fields the Settings panel shows; `mode` and `hideTranslation` are the edition view's. */
const SHOWN_LAYOUT = [
  'paged',
  'twoPages',
  'chapterBreaks',
  'pageTransition',
] as const

/**
 * `prefs` with every setting the Settings panel shows at its default. The
 * edition view (`mode`, `hideTranslation`) is chosen from the top bar, so a
 * reset from the panel must not switch the reader's editions out from under
 * them.
 */
export function shownReset(
  prefs: Record<string, object>,
): Record<string, object> {
  const layout = Object.fromEntries(
    SHOWN_LAYOUT.map((key) => [key, bookLayoutModule.defaults[key]]),
  )
  return {
    ...prefs,
    [bookTextModule.id]: { ...bookTextModule.defaults },
    [bookLayoutModule.id]: { ...prefs[bookLayoutModule.id], ...layout },
  }
}
