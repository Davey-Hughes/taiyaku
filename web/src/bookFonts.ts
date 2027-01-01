/**
 * The fonts a book is drawn in, asked for before it is drawn in pages.
 *
 * Firefox lays a paged book out again, whole, for each font file that lands
 * once its text is on the page, and for each whose wait runs out, a bar's font
 * as much as the text's (notes: "Firefox lays a paged book out again for each
 * font"). A long Japanese book takes over a hundred files. So the reader holds
 * the text back until they are in, for `FONT_WAIT_MS` at most.
 */
import {
  type Block,
  type Book,
  comparedKeys,
  type Edition,
  nextEdition,
} from './book'
import { isJapanese } from './bookSearch'
import { type BookTypeface, readingFontFamily } from './bookSettings'
import { isVertical, type WritingDirection } from './modules/bookText'

/** The longest a paged book waits for its fonts before it is drawn without them. */
export const FONT_WAIT_MS = 2000

export interface FontRequest {
  /** As `document.fonts.load` takes it: a style, a weight, a size and the families. */
  font: string
  /** The characters to be drawn in it, each once: a bundled face is cut into files by character. */
  text: string
}

/** The face a heading is drawn in, whatever the typeface: `book.css`'s `h2`, by `--font-title`. */
const TITLE_FAMILY = '"Shippori Mincho B1", serif'

/**
 * The fonts `editions` are drawn in, and `under`, set under their sentences
 * in a plain weight: one request for each font in use. `family` is the
 * typeface's (`readingFontFamily`), null for the book's own, which no bundled
 * font sets. A translation's heading is taken to stand under a heading.
 */
export function fontRequests(
  family: string | null,
  editions: readonly Edition[],
  furigana: boolean,
  under: readonly Edition[] = [],
): FontRequest[] {
  const used = new Map<string, Set<string>>()
  const add = (
    text: string,
    face: string | null,
    bold: boolean,
    italic: boolean,
  ) => {
    if (text === '' || face === null) return
    const font = `${italic ? 'italic ' : ''}${bold ? 700 : 400} 16px ${face}`
    let characters = used.get(font)
    if (!characters) {
      // Firefox takes a line's measures from the first family's space, so it
      // loads that file for a text with no space of its own too.
      characters = new Set(' ')
      used.set(font, characters)
    }
    for (const character of text) characters.add(character)
  }
  const addBlock = (
    { text, heading, line, marks = [] }: Block,
    translation: boolean,
  ) => {
    const face = heading ? TITLE_FAMILY : family
    const strong = heading && !translation
    if (line != null && !translation) add(String(line), face, strong, false)
    const styled = marks.filter(
      ({ kind }) => kind === 'italic' || kind === 'bold',
    )
    const inside = (kind: string, at: number) =>
      styled.some((m) => m.kind === kind && m.start <= at && at < m.end)
    const cuts = [
      ...new Set([0, text.length, ...styled.flatMap((m) => [m.start, m.end])]),
    ].sort((a, b) => a - b)
    for (const [i, from] of cuts.slice(0, -1).entries()) {
      add(
        text.slice(from, cuts[i + 1]),
        face,
        strong || inside('bold', from),
        inside('italic', from),
      )
    }
    if (!furigana) return
    for (const mark of marks) {
      if (mark.kind !== 'ruby') continue
      add(
        mark.reading,
        face,
        strong || inside('bold', mark.start),
        inside('italic', mark.start),
      )
    }
  }
  for (const { blocks } of editions) {
    for (const block of blocks) addBlock(block, false)
  }
  for (const { blocks } of under) {
    for (const block of blocks) addBlock(block, true)
  }
  return [...used].map(([font, characters]) => ({
    font,
    text: [...characters].join(''),
  }))
}

/** The fonts of the reader's bars and menus, for `book`'s title and its editions' names. */
export function chromeRequests(book: Book): FontRequest[] {
  const title = book.title ?? ''
  const labels = Object.values(book.editions)
    .map(({ label }) => label)
    .join('')
  const words = `LibraryOne editionCompare editionsInterlinearHide translationContentsSearchNotesLook up wordsBack·×…${title}${labels}`
  return [
    { font: '400 14px "Zen Kaku Gothic New"', text: words },
    { font: '500 14px "Zen Kaku Gothic New"', text: 'Settings?' },
    { font: '700 14px "Zen Kaku Gothic New"', text: 'Settings?' },
    { font: '600 16px "Shippori Mincho B1"', text: `A${title}` },
    { font: '700 16px "Shippori Mincho B1"', text: `A${title}` },
  ]
}

/** What decides which editions a book opens showing, and the face they are set in. */
export interface OpeningLayout {
  mode: string
  others: readonly string[]
  typeface: BookTypeface
  writingDirection: WritingDirection
  furigana: boolean
}

/** Every font `book` opens in, on its edition `key`: the text's and the bars'. */
export function openingRequests(
  book: Book,
  key: string,
  { mode, others, typeface, writingDirection, furigana }: OpeningLayout,
): FontRequest[] {
  const of = (keys: string[]) => keys.flatMap((k) => book.editions[k] ?? [])
  const editions = of(
    mode === 'compare' ? comparedKeys(book, key, others) : [key],
  )
  const next = mode === 'interlinear' ? nextEdition(book, key) : key
  const under = next === key ? [] : of([next])
  // Beside or under another edition, no text is set vertically.
  const vertical =
    editions.length === 1 &&
    under.length === 0 &&
    isVertical(
      writingDirection,
      isJapanese(editions[0]),
      editions[0].page_progression_direction,
    )
  return [
    ...chromeRequests(book),
    ...fontRequests(
      readingFontFamily(typeface, vertical),
      editions,
      furigana,
      under,
    ),
  ]
}

/**
 * Settles once every font asked for has landed or failed, or `limit`
 * milliseconds on. Never rejects: a font that fails leaves the text in the
 * next of its families.
 */
export async function fontsReady(
  requests: readonly FontRequest[],
  limit = FONT_WAIT_MS,
): Promise<void> {
  const { fonts } = document
  if (typeof fonts?.load !== 'function') return
  let timer: ReturnType<typeof setTimeout> | undefined
  await Promise.race([
    Promise.allSettled(
      requests.map(({ font, text }) => fonts.load(font, text)),
    ),
    new Promise((done) => {
      timer = setTimeout(done, limit)
    }),
  ])
  clearTimeout(timer)
}
