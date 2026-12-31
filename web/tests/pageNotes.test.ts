import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import type { FetchedNotes } from '../src/api'
import { redo, undo } from '../src/history'
import { SENT_KEPT } from '../src/keptNotes'
import type { Note, NotesDoc } from '../src/notes'
import { forgetNotesWrites, NOTES_ANSWER_MS } from '../src/notesTurns'
import { PageNotes, type SignalledPorts } from '../src/pageNotes'
import { LANDS_WITHIN_MS } from '../src/unsavedNotes'
import { deferred } from './support/async'
import { fakeStorage } from './support/storage'

const T = '2026-12-31T10:00:00.000Z'

const note = (id: string, over: Partial<Note> = {}): Note => ({
  id,
  edition: 'raw',
  slot: 2,
  body: id,
  created: T,
  updated: T,
  ...over,
})

/** `note` with words typed `second` seconds later. */
const typed = (id: string, body: string, second = 1) =>
  note(id, { body, updated: `2026-12-31T10:00:0${second}.000Z` })

const edits = (...notes: Note[]) =>
  Object.fromEntries(notes.map((n) => [n.id, n]))

const asked = () => ({ mine: true, held: new Set<string>() })

/** How many openings have something kept. */
const kept = () => localStorage.length

/** What is kept, as stored. */
const entry = () => localStorage.getItem(localStorage.key(0) ?? '') ?? ''

/** `ports`, a write's answer lost once it has landed. */
const losing = (ports: SignalledPorts): SignalledPorts => ({
  ...ports,
  put: async (...args) => {
    await ports.put(...args)
    throw new Error('writing notes: connection lost')
  },
})

/** `ports`, answering with each note's fields in another order. */
const turned = (ports: SignalledPorts): SignalledPorts => ({
  ...ports,
  put: async (...args) => {
    const { doc, etag } = await ports.put(...args)
    const notes = doc.notes.map(
      (n) => Object.fromEntries(Object.entries(n).reverse()) as Note,
    )
    return { doc: { ...doc, notes }, etag }
  },
})

/** A server that takes a write only against the tag in force. */
function server(notes: Note[]) {
  let tag = 1
  let stored = notes
  const puts: Note[][] = []
  const waits: Promise<void>[] = []
  const answer = (): FetchedNotes => ({
    doc: { work: 'w', notes: stored },
    etag: String(tag),
  })
  const ports: SignalledPorts = {
    async put(_work: string, etag: string, doc: NotesDoc) {
      puts.push(doc.notes)
      if (etag !== String(tag)) {
        throw new Error('412 these notes have changed since you read them')
      }
      stored = doc.notes
      tag += 1
      const landed = answer()
      await waits.shift()
      return landed
    },
    get: async () => answer(),
  }
  return {
    ports,
    puts,
    get notes() {
      return stored
    },
    /** Another device's write. */
    elsewhere(next: Note[]) {
      stored = next
      tag += 1
    },
    /** Hold the answer of the next write that lands. */
    hold() {
      const gate = deferred<void>()
      waits.push(gate.promise)
      return () => gate.resolve()
    },
    /** Open the work as a reader does. */
    open(account: number | undefined = 1) {
      const opened = new PageNotes('w', account)
      const { doc, etag } = answer()
      const laid = opened.read(doc, etag, asked())
      return { opened, laid }
    },
  }
}

const refusing: SignalledPorts = {
  put: async () => {
    throw new Error('writing notes: 500')
  },
  get: async () => {
    throw new Error('reading notes: 500')
  },
}

const bodies = (notes: Note[]) => notes.map((n) => n.body)

beforeEach(() => vi.stubGlobal('localStorage', fakeStorage()))
afterEach(() => {
  forgetNotesWrites()
  vi.useRealTimers()
  vi.unstubAllGlobals()
})

describe('PageNotes', () => {
  it('lays back words that no write had sent, and clears them once saved', async () => {
    const at = server([note('old')])
    at.open().opened.edit(edits(typed('new', 'kept')))
    expect(kept()).toBe(1)

    const { opened, laid } = at.open()
    expect(bodies(laid.notes)).toEqual(['old', 'kept'])
    expect(opened.drawn).toBe(laid.notes)
    expect(await opened.write(at.ports)).toMatchObject({ kind: 'written' })
    expect(bodies(at.notes)).toEqual(['old', 'kept'])
    expect(kept()).toBe(0)
  })

  it('lays back a deletion and a moved region', () => {
    const at = server([note('gone'), note('moved')])
    const region = { x: 0.1, y: 0.2, w: 0.3, h: 0.4 }
    const first = at.open().opened
    first.remove('gone', edits({ ...typed('moved', 'moved'), region }))
    const { laid } = at.open()
    expect(laid.notes).toEqual([{ ...typed('moved', 'moved'), region }])
  })

  it('keeps nothing for an account it does not know', () => {
    const at = server([])
    const opened = new PageNotes('w', undefined)
    opened.read({ work: 'w', notes: [] }, '1')
    opened.edit(edits(typed('new', 'kept')))
    expect(kept()).toBe(0)
    expect(at.puts).toEqual([])
  })

  it('writes nothing before the notes are read', async () => {
    const at = server([])
    expect(await new PageNotes('w', 1).write(at.ports)).toBeUndefined()
    expect(at.puts).toEqual([])
  })

  it('goes on drawing a note whose write was refused, and sends it with the next', async () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('first', 'first')))
    expect(await opened.write(refusing)).toMatchObject({ kind: 'refused' })
    expect(bodies(opened.drawn)).toEqual(['first'])
    // The editor closed since: the session's edits are gone.
    opened.edit(edits(typed('second', 'second')))
    await opened.write(at.ports)
    expect(bodies(at.notes)).toEqual(['first', 'second'])
  })

  it('goes on drawing, and keeping, notes there is no validator to write against', async () => {
    const opened = new PageNotes('w', 1)
    opened.read({ work: 'w', notes: [] }, undefined)
    opened.edit(edits(typed('new', 'kept')))
    expect(await opened.write(refusing)).toMatchObject({ kind: 'refused' })
    expect(bodies(opened.drawn)).toEqual(['kept'])
    expect(kept()).toBe(1)
  })

  it('drops a new note emptied again before it was sent', () => {
    const { opened } = server([]).open()
    opened.edit(edits(typed('new', 'k')))
    opened.edit(edits(note('new', { body: '' })))
    expect(kept()).toBe(0)
  })

  it('drops a new note emptied again once its write was refused', async () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('new', 'k')))
    await opened.write(refusing)
    opened.edit(edits(note('new', { body: '' })))
    await opened.write(at.ports)
    expect(at.notes).toEqual([])
    expect(opened.drawn).toEqual([])
  })

  it('steps past a state stepped back from while its write was out', async () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('mine', 'first')))
    await opened.write(at.ports)
    opened.edit(edits(typed('mine', 'second', 2)))
    const release = at.hold()
    const second = opened.write(at.ports)
    expect(opened.step(undo)).toBe(true)
    const third = opened.write(at.ports)
    release()
    await Promise.all([second, third])
    expect(bodies(at.notes)).toEqual(['first'])
    expect(opened.step(undo)).toBe(true)
    await opened.write(at.ports)
    expect(at.notes).toEqual([])
    opened.step(redo)
    opened.step(redo)
    await opened.write(at.ports)
    expect(bodies(at.notes)).toEqual(['second'])
    expect(opened.step(redo)).toBe(false)
  })

  it('steps once for a state the server answers with its fields in another order', async () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('mine', 'one')))
    await opened.write(refusing)
    for (const to of [undo, redo, undo]) {
      expect(opened.step(to)).toBe(true)
      await opened.write(turned(at.ports))
    }
    expect(at.notes).toEqual([])
    expect(opened.step(undo)).toBe(false)
  })

  it('keeps another device’s note through a step back past the write that met it', async () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('mine', 'mine')))
    at.elsewhere([note('theirs')])
    expect(await opened.write(at.ports)).toMatchObject({ kind: 'merged' })
    opened.step(undo)
    await opened.write(at.ports)
    expect(bodies(at.notes)).toEqual(['theirs'])
  })

  it('makes a step of what is not written yet before it steps back', async () => {
    const at = server([note('old')])
    const { opened } = at.open()
    opened.edit(edits(typed('old', 'typed')))
    opened.step(undo)
    expect(bodies(opened.drawn)).toEqual(['old'])
    opened.step(redo)
    expect(bodies(opened.drawn)).toEqual(['typed'])
  })

  it('says that a write goes as it goes, and not while it waits its turn', async () => {
    const at = server([])
    const { opened } = at.open()
    const release = at.hold()
    const went: string[] = []
    opened.edit(edits(typed('mine', 'one')))
    const first = opened.write(at.ports, () => went.push('first'))
    opened.edit(edits(typed('mine', 'two', 2)))
    const second = opened.write(at.ports, () => went.push('second'))
    void opened.write(at.ports, () => went.push('with the second'))
    expect(went).toEqual(['first'])
    release()
    await Promise.all([first, second])
    expect(went).toEqual(['first', 'second', 'with the second'])
  })

  it('steps once for a state whose write waited, the server answering with its fields in another order', async () => {
    const at = server([])
    const { opened } = at.open()
    const release = at.hold()
    opened.edit(edits(typed('mine', 'one')))
    const first = opened.write(turned(at.ports))
    opened.edit(edits(typed('mine', 'one two', 2)))
    const second = opened.write(turned(at.ports))
    release()
    await Promise.all([first, second])
    opened.step(undo)
    expect(bodies(opened.drawn)).toEqual(['one'])
    opened.step(undo)
    expect(opened.drawn).toEqual([])
  })

  it('leaves a note deleted that the reader closed before it sends after', async () => {
    const at = server([])
    const { opened: closed } = at.open()
    const release = at.hold()
    closed.edit(edits(typed('mine', 'v1')))
    const first = closed.write(at.ports)
    closed.edit(edits(typed('mine', 'v2', 2)))
    const last = closed.write(at.ports)
    const { opened, laid } = at.open()
    expect(bodies(laid.notes)).toEqual(['v2'])
    opened.remove('mine', {})
    const deletion = opened.write(at.ports)
    release()
    await Promise.all([first, last])
    expect(await deletion).toMatchObject({ kind: 'written' })
    expect(at.puts.map(bodies)).toEqual([['v1'], ['v2'], [], []])
    expect(at.notes).toEqual([])
  })

  it('keeps a note whose deletion was undone before the closed reader sent it', async () => {
    const at = server([note('x')])
    const { opened: closed } = at.open()
    const release = at.hold()
    closed.edit(edits(typed('mine', 'one')))
    const first = closed.write(at.ports)
    closed.remove('x', edits(typed('mine', 'one')))
    const last = closed.write(at.ports)
    const { opened, laid } = at.open()
    expect(bodies(laid.notes)).toEqual(['one'])
    opened.step(undo)
    release()
    await Promise.all([first, last])
    expect(bodies(at.notes)).toEqual(['one'])
    // The page is left before the undo is written.
    expect(bodies(at.open().laid.notes)).toContain('x')
  })

  it('leaves a note deleted whose first write landed before many that did not', async () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('mine', 'landed')))
    await opened.write(losing(at.ports))
    for (let i = 0; i < SENT_KEPT * 2; i++) {
      opened.edit(edits(typed('mine', `words ${i}`)))
      await opened.write(refusing)
    }
    opened.remove('mine', {})
    expect(await opened.write(at.ports)).toMatchObject({ kind: 'written' })
    expect(at.notes).toEqual([])
  })

  it('keeps no more copies however many writes are refused', async () => {
    const { opened } = server([]).open()
    for (let i = 0; i < SENT_KEPT * 2; i++) {
      opened.edit(edits(typed('mine', `words ${i}`)))
      await opened.write(refusing)
    }
    const [{ was, now }] = JSON.parse(entry())
    expect(was).toHaveLength(SENT_KEPT)
    expect(now.body).toBe(`words ${SENT_KEPT * 2 - 1}`)
  })

  it('does not bring back a note deleted while its write was out', async () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('new', 'n')))
    const release = at.hold()
    const first = opened.write(at.ports)
    opened.remove('new', {})
    release()
    await first
    expect(opened.drawn).toEqual([])
    await opened.write(at.ports)
    expect(at.notes).toEqual([])
    expect(kept()).toBe(0)
  })

  it('lays words typed while a write was out over another device’s notes', async () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('mine', 'one')))
    at.elsewhere([note('theirs')])
    const release = at.hold()
    const first = opened.write(at.ports)
    opened.edit(edits(typed('mine', 'one two', 2)))
    release()
    expect(await first).toMatchObject({ kind: 'merged' })
    await opened.write(at.ports)
    expect(bodies(at.notes)).toEqual(['theirs', 'one two'])
  })

  it('sends what changed while a write was out as one write, once that has answered', async () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('mine', 'one')))
    const release = at.hold()
    const first = opened.write(at.ports)
    opened.edit(edits(typed('mine', 'one two', 2)))
    const second = opened.write(at.ports)
    opened.edit(edits(typed('mine', 'one two three', 3)))
    expect(opened.write(at.ports)).toBe(second)
    await Promise.resolve()
    expect(at.puts).toHaveLength(1)
    release()
    await first
    expect(await second).toMatchObject({ kind: 'written' })
    expect(at.puts.map(bodies)).toEqual([['one'], ['one two three']])
    expect(kept()).toBe(0)
  })

  it('sends at once where no write is out, as the page may be going', () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('mine', 'one')))
    void opened.write(at.ports)
    expect(at.puts).toHaveLength(1)
  })

  it('keeps a change as sent before it goes, since the page may be left while it is out', () => {
    const { opened } = server([]).open()
    opened.edit(edits(typed('mine', 'one')))
    expect(entry()).not.toContain('"out"')
    let asSent = ''
    const put = () => {
      asSent = entry()
      return new Promise<never>(() => undefined)
    }
    void opened.write({ put, get: refusing.get })
    expect(asSent).toContain('"out"')
  })

  it('gives up a write that is never answered, and sends the next', async () => {
    vi.useFakeTimers()
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('mine', 'one')))
    const hangs: SignalledPorts = {
      put: (_w, _e, _d, signal) =>
        new Promise((_, reject) => {
          signal.addEventListener('abort', () => reject(signal.reason))
        }),
      get: refusing.get,
    }
    const first = opened.write(hangs)
    opened.edit(edits(typed('mine', 'one two', 2)))
    const second = opened.write(at.ports)
    await vi.advanceTimersByTimeAsync(NOTES_ANSWER_MS)
    expect(await first).toMatchObject({ kind: 'refused' })
    await second
    expect(bodies(at.notes)).toEqual(['one two'])
  })

  it('leaves a note deleted whose first write landed long ago, its answer lost', async () => {
    vi.useFakeTimers()
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('new', 'n')))
    await opened.write(losing(at.ports))
    expect(bodies(at.notes)).toEqual(['n'])
    vi.advanceTimersByTime(LANDS_WITHIN_MS * 2)
    opened.remove('new', {})
    expect(await opened.write(at.ports)).toMatchObject({ kind: 'written' })
    expect(at.notes).toEqual([])
    expect(opened.drawn).toEqual([])
  })

  it('sends nothing once its account has signed out, and keeps the change', async () => {
    const at = server([])
    const { opened } = at.open()
    opened.edit(edits(typed('mine', 'one')))
    forgetNotesWrites()
    expect(await opened.write(at.ports)).toMatchObject({ kind: 'refused' })
    expect(at.puts).toEqual([])
    expect(kept()).toBe(1)
  })

  it('clears what it kept where the write that lands changes no tag', async () => {
    const same = async (_w: string, etag: string, doc: NotesDoc) => ({
      doc,
      etag,
    })
    const { opened } = server([]).open()
    opened.edit(edits(typed('new', 'n')))
    await opened.write({ put: same, get: refusing.get })
    expect(kept()).toBe(0)
  })

  it('keeps a deletion undone while the write that left the note out may still land', async () => {
    const at = server([note('n')])
    const { opened } = at.open()
    opened.remove('n', {})
    await opened.write(refusing)
    opened.step(undo)
    expect(kept()).toBe(1)
    at.elsewhere([])
    expect(at.open().laid.notes).toEqual([note('n')])
  })
})
