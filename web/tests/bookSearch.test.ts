import { describe, expect, it, vi } from 'vitest'
import type { Block, Book, Edition } from '../src/book'
import {
  context,
  fold,
  isJapanese,
  ready,
  searchBook,
  stepFrom,
} from '../src/bookSearch'

const block = (text: string): Block => ({ text, heading: false, sentences: [] })
const edition = (texts: string[], language: string | null = 'en'): Edition => ({
  label: 'E',
  language,
  blocks: texts.map(block),
})
const bookOf = (editions: Record<string, Edition>): Book => ({
  title: 'T',
  hub: Object.keys(editions)[0],
  editions,
  alignments: [],
})

describe('fold', () => {
  it('composes a half-width kana with its voicing mark', () => {
    expect(fold('ｶﾞ').text).toBe('ガ')
    expect(fold('ｶﾞ').to).toEqual([0, 2])
  })
  it('keeps each folded character mapped to its original offset', () => {
    const f = fold('㈱')
    expect(f.text).toBe('(株)')
    expect(f.to).toEqual([0, 0, 0, 1])
  })
  it('lowers ASCII and leaves a base before a combining mark to compose', () => {
    expect(fold('AbC').text).toBe('abc')
    expect(fold('e\u0301x')).toEqual({ text: 'éx', to: [0, 2, 3] })
  })
  it('composes a kana with a spacing voicing mark after it, as with a combining one', () => {
    expect(fold('か゛')).toEqual({ text: 'が', to: [0, 2] })
    expect(fold('カ゛')).toEqual({ text: 'ガ', to: [0, 2] })
    expect(fold('は゜')).toEqual({ text: 'ぱ', to: [0, 2] })
  })
  it('joins a spacing voicing mark to a kana with no voiced form, as a combining one joins', () => {
    expect(fold('あ゛')).toEqual({ text: 'あ\u{3099}', to: [0, 0, 2] })
  })
  it('joins a spacing voicing mark to a character that is not kana, as a combining one joins', () => {
    expect(fold('a゛')).toEqual({ text: 'a\u{3099}', to: [0, 0, 2] })
    expect(fold('字゜')).toEqual({ text: '字\u{309A}', to: [0, 0, 2] })
  })
  it('composes Hangul written in jamo into the syllable', () => {
    expect(fold('\u1112\u1161')).toEqual({ text: '하', to: [0, 2] })
    expect(fold('\u1112\u1161\u11AB')).toEqual({ text: '한', to: [0, 3] })
    expect(fold('\uD558\u11AB')).toEqual({ text: '한', to: [0, 2] })
  })
  it('keeps an old vowel jamo with the consonant before it', () => {
    expect(fold('\u1100\uD7B0')).toEqual({
      text: '\u1100\uD7B0',
      to: [0, 0, 2],
    })
  })
  it('keeps an old final jamo with the syllable before it', () => {
    expect(fold('\uAC00\uD7CB')).toEqual({
      text: '\uAC00\uD7CB',
      to: [0, 0, 2],
    })
  })
  it('starts a run at a leading consonant jamo, so one syllable’s light never takes the next one’s consonant', () => {
    expect(fold('\uAC00\u1102')).toEqual({
      text: '\uAC00\u1102',
      to: [0, 1, 2],
    })
  })
  it('keeps compatibility jamo apart, as they are drawn', () => {
    expect(fold('\u314E\u314F')).toEqual({
      text: '\u1112\u1161',
      to: [0, 1, 2],
    })
  })
})

// Processor time this thread spent, not time on the clock: on a loaded
// machine the scheduler takes the processor away mid-search, and a clock
// goes on counting while the search waits for it. The bounds below are on
// the work a search does, which waiting adds nothing to.
const onCpu = <T>(run: () => T): [T, number] => {
  const since = process.threadCpuUsage()
  const answer = run()
  const { user, system } = process.threadCpuUsage(since)
  return [answer, (user + system) / 1000]
}

describe('searchBook', () => {
  const find = (text: string, query: string) =>
    searchBook(bookOf({ en: edition([text]) }), query, ['en'])

  it('finds a full-width query in half-width text and back', () => {
    expect(find('ガイド', 'ｶﾞ')).toEqual([
      { edition: 'en', block: 0, start: 0, end: 1 },
    ])
    expect(find('ｶﾞｲﾄﾞ', 'ガ')).toEqual([
      { edition: 'en', block: 0, start: 0, end: 2 },
    ])
  })
  it('finds a kana typed with a spacing voicing mark in text with the voiced kana, and back', () => {
    expect(find('がき', 'か゛')).toEqual([
      { edition: 'en', block: 0, start: 0, end: 1 },
    ])
    expect(find('か゛き', 'が')).toEqual([
      { edition: 'en', block: 0, start: 0, end: 2 },
    ])
    expect(find('ぱち', 'は゜')).toEqual([
      { edition: 'en', block: 0, start: 0, end: 1 },
    ])
    expect(find('は゜ち', 'ぱ')).toEqual([
      { edition: 'en', block: 0, start: 0, end: 2 },
    ])
  })
  it('lights a kana with no voiced form whole with the spacing voicing mark after it', () => {
    expect(find('あ゛', 'あ')).toEqual([
      { edition: 'en', block: 0, start: 0, end: 2 },
    ])
  })
  it('finds Hangul typed as jamo in precomposed text, and back', () => {
    expect(find('한국', '\u1112\u1161\u11AB')).toEqual([
      { edition: 'en', block: 0, start: 0, end: 1 },
    ])
    expect(find('\u1112\u1161\u11AB\uAD6D', '한')).toEqual([
      { edition: 'en', block: 0, start: 0, end: 3 },
    ])
  })
  it('finds a syllable spelled in jamo only whole, as in precomposed text', () => {
    expect(find('\u1112\u1161\u11AB', '\u1112\u1161')).toEqual([])
    expect(find('한', '하')).toEqual([])
  })
  it('ignores case', () => {
    expect(find('Harry', 'harry')).toHaveLength(1)
  })
  it('folds case where lower case alone would not: ß and SS, ς and Σ, İ and I', () => {
    const at = (start: number, end: number) => [
      { edition: 'en', block: 0, start, end },
    ]
    expect(find('Straße', 'strasse')).toEqual(at(0, 6))
    expect(find('STRASSE', 'straße')).toEqual(at(0, 7))
    expect(find('STRAẞE', 'strasse')).toEqual(at(0, 6))
    expect(find('Straße', 'as')).toEqual(at(3, 5))
    expect(find('ΟΔΟΣ', 'οδος')).toEqual(at(0, 4))
    expect(find('οδος', 'ΟΔΟΣ')).toEqual(at(0, 4))
    expect(find('İstanbul', 'istanbul')).toEqual(at(0, 8))
    expect(find('İSTANBUL', 'istanbul')).toEqual(at(0, 8))
    expect(find('ISTANBUL', 'İstanbul')).toEqual(at(0, 8))
    expect(find('I\u{307}stanbul', 'istanbul')).toEqual(at(0, 9))
  })
  it('takes dotless ı as i, so a Turkish capital I finds it and dotted and dotless are one letter', () => {
    const at = (start: number, end: number) => [
      { edition: 'en', block: 0, start, end },
    ]
    expect(find('kırmızı', 'KIRMIZI')).toEqual(at(0, 7))
    expect(find('KIRMIZI', 'kırmızı')).toEqual(at(0, 7))
    expect(find('kirmizi', 'kırmızı')).toEqual(at(0, 7))
  })
  it('looks past a variation selector between two characters, lighting it with the one before', () => {
    const at = (start: number, end: number) => [
      { edition: 'en', block: 0, start, end },
    ]
    expect(find('葛\u{E0100}城', '葛城')).toEqual(at(0, 4))
    expect(find('葛\u{FE00}城', '葛城')).toEqual(at(0, 3))
    expect(find('葛\u{E0100}城', '城')).toEqual(at(3, 4))
    expect(find('葛城', '葛\u{E0100}城')).toEqual(at(0, 2))
  })
  it('finds overlapping occurrences', () => {
    expect(find('aaa', 'aa').map((m) => m.start)).toEqual([0, 1])
  })
  it('never spans two blocks', () => {
    const b = bookOf({ en: edition(['ab', 'cd']) })
    expect(searchBook(b, 'bc', ['en'])).toEqual([])
  })
  it('covers a whole original character when only part of its fold matches', () => {
    expect(find('a㈱b', '(')).toEqual([
      { edition: 'en', block: 0, start: 1, end: 2 },
    ])
  })
  it('orders by edition, then block, then start', () => {
    const b = bookOf({ en: edition(['x', 'xx']), ko: edition(['x']) })
    expect(
      searchBook(b, 'x', ['ko', 'en']).map((m) => [
        m.edition,
        m.block,
        m.start,
      ]),
    ).toEqual([
      ['ko', 0, 0],
      ['en', 0, 0],
      ['en', 1, 0],
      ['en', 1, 1],
    ])
  })
  it('counts an astral character as the two code units it is in the text', () => {
    expect(find('𝟏a', 'a')).toEqual([
      { edition: 'en', block: 0, start: 2, end: 3 },
    ])
    expect(find('𝟏', '1')).toEqual([
      { edition: 'en', block: 0, start: 0, end: 2 },
    ])
  })
  it('lists a match once where folded characters share an original one', () => {
    expect(find('……', '..').map((m) => [m.start, m.end])).toEqual([
      [0, 1],
      [0, 2],
      [1, 2],
    ])
  })
  it('finds nothing for an empty query', () => {
    expect(find('abc', '')).toEqual([])
  })

  it('folds a block once, however many searches read it', () => {
    const b = bookOf({ en: edition(['Ünïcödé façade', 'naïve café']) })
    const normalize = vi.spyOn(String.prototype, 'normalize')
    searchBook(b, 'ca', ['en'])
    const once = normalize.mock.calls.length
    searchBook(b, 'fa', ['en'])
    expect(once).toBeGreaterThan(0)
    expect(normalize.mock.calls.length).toBe(once)
    normalize.mockRestore()
  })

  it('searches a large book quickly', () => {
    const line = 'the quick brown fox jumps over the lazy dog, then thinks. '
    const text = line.repeat(4).slice(0, 220)
    const blocks = Array.from({ length: 3000 }, (_, i) => `${i} ${text}`)
    const b = bookOf({
      a: edition(blocks),
      b: edition(blocks),
      c: edition(blocks),
    })
    const all = ['a', 'b', 'c']
    const times: number[] = []
    for (let i = 0; i < 3; i++) {
      const [found, ms] = onCpu(() => searchBook(b, 'th', all))
      times.push(ms)
      expect(found.length).toBeGreaterThan(0)
    }
    times.sort((x, y) => x - y)
    expect(times[1]).toBeLessThan(100)
  })

  it('searches a large book quickly the first time, before any block is folded', () => {
    const line = 'the quick brown fox jumps over the lazy dog, then thinks. '
    const text = line.repeat(4).slice(0, 220)
    const blocks = () => Array.from({ length: 3000 }, (_, i) => `${i} ${text}`)
    const b = bookOf({
      a: edition(blocks()),
      b: edition(blocks()),
      c: edition(blocks()),
    })
    const [found, ms] = onCpu(() => searchBook(b, 'th', ['a', 'b', 'c']))
    expect(ms).toBeLessThan(300)
    expect(found.length).toBeGreaterThan(0)
  })
})

describe('ready', () => {
  it('wants two characters, or one of a CJK script', () => {
    expect(ready('a')).toBe(false)
    expect(ready('ab')).toBe(true)
    expect(ready('1')).toBe(false)
    expect(ready('12')).toBe(true)
    expect(ready('猫')).toBe(true)
    expect(ready('𠮷')).toBe(true)
    expect(ready('々')).toBe(true)
    expect(ready('ね')).toBe(true)
    expect(ready('ｶ')).toBe(true)
    expect(ready('한')).toBe(true)
    expect(ready('ㄱ')).toBe(true)
    expect(ready('ㄅ')).toBe(true)
    expect(ready('')).toBe(false)
  })
  it('counts no white space', () => {
    expect(ready('  ')).toBe(false)
    expect(ready('a ')).toBe(false)
    expect(ready(' a')).toBe(false)
    expect(ready('\u{3000}')).toBe(false)
    expect(ready('\u{3000}猫')).toBe(true)
    expect(ready('a b')).toBe(true)
  })
  it('takes no single mark of punctuation for a kana', () => {
    expect(ready('・')).toBe(false)
    expect(ready('「')).toBe(false)
    expect(ready('ー')).toBe(true)
    expect(ready('ヶ')).toBe(true)
  })
  it('counts a character outside the BMP as one, and a letter number as a letter', () => {
    expect(ready('😀')).toBe(false)
    expect(ready('😀😀')).toBe(true)
    expect(ready('〇')).toBe(true)
  })
  it('waits on one character as typed, whatever its folded form runs to', () => {
    expect(ready('ß')).toBe(false)
    expect(ready('ﬁ')).toBe(false)
    expect(ready('ßa')).toBe(true)
    expect(ready('e\u{301}')).toBe(false)
  })
})

describe('stepFrom', () => {
  const at = (block: number) => ({ edition: 'en', block, start: 0, end: 1 })
  const all = [at(0), at(1), at(2)]
  const m = (block: number, start: number) => ({
    edition: 'en',
    block,
    start,
    end: start + 1,
  })
  const listed = [m(0, 5), m(1, 0), m(1, 8), m(3, 2)]
  const here = (block: number, at: number) => ({
    edition: 'en',
    block,
    at,
    order: ['en'],
  })
  it('steps on from the match given, round the ends', () => {
    expect(stepFrom(all, at(1), 1)).toEqual(at(2))
    expect(stepFrom(all, at(2), 1)).toEqual(at(0))
    expect(stepFrom(all, at(0), -1)).toEqual(at(2))
  })
  it('starts from either end with no match given, or one not in the list and no place to start from', () => {
    expect(stepFrom(all, undefined, 1)).toEqual(at(0))
    expect(stepFrom(all, undefined, -1)).toEqual(at(2))
    expect(stepFrom(all, at(9), 1)).toEqual(at(0))
  })
  it('steps from the reader’s place where no match has been gone to', () => {
    expect(stepFrom(listed, undefined, 1, here(1, 4))).toEqual(m(1, 8))
    expect(stepFrom(listed, undefined, -1, here(1, 4))).toEqual(m(1, 0))
    // A match at the place is on, not back.
    expect(stepFrom(listed, undefined, 1, here(1, 0))).toEqual(m(1, 0))
    // Round the ends.
    expect(stepFrom(listed, undefined, 1, here(4, 0))).toEqual(m(0, 5))
    expect(stepFrom(listed, undefined, -1, here(0, 0))).toEqual(m(3, 2))
  })
  it('steps from the reader’s place where the match given is not in the list', () => {
    expect(stepFrom(listed, m(9, 0), 1, here(1, 4))).toEqual(m(1, 8))
    expect(stepFrom(listed, m(9, 0), -1, here(1, 4))).toEqual(m(1, 0))
    expect(stepFrom(listed, m(9, 0), 1, here(2, 0))).toEqual(m(3, 2))
    expect(stepFrom(listed, m(9, 0), -1, here(2, 0))).toEqual(m(1, 8))
    // A match at the place is on, not back: it is what the screen starts with.
    expect(stepFrom(listed, m(9, 0), 1, here(1, 0))).toEqual(m(1, 0))
    expect(stepFrom(listed, m(9, 0), -1, here(1, 0))).toEqual(m(0, 5))
    // Round the ends.
    expect(stepFrom(listed, m(9, 0), 1, here(4, 0))).toEqual(m(0, 5))
    expect(stepFrom(listed, m(9, 0), -1, here(0, 0))).toEqual(m(3, 2))
    // A match listed is stepped on from, wherever the reader is.
    expect(stepFrom(listed, m(1, 0), 1, here(3, 9))).toEqual(m(1, 8))
  })
  it('steps from the reader’s place across editions in the order they are listed', () => {
    const m = (edition: string, block: number) => ({
      edition,
      block,
      start: 0,
      end: 1,
    })
    const listed = [m('en', 1), m('en', 4), m('fr', 1), m('fr', 3)]
    const order = ['en', 'ja', 'fr']
    const here = (edition: string, block: number) => ({
      edition,
      block,
      at: 0,
      order,
    })
    const gone = m('en', 9)
    expect(stepFrom(listed, gone, 1, here('fr', 2))).toEqual(m('fr', 3))
    expect(stepFrom(listed, gone, -1, here('fr', 2))).toEqual(m('fr', 1))
    expect(stepFrom(listed, gone, 1, here('en', 5))).toEqual(m('fr', 1))
    expect(stepFrom(listed, gone, -1, here('fr', 0))).toEqual(m('en', 4))
    expect(stepFrom(listed, gone, 1, here('ja', 0))).toEqual(m('fr', 1))
    expect(stepFrom(listed, gone, -1, here('ja', 0))).toEqual(m('en', 4))
    expect(stepFrom(listed, gone, 1, here('fr', 4))).toEqual(m('en', 1))
  })
  it('steps past a match sharing its start but not its end', () => {
    const matches = searchBook(bookOf({ en: edition(['……']) }), '..', ['en'])
    const seen = [matches[0]]
    for (let i = 1; i < matches.length; i++) {
      seen.push(stepFrom(matches, seen.at(-1), 1)!)
    }
    expect(seen).toEqual(matches)
  })
  it('has nothing to step to in no matches', () => {
    expect(stepFrom([], undefined, 1)).toBeUndefined()
  })
})

describe('isJapanese', () => {
  it('reads the language tag by its first subtag, ja or jpn', () => {
    const tagged = (language: string) => isJapanese(edition([], language))
    expect(tagged('JA-jp')).toBe(true)
    expect(tagged('ja')).toBe(true)
    expect(tagged('jpn')).toBe(true)
    expect(tagged('JPN-JP')).toBe(true)
    expect(tagged('ja_JP')).toBe(true)
    expect(tagged('jav')).toBe(false)
    expect(tagged('jam')).toBe(false)
    expect(tagged('en')).toBe(false)
  })
  it('judges by the script where there is no tag, or und, or an empty one', () => {
    for (const language of [null, 'und', 'UND-Jpan', '']) {
      expect(isJapanese(edition(['これは猫です。', 'Hi'], language))).toBe(true)
      expect(isJapanese(edition(['It is a cat.', 'これ'], language))).toBe(
        false,
      )
      expect(isJapanese(edition([], language))).toBe(false)
    }
  })
  it('takes text with no kana for not Japanese, as Chinese is', () => {
    expect(isJapanese(edition(['我是一隻貓。', '名字還沒有。'], null))).toBe(
      false,
    )
    expect(isJapanese(edition(['吾輩は猫である。'], null))).toBe(true)
  })
  it('reads an untagged edition’s text once, however often it is asked, and each edition’s own', () => {
    let reads = 0
    const counted = (text: string): Edition => ({
      ...edition([], null),
      blocks: [
        {
          heading: false,
          sentences: [],
          get text() {
            reads += 1
            return text
          },
        },
      ],
    })
    const japanese = counted('吾輩は猫である。')
    expect([isJapanese(japanese), isJapanese(japanese)]).toEqual([true, true])
    expect(reads).toBe(1)
    const english = counted('I am a cat.')
    expect([isJapanese(english), isJapanese(english)]).toEqual([false, false])
    expect(reads).toBe(2)
  })
})

describe('context', () => {
  const m = { edition: 'en', block: 0, start: 4, end: 6 }
  it('clips at the block ends', () => {
    expect(context('0123456789', m)).toEqual({
      before: '0123',
      match: '45',
      after: '6789',
    })
  })
  it('never cuts a surrogate pair at the clip', () => {
    const text = `${'𝟏'.repeat(3)}ab${'𝟏'.repeat(3)}`
    const at = { edition: 'en', block: 0, start: 6, end: 8 }
    const c = context(text, at, 3)
    expect(c).toEqual({ before: '𝟏', match: 'ab', after: '𝟏' })
  })
  it('clips to the distance asked', () => {
    expect(context('0123456789', m, 2)).toEqual({
      before: '23',
      match: '45',
      after: '67',
    })
  })
  it('never parts a kana from the combining voicing mark written after it at the clip', () => {
    // か and a combining voicing mark are drawn as one が. A clip between them
    // leaves the か out of `after` with its mark, and the mark out of `before`.
    const at = { edition: 'ja', block: 0, start: 0, end: 2 }
    const ahead = `abいいがき`
    expect(context(ahead, at, 3).after).toBe('いい')
    // One unit further, the clip falls after the mark, and both are kept.
    expect(context(ahead, at, 4).after).toBe('いいが')
    const behind = { edition: 'ja', block: 0, start: 4, end: 6 }
    const back = `がいいab`
    expect(context(back, behind, 3).before).toBe('いい')
    expect(context(back, behind, 4).before).toBe('がいい')
  })
  it('never parts a kanji from the variation selector written after it at the clip', () => {
    // The selector, two units of its own, names which of 葛's shapes is drawn:
    // a clip before it or between its units leaves the 葛 out with it.
    const at = { edition: 'ja', block: 0, start: 0, end: 2 }
    const ahead = `ab葛󠄀飾`
    expect(context(ahead, at, 1).after).toBe('')
    expect(context(ahead, at, 2).after).toBe('')
    expect(context(ahead, at, 3).after).toBe('葛󠄀')
    const behind = { edition: 'ja', block: 0, start: 4, end: 6 }
    const back = `葛󠄀飾ab`
    expect(context(back, behind, 3).before).toBe('飾')
    expect(context(back, behind, 2).before).toBe('飾')
    expect(context(back, behind, 4).before).toBe('葛󠄀飾')
  })
  it('never parts a kana from the spacing voicing mark written after it at the clip', () => {
    // か and ゛ read as one が, which a search lights whole (O355): a clip
    // between them leaves the か out of `after` with its mark, and the mark
    // out of `before`, as for a combining mark. So too ｶ and the half-width ﾞ.
    const at = { edition: 'ja', block: 0, start: 0, end: 2 }
    const ahead = 'abいいか゛き'
    expect(context(ahead, at, 3).after).toBe('いい')
    expect(context(ahead, at, 4).after).toBe('いいか゛')
    const behind = { edition: 'ja', block: 0, start: 4, end: 6 }
    const back = 'は゜いいab'
    expect(context(back, behind, 3).before).toBe('いい')
    expect(context(back, behind, 4).before).toBe('は゜いい')
    expect(context('abｲｲｶﾞｷ', at, 3).after).toBe('ｲｲ')
    expect(context('ﾊﾟｲｲab', behind, 3).before).toBe('ｲｲ')
  })
  it('never parts a syllable spelled in jamo at the clip', () => {
    // ᄒ, ᅡ and ᆫ are drawn as one 한, which a search lights whole (O354): a
    // clip after its first or second letter leaves the syllable out whole.
    const han = '\u{1112}\u{1161}\u{11AB}'
    const at = { edition: 'ko', block: 0, start: 0, end: 2 }
    const ahead = `ab국어${han}다`
    expect(context(ahead, at, 3).after).toBe('국어')
    expect(context(ahead, at, 4).after).toBe('국어')
    expect(context(ahead, at, 5).after).toBe(`국어${han}`)
    const behind = { edition: 'ko', block: 0, start: 5, end: 7 }
    const back = `${han}국어ab`
    expect(context(back, behind, 3).before).toBe('국어')
    expect(context(back, behind, 4).before).toBe('국어')
    expect(context(back, behind, 5).before).toBe(`${han}국어`)
    // An old vowel or final, which NFKC never composes, stays with its
    // syllable too.
    expect(context('ab국어\u{1100}\u{D7B0}다', at, 3).after).toBe('국어')
    expect(context('ab국어가\u{D7CB}다', at, 3).after).toBe('국어')
  })
})
