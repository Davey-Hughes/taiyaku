/**
 * Test material for a paged book cut into flows (`bookFlows.ts`): a book as
 * the server sends one read from an EPUB of several files, each edition's
 * `document_starts` naming where each file starts and each figure the file
 * it was read from. A cover in a file of its own; then five chapters, a
 * file each, each a heading and paragraphs of differing lengths, so that
 * read as one flow a chapter's heading falls anywhere on a page. Chapter
 * one's file ends with a figure sized a page tall; chapter four holds a
 * figure sent with no size; chapter three's second paragraph runs on over
 * more than a page in every layout. And `long`, a book of one file long
 * enough to pass the length a flow is kept under.
 */
import type { Block, Book, Edition, Figure } from '../../src/book'

const WORDS =
  'It was a bright cold day in April, and the clocks were striking thirteen. '

const PHRASE =
  'Il faisait beau et froid en avril, et les horloges sonnaient treize heures. '

const SAID =
  '吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。'

/** Each chapter's paragraphs, as how many times each repeats its words. */
const LENGTHS = [
  [5, 9, 3, 7, 4],
  [8, 2, 3, 4],
  [4, 40, 5, 3],
  [3, 6, 2, 4],
  [7, 4, 9],
]

/** Chapter four's figure sent with no size: set before this paragraph of it. */
const UNSIZED_BEFORE = 2

/** The images: the cover, chapter one's closing figure, chapter four's. */
export const COVER = 0
export const CLOSING = 1
export const UNSIZED = 2

/** Chapter one's closing figure's size: tall, so a page's height caps it and it takes a page. */
export const CLOSING_SIZE = { width: 300, height: 1500 }

const block = (text: string, heading = false): Block => ({
  text,
  heading,
  sentences: [[0, text.length]],
})

/**
 * One edition of the book, in `language`: English, its French
 * counterpart block for block, or Japanese. Only the edition read
 * (`figures`) has figures.
 */
function edition(
  language: 'en' | 'fr' | 'ja',
  figures: boolean,
  documents: boolean,
): Edition {
  const blocks: Block[] = []
  /** Each chapter's file's first block. */
  const opens: number[] = []
  const words = language === 'fr' ? PHRASE : language === 'ja' ? SAID : WORDS
  LENGTHS.forEach((lengths, c) => {
    opens.push(blocks.length)
    const name =
      language === 'ja'
        ? `第${c + 1}章`
        : `${language === 'fr' ? 'Chapitre' : 'Chapter'} ${c + 1}`
    blocks.push(block(name, true))
    for (const n of lengths) {
      blocks.push(block(`${blocks.length}. ${words.repeat(n)}`.trim()))
    }
  })
  const drawn: Figure[] = [
    { before: 0, image: COVER, alt: 'The cover', page: true, document: 0 },
    {
      before: opens[1],
      image: CLOSING,
      alt: 'Chapter one’s closing figure',
      ...CLOSING_SIZE,
      document: 1,
    },
    {
      before: opens[3] + 1 + UNSIZED_BEFORE,
      image: UNSIZED,
      alt: 'A figure sent with no size',
      document: 4,
    },
  ]
  return {
    label: language,
    language,
    blocks,
    ...(figures && {
      figures: documents
        ? drawn
        : drawn.map(({ document: _, ...figure }) => figure),
    }),
    // The cover's file, then each chapter's, both opening at block 0.
    ...(documents && { document_starts: [0, ...opens] }),
  }
}

/**
 * The book, in English unless `language` is `ja`; with `compared` an
 * English and a French edition aligned block by block and sentence by
 * sentence, read in English; and without `documents`, as an older server
 * sends it, with no `document_starts` and no figure's `document`.
 */
export function chapters({
  language = 'en',
  compared = false,
  documents = true,
}: {
  language?: 'en' | 'ja'
  compared?: boolean
  documents?: boolean
} = {}): Book {
  const read = edition(language, true, documents)
  if (!compared) {
    return {
      title: 'Chapters',
      hub: language,
      editions: { [language]: read },
      alignments: [],
    }
  }
  const other = edition('fr', false, documents)
  const links = read.blocks.map((_, i): [number, number, number, number] => [
    i,
    i + 1,
    i,
    i + 1,
  ])
  return {
    title: 'Chapters',
    hub: language,
    editions: { [language]: read, fr: other },
    alignments: [{ to: 'fr', links, sentences: links, pins: [] }],
  }
}

/**
 * A book read from one file, so that only a flow's budget cuts it: at least
 * `length` characters of paragraphs in `language`, English or Japanese,
 * with no headings or figures; with `paired`, a French edition aligned
 * with it block by block and sentence by sentence, to read interlinear or
 * compared. A paragraph runs on over pages, or with `short` is a few
 * words, so that compared a row of it and its counterpart is shorter than a
 * page at the largest text on the narrowest phone: Firefox breaks no row
 * across pages, so a longer one there runs on below its page unseen.
 */
export function long({
  language = 'en',
  length,
  paired = false,
  short = false,
}: {
  language?: 'en' | 'ja'
  length: number
  paired?: boolean
  short?: boolean
}): Book {
  const words =
    language === 'ja'
      ? SAID.repeat(short ? 1 : 10)
      : short
        ? 'It was cold.'
        : WORDS.repeat(8)
  const count = Math.ceil(length / words.length)
  const paragraphs = (repeated: string) =>
    Array.from({ length: count }, (_, i) => block(`${i}. ${repeated}`.trim()))
  const read: Edition = {
    label: language,
    language,
    blocks: paragraphs(words),
    document_starts: [0],
  }
  const editions: Record<string, Edition> = { [language]: read }
  const alignments: Book['alignments'] = []
  if (paired) {
    editions.fr = {
      label: 'fr',
      language: 'fr',
      blocks: paragraphs(short ? 'Il faisait froid.' : PHRASE.repeat(8)),
      document_starts: [0],
    }
    const links = read.blocks.map((_, i): [number, number, number, number] => [
      i,
      i + 1,
      i,
      i + 1,
    ])
    alignments.push({ to: 'fr', links, sentences: links, pins: [] })
  }
  return { title: 'Long', hub: language, editions, alignments }
}

/** The blocks of the edition read that are headings, one a chapter, in order. */
export function headingsOf(book: Book): number[] {
  return book.editions[book.hub].blocks.flatMap((b, i) =>
    b.heading ? [i] : [],
  )
}
