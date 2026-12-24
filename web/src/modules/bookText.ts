import type { PageProgressionDirection } from '../book'
import type { ReaderModule } from '../module'

/** How a Japanese edition's writing direction is chosen. */
export type WritingDirection = 'auto' | 'horizontal' | 'vertical'

export const WRITING_DIRECTIONS: readonly WritingDirection[] = [
  'auto',
  'horizontal',
  'vertical',
]

/**
 * How a book's text is set: its size in pixels, the space between its lines
 * as a multiple of that size, the column's width in ems, the typeface, whether
 * lines are justified and hyphenated, whether a paragraph opens indented
 * rather than spaced from the last, whether a ruby's reading is drawn over
 * its base, the page's colours, how a Japanese edition's writing direction
 * is chosen (`auto` sets RTL Japanese EPUBs vertically; `vertical` and
 * `horizontal` override), and how much room is left around the column.
 */
export interface BookTextPrefs {
  textSize: number
  lineSpacing: number
  columnWidth: number
  typeface: string
  justify: boolean
  indent: boolean
  furigana: boolean
  page: string
  writingDirection: WritingDirection
  margins: string
}

export const LARGER_INTENT = 'book-text:larger'
export const SMALLER_INTENT = 'book-text:smaller'
export const USUAL_INTENT = 'book-text:usual'

/** The intents that set the text's size. */
export const TEXT_SIZE_INTENTS: ReadonlySet<string> = new Set([
  LARGER_INTENT,
  SMALLER_INTENT,
  USUAL_INTENT,
])

/** How far one press moves the text size, and the sizes it stays between, in pixels. */
const STEP = 2
export const SMALLEST = 12
export const LARGEST = 40

/**
 * The column widths the text is drawn between, in ems. At `LARGEST` a column
 * narrower than `NARROWEST` could make a page narrower than the 320 px one a
 * flow's budget (`bookFlows.ts`) was set at, and so a flow longer than a
 * browser paints. `WIDEST` guards nothing of the kind: a range needs an end.
 */
export const NARROWEST = 8
export const WIDEST = 200

export const bookTextModule: ReaderModule<BookTextPrefs> = {
  id: 'book-text',
  label: 'Text',
  keys: [
    { key: '=', intent: LARGER_INTENT, label: 'larger text' },
    { key: '+', intent: LARGER_INTENT, label: 'larger text' },
    { key: '-', intent: SMALLER_INTENT, label: 'smaller text' },
    { key: '0', intent: USUAL_INTENT, label: 'text at its usual size' },
  ],
  defaults: {
    textSize: 18,
    lineSpacing: 1.6,
    columnWidth: 34,
    typeface: 'lora',
    justify: true,
    indent: true,
    furigana: true,
    page: 'oledBlack',
    writingDirection: 'auto',
    margins: 'normal',
  },
  options: {
    typeface: [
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
    ],
    page: [
      'paper',
      'warmPaper',
      'sepia',
      'sage',
      'slate',
      'dusk',
      'midnight',
      'oledBlack',
    ],
    writingDirection: [...WRITING_DIRECTIONS],
    margins: ['narrow', 'normal', 'wide'],
  },
  fieldRanges: {
    textSize: [SMALLEST, LARGEST],
    columnWidth: [NARROWEST, WIDEST],
  },
}

/**
 * Whether an edition is set vertically under `writingDirection`: non-Japanese
 * editions stay horizontal, `vertical` sets any Japanese edition vertically,
 * `horizontal` keeps it horizontal, and `auto` (or any unrecognized value)
 * follows OPF `page-progression-direction="rtl"`.
 */
export function isVertical(
  writingDirection: string,
  japanese: boolean,
  pageProgressionDirection?: PageProgressionDirection | null,
): boolean {
  if (!japanese) return false
  if (writingDirection === 'vertical') return true
  if (writingDirection === 'horizontal') return false
  return pageProgressionDirection === 'rtl'
}

/** `prefs` with the text size `intent` asks for, or unchanged for any other intent. */
export function resized(prefs: BookTextPrefs, intent: string): BookTextPrefs {
  if (intent === LARGER_INTENT) return stepped(prefs, 1)
  if (intent === SMALLER_INTENT) return stepped(prefs, -1)
  if (intent === USUAL_INTENT) {
    return { ...prefs, textSize: bookTextModule.defaults.textSize }
  }
  return prefs
}

/** `prefs` with the text `steps` steps larger, or smaller for a negative count. */
export function stepped(prefs: BookTextPrefs, steps: number): BookTextPrefs {
  const to = prefs.textSize + steps * STEP
  return { ...prefs, textSize: Math.min(LARGEST, Math.max(SMALLEST, to)) }
}
