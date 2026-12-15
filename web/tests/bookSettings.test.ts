import { describe, expect, it } from 'vitest'
import type { Edition } from '../src/book'
import {
  bookMotion,
  drawnText,
  PAGES,
  shownReset,
  showsJapanese,
  TYPEFACES,
  verticalIdle,
} from '../src/bookSettings'
import {
  bookTextModule,
  LARGEST,
  SMALLEST,
  type WritingDirection,
} from '../src/modules/bookText'
import { motionModule } from '../src/modules/motion'

const text = bookTextModule.defaults

const edition = (language: string | null, words = ''): Edition => ({
  label: language ?? 'untagged',
  language,
  blocks: words
    ? [{ text: words, heading: false, sentences: [[0, words.length]] }]
    : [],
})

describe('bookMotion', () => {
  it('animates for the usual duration on a device that does not ask for less', () => {
    expect(bookMotion(false)).toEqual({
      animate: true,
      ms: motionModule.defaults.ms,
    })
  })

  it('does not animate on a device that asks for reduced motion', () => {
    expect(bookMotion(true).animate).toBe(false)
  })
})

describe('drawnText', () => {
  it('caps the size at the largest and raises it to the smallest', () => {
    expect(drawnText({ ...text, textSize: LARGEST + 20 }).textSize).toBe(
      LARGEST,
    )
    expect(drawnText({ ...text, textSize: SMALLEST - 4 }).textSize).toBe(
      SMALLEST,
    )
  })

  it('draws a page that is no longer offered as the default, and maps legacy ids', () => {
    expect(drawnText({ ...text, page: 'blue' }).page).toBe('oledBlack')
    expect(drawnText({ ...text, page: 'toString' }).page).toBe('oledBlack')
    expect(drawnText({ ...text, page: 'dark' }).page).toBe('oledBlack')
    expect(drawnText({ ...text, page: 'gray' }).page).toBe('dusk')
  })

  it('draws a typeface that is not offered as the default, and maps legacy ids', () => {
    expect(drawnText({ ...text, typeface: 'comic' }).typeface).toBe(
      bookTextModule.defaults.typeface,
    )
    expect(drawnText({ ...text, typeface: 'constructor' }).typeface).toBe(
      bookTextModule.defaults.typeface,
    )
    expect(drawnText({ ...text, typeface: 'serif' }).typeface).toBe('lora')
    expect(drawnText({ ...text, typeface: 'sans' }).typeface).toBe('inter')
    expect(drawnText({ ...text, typeface: 'newYork' }).typeface).toBe('lora')
    expect(drawnText({ ...text, typeface: 'palatino' }).typeface).toBe(
      'ebGaramond',
    )
    expect(drawnText({ ...text, typeface: 'literata' }).typeface).toBe(
      'literata',
    )
  })

  it('draws a writing direction that is not offered as the default', () => {
    expect(
      drawnText({
        ...text,
        writingDirection: 'diagonal' as unknown as WritingDirection,
      }).writingDirection,
    ).toBe(bookTextModule.defaults.writingDirection)
    expect(
      drawnText({ ...text, writingDirection: 'vertical' }).writingDirection,
    ).toBe('vertical')
  })

  it.each(['textSize', 'lineSpacing', 'columnWidth'] as const)(
    'draws a %s stored as no number as the default',
    (field) => {
      for (const stored of [
        '1.5',
        null,
        Number.NaN,
        Number.POSITIVE_INFINITY,
      ]) {
        const drawn = drawnText({
          ...text,
          [field]: stored as unknown as number,
        })
        expect(drawn[field]).toBe(bookTextModule.defaults[field])
      }
    },
  )

  it('draws margins that are not offered as normal', () => {
    expect(drawnText({ ...text, margins: 'huge' }).margins).toBe('normal')
  })

  it.each(PAGES)('keeps the page %s', (page) => {
    expect(drawnText({ ...text, page }).page).toBe(page)
  })

  it.each(TYPEFACES)('keeps the typeface %s', (typeface) => {
    expect(drawnText({ ...text, typeface }).typeface).toBe(typeface)
  })

  it.each(['narrow', 'wide'])('keeps the margins %s', (margins) => {
    expect(drawnText({ ...text, margins }).margins).toBe(margins)
  })

  it('has the new defaults and iOS-parity options stored', () => {
    expect(text.margins).toBe('normal')
    expect(bookTextModule.options?.page).toEqual([...PAGES])
    expect(bookTextModule.options?.typeface).toEqual([...TYPEFACES])
  })
})

describe('showsJapanese', () => {
  it.each(['ja', 'ja-JP', 'ja_JP', 'JA', 'jpn'])(
    'is true when an edition is tagged %s',
    (language) => {
      expect(showsJapanese([edition('en'), edition(language)])).toBe(true)
    },
  )

  it.each([null, 'und'])(
    'is true for %s editions whose text is Japanese',
    (language) => {
      expect(
        showsJapanese([edition(language, '吾輩は猫である。名前はまだ無い。')]),
      ).toBe(true)
    },
  )

  it('is false for non-Japanese tags and non-Japanese untagged text', () => {
    expect(showsJapanese([edition('en', 'Hello world.')])).toBe(false)
    expect(showsJapanese([edition('jav')])).toBe(false)
    expect(showsJapanese([edition('zh', '天地玄黃宇宙洪荒')])).toBe(false)
    expect(showsJapanese([edition(null, 'Hello world.')])).toBe(false)
    expect(showsJapanese([edition('und', '天地玄黃宇宙洪荒')])).toBe(false)
  })
})

describe('verticalIdle', () => {
  it('names comparing, then interlinear, as the reason', () => {
    expect(verticalIdle(true, false)).toBe('not while editions are compared')
    expect(verticalIdle(false, true)).toBe('not in interlinear view')
  })

  it('has no reason otherwise', () => {
    expect(verticalIdle(false, false)).toBeUndefined()
  })
})

describe('shownReset', () => {
  it('resets what the Aa panel shows and keeps the edition view', () => {
    const other = { x: 1 }
    const reset = shownReset({
      'book-layout': {
        mode: 'compare',
        hideTranslation: true,
        paged: true,
        twoPages: true,
        chapterBreaks: false,
        pageTransition: 'fade',
      },
      'book-text': { textSize: 30, page: 'sepia' },
      other,
    })
    expect(reset['book-layout']).toEqual({
      mode: 'compare',
      hideTranslation: true,
      paged: false,
      twoPages: false,
      chapterBreaks: true,
      pageTransition: 'instant',
    })
    expect(reset['book-text']).toEqual(bookTextModule.defaults)
    expect(reset.other).toBe(other)
  })
})
