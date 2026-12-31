import { describe, expect, it } from 'vitest'
import type { Note } from '../src/notes'
import {
  LANDS_WITHIN_MS,
  layUnsaved,
  type Sent,
  stillOut,
  unsavedBetween,
} from '../src/unsavedNotes'

const at = (second: number) =>
  `2026-12-29T10:00:${String(second).padStart(2, '0')}.000Z`

const note = (id: string, body: string, second = 0, over = {}): Note => ({
  id,
  edition: 'en',
  slot: 0,
  body,
  created: at(0),
  updated: at(second),
  ...over,
})

const write = (notes: Note[], tag = '"1"', at = 0): Sent => ({ notes, tag, at })

/** What an entry says of the writes behind it. */
const out = (without: boolean, tags = ['"1"'], at = 0) => ({
  out: { tags, at, without },
})

/** The notes alone, for what does not ask whose words were kept. */
const laidOver = (...given: Parameters<typeof layUnsaved>) =>
  layUnsaved(...given).notes

describe('unsavedBetween', () => {
  it('holds a note added, changed or taken out, and none that is as stored', () => {
    const stored = [note('same', 's'), note('edited', 'old'), note('gone', 'g')]
    const mine = [note('same', 's'), note('edited', 'new', 5), note('new', 'n')]
    expect(unsavedBetween(stored, mine)).toEqual([
      { was: [stored[1]], now: mine[1] },
      { now: mine[2] },
      { was: [stored[2]] },
    ])
  })

  it('counts a change that only its time tells, as a mark moved on the page', () => {
    expect(unsavedBetween([note('n', 'b')], [note('n', 'b', 5)])).toHaveLength(
      1,
    )
  })

  it('holds what was sent and may not have landed, back to what is stored among it', () => {
    const stored = [note('n', 'old')]
    const sent = [note('n', 'new', 5), note('new', 'x', 5)]
    expect(unsavedBetween(stored, stored, [write(sent)])).toEqual([
      { was: [stored[0], sent[0]], now: stored[0], ...out(false) },
      { was: [sent[1]], ...out(false) },
    ])
    expect(unsavedBetween(stored, sent, [write(sent)])).toEqual([
      { was: [stored[0], sent[0]], now: sent[0], ...out(false) },
      { was: [sent[1]], now: sent[1], ...out(false) },
    ])
  })

  it('holds a note that a write sent since left out', () => {
    const stored = [note('n', 'old')]
    expect(unsavedBetween(stored, stored, [write([])])).toEqual([
      { was: stored, now: stored[0], ...out(true) },
    ])
  })

  it('names every tag that writes went against, and when the last one went', () => {
    const now = note('n', 'new', 5)
    const sent = [write([now], '"1"', 3), write([now], '"2"', 7)]
    expect(unsavedBetween([note('n', 'old')], [now], sent)).toMatchObject([
      out(false, ['"1"', '"2"'], 7),
    ])
  })

  it('does not count what only the server changes, the page a note is on', () => {
    const stored = [note('n', 'b', 0, { slot: 4, stale: true })]
    expect(unsavedBetween(stored, [note('n', 'b')])).toEqual([])
  })

  it('counts a colour alone', () => {
    const now = note('n', 'b', 0, { color: 'rose' })
    expect(unsavedBetween([note('n', 'b')], [now])).toHaveLength(1)
  })
})

describe('layUnsaved', () => {
  it('puts changed words on the note where the server now has it', () => {
    const there = note('n', 'old', 0, { slot: 7, at: { page: 3 } })
    const laid = laidOver(
      [there, note('other', 'o')],
      [
        {
          was: [note('n', 'old')],
          now: note('n', 'new', 5, { color: 'rose' }),
        },
      ],
    )
    expect(laid).toEqual([
      { ...there, body: 'new', color: 'rose', updated: at(5) },
      note('other', 'o'),
    ])
  })

  it('takes a colour off again where the unsaved note names none', () => {
    const was = note('n', 'b', 0, { color: 'rose' })
    const [laid] = laidOver([was], [{ was: [was], now: note('n', 'b', 5) }])
    expect(laid.color).toBeUndefined()
  })

  it('adds a note the server does not have, one deleted elsewhere among them', () => {
    const now = note('n', 'new', 5)
    expect(laidOver([], [{ now }])).toEqual([now])
    expect(laidOver([], [{ was: [note('n', 'old')], now }])).toEqual([now])
  })

  it('leaves a note another device changed later, and goes over one it changed earlier', () => {
    const change = { was: [note('n', 'old')], now: note('n', 'mine', 5) }
    const later = [note('n', 'theirs', 6)]
    expect(laidOver(later, [change])).toEqual(later)
    const [laid] = laidOver([note('n', 'theirs', 4)], [change])
    expect(laid.body).toBe('mine')
  })

  it('keeps the words where another device changed the colour alone since', () => {
    const laid = layUnsaved(
      [note('n', 'old', 9, { color: 'rose' })],
      [{ was: [note('n', 'old')], now: note('n', 'mine', 5) }],
    )
    expect(laid).toEqual({
      notes: [note('n', 'mine', 9, { color: 'rose' })],
      overruled: false,
    })
  })

  it('leaves a colour another device picked where the words here are the later change', () => {
    const [laid] = laidOver(
      [note('n', 'old', 3, { color: 'rose' })],
      [{ was: [note('n', 'old')], now: note('n', 'mine', 5) }],
    )
    expect(laid).toEqual(note('n', 'mine', 5, { color: 'rose' }))
  })

  it('keeps a colour where another device changed the words alone since', () => {
    const laid = layUnsaved(
      [note('n', 'theirs', 9)],
      [
        {
          was: [note('n', 'old')],
          now: note('n', 'old', 5, { color: 'rose' }),
        },
      ],
    )
    expect(laid).toEqual({
      notes: [note('n', 'theirs', 9, { color: 'rose' })],
      overruled: false,
    })
  })

  describe('a region', () => {
    const box = (x: number) => ({ x, y: 0.1, w: 0.2, h: 0.2 })
    const was = note('n', 'old', 0, { region: box(0.1) })
    const now = note('n', 'old', 5, { region: box(0.5) })

    it('moved here goes on the note where the server now has it', () => {
      const there = { ...was, slot: 7, at: { sha256: 'a', nth: 0, page: 7 } }
      expect(laidOver([there], [{ was: [was], now }])).toEqual([
        { ...there, region: box(0.5), updated: at(5) },
      ])
    })

    it('stays with words another device changed since', () => {
      const theirs = note('n', 'theirs', 9, { region: box(0.1) })
      expect(layUnsaved([theirs], [{ was: [was], now }])).toEqual({
        notes: [{ ...theirs, region: box(0.5) }],
        overruled: false,
      })
    })

    it('goes on alone where another device changed all else since', () => {
      const theirs = note('n', 'theirs', 9, {
        color: 'rose',
        region: box(0.1),
      })
      expect(laidOver([theirs], [{ was: [was], now }])).toEqual([
        { ...theirs, region: box(0.5) },
      ])
    })

    it('another device moved later stays, beside words from here', () => {
      const theirs = note('n', 'old', 9, { region: box(0.9) })
      const both = { ...now, body: 'mine' }
      expect(laidOver([theirs], [{ was: [was], now: both }])).toEqual([
        { ...theirs, body: 'mine' },
      ])
      const earlier = { ...theirs, updated: at(3) }
      const [laid] = laidOver([earlier], [{ was: [was], now }])
      expect(laid.region).toEqual(box(0.5))
    })

    it('another device moved stays where only the words changed here', () => {
      const theirs = note('n', 'old', 3, { region: box(0.9) })
      const words = note('n', 'mine', 5, { region: box(0.1) })
      const [laid] = laidOver([theirs], [{ was: [was], now: words }])
      expect(laid).toEqual({ ...theirs, body: 'mine', updated: at(5) })
    })

    it('marked here takes a note whose page is gone onto the page it was marked on', () => {
      const lost = note('n', 'old', 0, {
        stale: true,
        at: { sha256: 'gone', nth: 0, page: 1 },
      })
      const marked = { ...now, at: { sha256: 'here', nth: 0, page: 2 } }
      const [laid] = laidOver([lost], [{ was: [lost], now: marked }])
      expect(laid).toEqual(marked)
      // Words alone leave it as it is.
      const words = { ...lost, body: 'mine', updated: at(5) }
      expect(laidOver([lost], [{ was: [lost], now: words }])).toEqual([words])
    })
  })

  it('tells of words that another device’s later ones were kept over', () => {
    const change = { was: [note('n', 'old')], now: note('n', 'mine', 5) }
    expect(layUnsaved([note('n', 'theirs', 6)], [change]).overruled).toBe(true)
    expect(layUnsaved([note('n', 'theirs', 4)], [change]).overruled).toBe(false)
    const added = { now: note('n', 'mine', 5) }
    expect(layUnsaved([note('n', 'theirs', 6)], [added]).overruled).toBe(true)
  })

  it('goes back to what was stored where a write since taken back had landed', () => {
    const [old, sent] = [note('n', 'old'), note('n', 'new', 5)]
    expect(laidOver([sent], [{ was: [old, sent], now: old }])).toEqual([old])
    expect(laidOver([sent], [{ was: [old, sent] }])).toEqual([])
  })

  it('goes back to an older note where an undo was not saved', () => {
    const was = note('n', 'new', 5)
    const [laid] = laidOver([was], [{ was: [was], now: note('n', 'old', 0) }])
    expect(laid).toEqual(note('n', 'old', 0))
  })

  it('reads the times as times, whatever zone or precision they are written in', () => {
    const change = {
      was: [note('n', 'old')],
      now: { ...note('n', 'mine'), updated: '2026-12-29T10:00:05.000Z' },
    }
    const there = {
      ...note('n', 'theirs'),
      updated: '2026-12-29T11:00:04+01:00',
    }
    expect(laidOver([there], [change])[0].body).toBe('mine')
  })

  it('takes out a note deleted here, unless it was changed elsewhere since', () => {
    const was = note('n', 'old')
    expect(laidOver([was], [{ was: [was] }])).toEqual([])
    const theirs = [note('n', 'theirs', 1)]
    expect(laidOver(theirs, [{ was: [was] }])).toEqual(theirs)
  })
})

describe('stillOut', () => {
  const read = [note('n', 'old')]
  const sent = note('n', 'new', 5)
  const undone = (at = Date.now()) => ({
    was: [read[0], sent],
    now: read[0],
    ...out(false, ['"1"'], at),
  })

  it('holds each copy a write may still put there, while the notes have the tag it went against', () => {
    const at = Date.now()
    expect(stillOut(read, '"1"', [undone(at)])).toEqual([
      { ...write(read, '"1"', at), before: true },
      { ...write([sent], '"1"', at), before: true },
    ])
    expect(stillOut(read, '"2"', [undone(at)])).toEqual([])
    expect(stillOut(read, undefined, [undone(at)])).toEqual([])
  })

  it('holds the notes without one that a write left out', () => {
    const at = Date.now()
    const back = { was: read, now: read[0], ...out(true, ['"1"'], at) }
    expect(stillOut(read, '"1"', [back]).map((w) => w.notes)).toEqual([
      read,
      [],
    ])
  })

  it('holds none that went too long ago, and none for a change never sent', () => {
    expect(
      stillOut(read, '"1"', [undone(Date.now() - LANDS_WITHIN_MS)]),
    ).toEqual([])
    expect(stillOut(read, '"1"', [{ was: read, now: sent }])).toEqual([])
  })
})
