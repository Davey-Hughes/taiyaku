import { act, StrictMode } from 'react'
import {
  afterEach,
  beforeEach,
  describe,
  expect,
  it,
  onTestFinished,
  vi,
} from 'vitest'
import { Account } from '../src/Account'
import { getJson, OPENING_SAVE_WAIT_MS } from '../src/api'
import { Gate } from '../src/Gate.tsx'
import { useGate } from '../src/gate'
import type { Note } from '../src/notes'
import { forgetNotesWrites, NOTES_ANSWER_MS } from '../src/notesTurns'
import { HELD_ANSWER_MS, LANDS_WITHIN_MS } from '../src/unsavedNotes'
import { type BookNotes, useBookNotes } from '../src/useBookNotes'
import { deferred, land } from './support/async'
import { mount, rerender } from './support/mount'

/**
 * `useBookNotes`, mounted on its own, for what the book reader cannot reach:
 * the reader offers no change before the notes are read, and switches work
 * only by remounting.
 */

const note = (body: string): Note => ({
  id: body,
  edition: 'en',
  slot: 0,
  body,
  created: '2026-11-15T10:00:00Z',
  updated: '2026-11-15T10:00:00Z',
})

/** Answers each work's read when the test says, and counts the writes. */
function notesServer() {
  const answers = new Map<string, (res: Response) => void>()
  const fetch = vi.fn(
    (url: string, init?: RequestInit) =>
      new Promise<Response>((resolve) => {
        const work = decodeURIComponent(url.split('/')[3] ?? '')
        if (init?.method === 'PUT') {
          resolve(new Response(String(init.body), { headers: { etag: '"2"' } }))
        } else answers.set(work, resolve)
      }),
  )
  vi.stubGlobal('fetch', fetch)
  const answer = async (work: string, res: Response) => {
    await act(async () => {
      answers.get(work)?.(res)
      await new Promise((resolve) => setTimeout(resolve, 0))
    })
  }
  const read = (work: string, notes: Note[]) =>
    answer(
      work,
      new Response(JSON.stringify({ work, notes }), {
        headers: { etag: '"1"' },
      }),
    )
  const puts = () =>
    fetch.mock.calls.filter(([, init]) => init?.method === 'PUT').length
  return { answer, read, puts }
}

function probe(work: string, account?: number) {
  let last: BookNotes | undefined
  function Probe({ work }: { work: string }) {
    last = useBookNotes(work, account)
    return null
  }
  mount(<Probe work={work} />)
  return {
    last: () => last as BookNotes,
    switchTo: (to: string) => rerender(<Probe work={to} />),
    /** Close this work's reader and open `to`'s, as `Routes.tsx`'s key does. */
    reopenAt: (to: string) => rerender(<Probe key={to} work={to} />),
  }
}

/**
 * Answers held and never released. The hook's writes for a work queue behind
 * one another across mounts, so one left held would hold every later test's
 * read of the same work.
 */
const stillHeld: (() => void)[] = []

afterEach(() => {
  forgetNotesWrites()
  for (const release of stillHeld.splice(0)) release()
  vi.unstubAllGlobals()
  vi.useRealTimers()
})

describe('useBookNotes', () => {
  it('writes nothing for a change made before the notes are read', async () => {
    const server = notesServer()
    const hook = probe('a')
    expect(hook.last().ready).toBe(false)
    act(() => hook.last().change([note('early')]))
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 750))
    })
    expect(server.puts()).toBe(0)
  })

  it('keeps a switched-to work’s notes over the late answer for the one before', async () => {
    const server = notesServer()
    const hook = probe('a')
    hook.switchTo('b')
    await server.read('b', [note('of b')])
    await server.read('a', [note('of a')])
    expect(hook.last().notes.map((n) => n.body)).toEqual(['of b'])
  })

  it('is not ready for a work switched to until its own notes are read', async () => {
    const server = notesServer()
    const hook = probe('a')
    await server.read('a', [note('of a')])
    expect(hook.last().ready).toBe(true)
    hook.switchTo('b')
    expect(hook.last().ready).toBe(false)
    await server.read('b', [note('of b')])
    expect(hook.last().ready).toBe(true)
  })

  it('says nothing of a read that failed for a work switched away from', async () => {
    const server = notesServer()
    const hook = probe('a')
    hook.switchTo('b')
    await server.answer('a', new Response('gone', { status: 500 }))
    expect(hook.last().notice).toBeUndefined()
    expect(hook.last().failed).toBe(false)
  })

  it('has failed from a failed read until another work is switched to', async () => {
    const server = notesServer()
    const hook = probe('a')
    expect(hook.last().failed).toBe(false)
    await server.answer('a', new Response('down', { status: 500 }))
    expect(hook.last().failed).toBe(true)
    expect(hook.last().ready).toBe(false)
    hook.switchTo('b')
    expect(hook.last().failed).toBe(false)
  })
})

/**
 * `until`, or the request's abort, which rejects as `fetch` does: with the
 * signal's reason, or with `why` where an engine gives its own error.
 */
function unless<T>(
  until: Promise<T>,
  signal?: AbortSignal | null,
  why?: unknown,
) {
  return new Promise<T>((resolve, reject) => {
    signal?.addEventListener('abort', () => reject(why ?? signal.reason))
    void until.then(resolve)
  })
}

/** A request that never answers unless it is given up. */
const unanswered = (signal?: AbortSignal | null, why?: unknown) =>
  unless(new Promise<Response>(() => undefined), signal, why)

/**
 * A conditional server, as `notesWrite.test.ts`'s `server` is: a PUT lands
 * only against the tag in force for its work, so a write meets another
 * device's as the reader's does, with a 412 and a re-read.
 *
 * `w` holds `notes`; `others` names any other work's. `elsewhere` is the other
 * device's write. `hold` makes the next PUT that would land hold its answer
 * until the test releases it, so a change can be made while the write is
 * out; the write itself lands at once, as a server's does before its answer
 * reaches a slow client.
 */
function conditional(
  notes: Note[],
  // A write's answer is read back, as the server's is, so it can differ.
  readBack: (notes: Note[]) => Note[] = (stored) => stored,
  others: Record<string, Note[]> = {},
  /** The account the browser's cookie is for. */
  signedInAs = 1,
) {
  const works = new Map<string, { notes: Note[]; tag: string }>(
    [['w', notes] as const, ...Object.entries(others)].map(([work, n]) => [
      work,
      { notes: n, tag: '"1"' },
    ]),
  )
  const of = (work: string) => {
    const held = works.get(work)
    if (!held) throw new Error(`no notes for ${work}`)
    return held
  }
  let minted = 0
  const puts: { work: string; etag: string; notes: Note[] }[] = []
  const gets: string[] = []
  const held: ReturnType<typeof deferred<void>>[] = []
  // How the next PUT goes wrong, if it does.
  let wrong: 'fails' | 'untagged' | 'lost' | 'unreadable' | undefined
  // Another device's write to go in just ahead of the next PUT, if any.
  let ahead: (() => void) | undefined
  // How many PUTs had been sent when the session was ended, if it was.
  let endedAfter: number | undefined
  const read = (work: string) => ({
    work,
    notes: readBack(of(work).notes),
  })
  const answer = (work: string, ifMatch: string, body: { notes: Note[] }) => {
    const stored = of(work)
    if (ifMatch !== stored.tag) {
      return new Response('these notes have changed since you read them', {
        status: 412,
      })
    }
    stored.notes = body.notes
    stored.tag = `"mine-${++minted}"`
    return Response.json(read(work), { headers: { etag: stored.tag } })
  }
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string, init?: RequestInit) => {
      if (url === '/api/me') return Response.json({ user_id: signedInAs })
      // The account panel's own reads, and its Sign out.
      if (!url.startsWith('/api/works/')) {
        if (init?.method === 'DELETE') {
          endedAfter = puts.length
          return new Response(null, { status: 204 })
        }
        return url === '/api/keys' || url === '/api/sessions'
          ? Response.json([])
          : new Response(null, { status: 404 })
      }
      const work = decodeURIComponent(url.split('/')[3] ?? '')
      if (init?.method !== 'PUT') {
        gets.push(work)
        return Response.json(read(work), { headers: { etag: of(work).tag } })
      }
      const ifMatch = (init.headers as Record<string, string>)['if-match']
      const body = JSON.parse(String(init.body))
      puts.push({ work, etag: ifMatch, notes: body.notes })
      ahead?.()
      ahead = undefined
      const lands = ifMatch === of(work).tag
      const going = lands ? wrong : undefined
      if (lands) wrong = undefined
      if (going === 'fails') return new Response('no', { status: 500 })
      if (going === 'lost') {
        return unanswered(
          init.signal,
          new DOMException('The operation was aborted.', 'AbortError'),
        )
      }
      if (going === 'untagged') {
        answer(work, ifMatch, body)
        return Response.json(read(work))
      }
      if (going === 'unreadable') {
        answer(work, ifMatch, body)
        return Response.json(null, { headers: { etag: of(work).tag } })
      }
      const wait = ifMatch === of(work).tag ? held.shift() : undefined
      const landed = answer(work, ifMatch, body)
      if (wait) await unless(wait.promise, init.signal)
      return landed
    }),
  )
  return {
    puts,
    get endedAfter() {
      return endedAfter
    },
    /** How many reads `work`'s notes have had. */
    gets: (work: string) => gets.filter((w) => w === work).length,
    get etag() {
      return of('w').tag
    },
    get notes() {
      return of('w').notes
    },
    etagOf: (work: string) => of(work).tag,
    notesOf: (work: string) => of(work).notes,
    /**
     * The next PUT that would land is refused with a 500, lands with no
     * `ETag`, never reaches the server and goes unanswered, or lands and
     * answers no document.
     */
    goWrong(how: 'fails' | 'untagged' | 'lost' | 'unreadable') {
      wrong = how
    },
    elsewhere(next: Note[]) {
      const stored = of('w')
      stored.notes = next
      stored.tag = `"elsewhere-${++minted}"`
    },
    /** `elsewhere`, just ahead of the next PUT. */
    elsewhereOnPut(next: Note[]) {
      ahead = () => this.elsewhere(next)
    },
    hold() {
      const gate = deferred<void>()
      held.push(gate)
      stillHeld.push(() => gate.resolve())
      const release = async () => {
        gate.resolve()
        await land()
        await land()
      }
      // `answer` lets the answer come without letting React draw it.
      return Object.assign(release, { answer: () => gate.resolve() })
    },
  }
}

const ids = (notes: Note[]) => notes.map((n) => n.id)

/** Let the 700 ms after the last change pass, and the writes it starts land. */
async function waitOut(ms = 700) {
  act(() => vi.advanceTimersByTime(ms))
  await land()
  await land()
}

describe('useBookNotes, writes that land', () => {
  it('sends the next write against the tag the last one landed with, and tells of no other device', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await waitOut()
    expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"mine-1"'])
    expect(ids(server.notes)).toEqual(['kept', 'A', 'B'])
    expect(hook.last().notice).toBeUndefined()
  })

  it('holds a change made while a write is out until that write answers, and sends it against the tag it landed with (O657)', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    const release = server.hold()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await waitOut()
    expect(server.puts).toHaveLength(1)
    await release()
    expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"mine-1"'])
    expect(ids(server.puts[1].notes)).toEqual(['kept', 'A', 'B'])
    expect(ids(server.notes)).toEqual(['kept', 'A', 'B'])
    expect(hook.last().notice).toBeUndefined()
    act(() => hook.last().change([...hook.last().notes, note('C')]))
    await waitOut()
    expect(server.puts.map((p) => p.etag)).toEqual([
      '"1"',
      '"mine-1"',
      '"mine-2"',
    ])
    expect(ids(server.notes)).toEqual(['kept', 'A', 'B', 'C'])
    expect(hook.last().notice).toBeUndefined()
  })

  it('holds a third change while the second write is out, and sends it against the tag that write landed with (O657)', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    const first = server.hold()
    const second = server.hold()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await waitOut()
    await first()
    expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"mine-1"'])
    act(() => hook.last().change([...hook.last().notes, note('C')]))
    await waitOut()
    expect(server.puts).toHaveLength(2)
    await second()
    expect(server.puts.map((p) => p.etag)).toEqual([
      '"1"',
      '"mine-1"',
      '"mine-2"',
    ])
    expect(ids(server.notes)).toEqual(['kept', 'A', 'B', 'C'])
    expect(hook.last().notice).toBeUndefined()
  })

  it('sends the changes made while a write is out as one write, of the notes they end at (O657)', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    const release = server.hold()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('C')]))
    await waitOut()
    act(() => hook.last().undo())
    await waitOut()
    expect(ids(hook.last().notes)).toEqual(['kept', 'A', 'B'])
    expect(server.puts).toHaveLength(1)
    await release()
    expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"mine-1"'])
    expect(ids(server.puts[1].notes)).toEqual(['kept', 'A', 'B'])
    await waitOut(750)
    expect(server.puts).toHaveLength(2)
    expect(ids(server.notes)).toEqual(['kept', 'A', 'B'])
    expect(hook.last().notice).toBeUndefined()
  })

  it('writes the notes an undo steps back to, and those a redo steps on to', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => hook.last().undo())
    await waitOut()
    expect(server.puts).toHaveLength(2)
    expect(ids(server.puts[1].notes)).toEqual(['kept'])
    act(() => hook.last().redo())
    await waitOut()
    expect(server.puts).toHaveLength(3)
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'A'])
  })
})

/**
 * Read `[kept]`; another device writes `[kept, other]`; the reader adds `A`,
 * and its write meets the other device's, re-reads and sends the merge, which
 * is held open. What the test does then is the change made while it is out.
 */
async function mergedWriteOut(readBack?: (notes: Note[]) => Note[]) {
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
  const server = conditional([note('kept')], readBack)
  const hook = probe('w')
  await land()
  expect(hook.last().ready).toBe(true)
  server.elsewhere([note('kept'), note('other')])
  act(() => hook.last().change([note('kept'), note('A')]))
  const release = server.hold()
  await waitOut()
  expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"elsewhere-1"'])
  expect(ids(server.puts[1].notes)).toEqual(['kept', 'other', 'A'])
  return { server, hook, release }
}

describe('useBookNotes, a change made while a merged write is out (O293)', () => {
  it('keeps a change made while a merged write was out, on top of the other device’s notes', async () => {
    const { server, hook, release } = await mergedWriteOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await release()
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A', 'B'])
    expect(hook.last().notice).toContain('kept on top')
    const minted = server.etag
    await waitOut()
    expect(server.puts).toHaveLength(3)
    expect(server.puts[2].etag).toBe(minted)
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'other', 'A', 'B'])
  })

  it('steps back to the merge on undo, and no further', async () => {
    const { hook, release } = await mergedWriteOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await release()
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A', 'B'])
    act(() => hook.last().undo())
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
    act(() => hook.last().undo())
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
    act(() => hook.last().redo())
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A', 'B'])
  })

  it('leaves a note deleted while a merged write was out deleted', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('X')])
    const hook = probe('w')
    await land()
    server.elsewhere([note('kept'), note('X'), note('other')])
    act(() => hook.last().change([note('kept'), note('X'), note('A')]))
    const release = server.hold()
    await waitOut()
    expect(ids(server.puts[1].notes)).toEqual(['kept', 'X', 'other', 'A'])
    act(() => hook.last().change(hook.last().notes.filter((n) => n.id !== 'X')))
    await release()
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
    await waitOut()
    expect(server.puts).toHaveLength(3)
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'other', 'A'])
  })

  it('holds a deletion whose write falls due while a merged write is out until the merge answers, and keeps the note deleted (O657)', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('X')])
    const hook = probe('w')
    await land()
    server.elsewhere([note('kept'), note('X'), note('other')])
    act(() => hook.last().change([note('kept'), note('X'), note('A')]))
    const release = server.hold()
    await waitOut()
    expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"elsewhere-1"'])
    act(() => hook.last().change(hook.last().notes.filter((n) => n.id !== 'X')))
    await waitOut()
    // The 412, the re-read and the merge are one write: the deletion's
    // waits for the merge's answer.
    expect(server.puts).toHaveLength(2)
    await release()
    expect(server.puts.map((p) => p.etag)).toEqual([
      '"1"',
      '"elsewhere-1"',
      '"mine-2"',
    ])
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'other', 'A'])
    expect(ids(server.notes)).toEqual(['kept', 'other', 'A'])
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
    // The other device did write, and the deletion's write landing after
    // the merge does not take that down.
    expect(hook.last().notice).toContain('kept on top')
    await waitOut(750)
    expect(server.puts).toHaveLength(3)
  })

  it('sends a change still in its 700 ms once the book closes, after the merged write out answers, against that write’s tag (O657)', async () => {
    const { server, hook, release } = await mergedWriteOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    rerender(null)
    await land()
    expect(server.puts).toHaveLength(2)
    // No time passes: closing made the change due, and it goes as the
    // merged write answers.
    await release()
    expect(server.puts.map((p) => p.etag)).toEqual([
      '"1"',
      '"elsewhere-1"',
      '"mine-2"',
    ])
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'other', 'A', 'B'])
    expect(ids(server.notes)).toEqual(['kept', 'other', 'A', 'B'])
    await waitOut(750)
    expect(server.puts).toHaveLength(3)
  })

  it('sends nothing more once the book closes with a merged write out and no change waiting', async () => {
    const { server, release } = await mergedWriteOut()
    rerender(null)
    await release()
    await waitOut(750)
    expect(server.puts).toHaveLength(2)
    expect(ids(server.notes)).toEqual(['kept', 'other', 'A'])
  })

  it('writes nothing more after a merged write when nothing changed while it was out', async () => {
    const { server, hook, release } = await mergedWriteOut()
    await release()
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
    await waitOut(750)
    expect(server.puts).toHaveLength(2)
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A'])
  })

  it('takes the merged notes as the server answered them when nothing changed while the write was out', async () => {
    // A read gives each note the page it is on (O240), which the notes sent
    // here lack, so the answer differs from them.
    const paged = (notes: Note[]) =>
      notes.map((n) => ({ ...n, at: { sha256: 'w', nth: 0, page: n.slot } }))
    const { server, hook, release } = await mergedWriteOut(paged)
    await release()
    const answered = paged(server.notes)
    expect(hook.last().notes).toEqual(answered)
    act(() => hook.last().change([...hook.last().notes, note('C')]))
    await waitOut()
    expect(server.puts[2].notes).toEqual([...answered, note('C')])
    act(() => hook.last().undo())
    expect(hook.last().notes).toEqual(answered)
    act(() => hook.last().undo())
    expect(hook.last().notes).toEqual(answered)
  })
})

/**
 * Lets a held answer come back and the hook take it in, with the hook's
 * update not yet drawn, as in a browser, where React draws it in a task of
 * its own: all inside one `act`, which draws only as it ends. `before` is
 * what happens in that gap.
 */
async function undrawn(answer: () => void, before: () => void) {
  await act(async () => {
    answer()
    await new Promise((resolve) => setImmediate(resolve))
    before()
  })
}

describe('useBookNotes, only what was changed here laid over another device’s notes (O1084)', () => {
  const later = (id: string, body: string): Note => ({
    ...note(id),
    body,
    updated: '2026-12-31T10:00:00Z',
  })
  const bodies = (notes: Note[]) => notes.map((n) => n.body)

  it('leaves a note deleted that met another device’s write', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('X')])
    const hook = probe('w')
    await land()
    server.elsewhere([note('kept'), note('X'), note('other')])
    act(() => hook.last().change([note('kept')]))
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept', 'other'])
    expect(ids(hook.last().notes)).toEqual(['kept', 'other'])
    expect(hook.last().notice).toContain('kept on top')
  })

  it('leaves a note deleted whose own write landed with its answer lost, and tells of no other device', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'Date'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    // It lands at once; only the answer is held, until the write is given up.
    server.hold()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => vi.advanceTimersByTime(NOTES_ANSWER_MS))
    await land()
    expect(ids(server.notes)).toEqual(['kept', 'A'])
    vi.setSystemTime(Date.now() + 2 * LANDS_WITHIN_MS)
    act(() => hook.last().change([note('kept')]))
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept'])
    expect(ids(hook.last().notes)).toEqual(['kept'])
    expect(hook.last().notice).toBeUndefined()
  })

  it('keeps a note another device changed while a write was out, through the change after it', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('X')])
    const hook = probe('w')
    await land()
    server.elsewhere([later('kept', 'theirs')])
    const release = server.hold()
    act(() => hook.last().change([...hook.last().notes, note('A')]))
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await release()
    expect(bodies(hook.last().notes)).toEqual(['theirs', 'A', 'B'])
    await waitOut()
    expect(bodies(server.notes)).toEqual(['theirs', 'A', 'B'])
  })

  it('keeps words typed in a note whose deletion was undone while its save was out', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('X')])
    const hook = probe('w')
    await land()
    server.elsewhere([note('kept'), later('X', 'theirs')])
    const release = server.hold()
    act(() => hook.last().change([note('kept')]))
    await waitOut()
    act(() => hook.last().undo())
    act(() => hook.last().change([note('kept'), later('X', 'typed on')]))
    await release()
    expect(bodies(hook.last().notes)).toEqual(['kept', 'typed on'])
    await waitOut()
    expect(bodies(server.notes)).toEqual(['kept', 'typed on'])
  })

  it('leaves another device’s words in a note whose deletion was only undone while its save was out', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('X')])
    const hook = probe('w')
    await land()
    server.elsewhere([note('kept'), later('X', 'theirs')])
    const release = server.hold()
    act(() => hook.last().change([note('kept')]))
    await waitOut()
    act(() => hook.last().undo())
    await release()
    await waitOut()
    expect(bodies(server.notes)).toEqual(['kept', 'theirs'])
  })

  it('leaves another device’s words in a new note whose own save lost its answer, its deletion only undone while a save was out', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'Date'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    // It lands at once; only the answer is held, until the write is given up.
    server.hold()
    act(() => hook.last().change([note('kept'), note('X')]))
    await waitOut()
    act(() => vi.advanceTimersByTime(NOTES_ANSWER_MS))
    await land()
    expect(bodies(server.notes)).toEqual(['kept', 'X'])
    server.elsewhere([note('kept'), later('X', 'theirs')])
    const release = server.hold()
    act(() => hook.last().change([note('kept')]))
    await waitOut()
    act(() => hook.last().undo())
    await release()
    await waitOut()
    expect(bodies(server.notes)).toEqual(['kept', 'theirs'])
  })

  // What a note's box does as its note goes from under it (`keepDraft`).
  it('puts back a note another device deleted while words were typed in its box', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('X')])
    const hook = probe('w')
    await land()
    server.elsewhere([note('kept')])
    act(() => hook.last().change([...hook.last().notes, note('A')]))
    const drawn = hook.last()
    const at = '2026-12-31T10:00:00Z'
    act(() => drawn.typed('X', 'typed', at))
    await waitOut()
    expect(ids(hook.last().notes)).toEqual(['kept', 'A'])
    act(() =>
      drawn.change(
        drawn.notes.map((n) => (n.id === 'X' ? later('X', 'typed') : n)),
      ),
    )
    await waitOut()
    expect(bodies(server.notes)).toEqual(['kept', 'A', 'typed'])
  })
})

describe('useBookNotes, a merged answer taken in and not yet drawn (O658)', () => {
  it('sends the merged notes, against the merged write’s tag, from a write that fires before the merge is drawn', async () => {
    const { server, hook, release } = await mergedWriteOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    act(() => vi.advanceTimersByTime(699))
    await undrawn(release.answer, () => {
      expect(ids(hook.last().notes)).toEqual(['kept', 'A', 'B'])
      vi.advanceTimersByTime(1)
    })
    await land()
    await land()
    expect(server.puts).toHaveLength(3)
    expect(server.puts[2].etag).toBe('"mine-2"')
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'other', 'A', 'B'])
    expect(ids(server.notes)).toEqual(['kept', 'other', 'A', 'B'])
    expect(ids(hook.last().notes)).toEqual(['kept', 'other', 'A', 'B'])
  })

  it('lays a change built from the notes drawn before the merge over the merge', async () => {
    const { server, hook, release } = await mergedWriteOut()
    const drawn = hook.last()
    await undrawn(release.answer, () => {
      expect(ids(hook.last().notes)).toEqual(['kept', 'A'])
      drawn.change(drawn.notes.filter((n) => n.id !== 'A'))
    })
    expect(ids(hook.last().notes)).toEqual(['kept', 'other'])
    await waitOut()
    expect(server.puts).toHaveLength(3)
    expect(server.puts[2].etag).toBe('"mine-2"')
    expect(ids(server.puts[2].notes)).toEqual(['kept', 'other'])
    expect(ids(server.notes)).toEqual(['kept', 'other'])
  })
})

describe('useBookNotes, a write out for a work left (O657)', () => {
  it('keeps a merged write out for one work, and the change it leaves waiting, from the work switched to', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')], undefined, { b: [note('b0')] })
    const hook = probe('w')
    await land()
    server.elsewhere([note('kept'), note('other')])
    act(() => hook.last().change([note('kept'), note('A')]))
    const release = server.hold()
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('A2')]))
    hook.switchTo('b')
    await land()
    expect(ids(hook.last().notes)).toEqual(['b0'])
    act(() => hook.last().change([...hook.last().notes, note('B1')]))
    await waitOut()
    const of = (work: string) => server.puts.filter((p) => p.work === work)
    expect(of('b').map((p) => p.etag)).toEqual(['"1"'])
    const bTag = server.etagOf('b')
    await release()
    // The work left goes on: its change waiting goes once its merge answers,
    // against the merge's tag.
    expect(of('w').map((p) => p.etag)).toEqual([
      '"1"',
      '"elsewhere-1"',
      '"mine-2"',
    ])
    expect(ids(server.notesOf('w'))).toEqual(['kept', 'other', 'A', 'A2'])
    // And none of it reaches the work drawn.
    expect(ids(hook.last().notes)).toEqual(['b0', 'B1'])
    expect(hook.last().notice).toBeUndefined()
    act(() => hook.last().change([...hook.last().notes, note('B2')]))
    await waitOut()
    expect(of('b').map((p) => p.etag)).toEqual(['"1"', bTag])
    expect(ids(server.notesOf('b'))).toEqual(['b0', 'B1', 'B2'])
    expect(hook.last().notice).toBeUndefined()
  })

  it('reads a work opened again only once the closed reader’s writes for it have answered', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')], undefined, { b: [note('b0')] })
    const hook = probe('w')
    await land()
    expect(server.gets('w')).toBe(1)
    const release = server.hold()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('A2')]))
    hook.reopenAt('b')
    await land()
    expect(ids(hook.last().notes)).toEqual(['b0'])
    hook.reopenAt('w')
    await land()
    // Its write is held, and the change the close made due waits behind it:
    // no read yet, and so nothing to edit.
    expect(server.gets('w')).toBe(1)
    expect(hook.last().ready).toBe(false)
    await release()
    await land()
    expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"mine-1"'])
    expect(server.gets('w')).toBe(2)
    expect(hook.last().ready).toBe(true)
    expect(ids(hook.last().notes)).toEqual(['kept', 'A', 'A2'])
    act(() => hook.last().change([...hook.last().notes, note('C')]))
    await waitOut()
    expect(server.puts.map((p) => p.etag)).toEqual([
      '"1"',
      '"mine-1"',
      '"mine-2"',
    ])
    expect(ids(server.notes)).toEqual(['kept', 'A', 'A2', 'C'])
    expect(hook.last().notice).toBeUndefined()
  })

  it('ends a failed write’s turn without trying it again, and sends the next change against the tag in force', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    server.goWrong('fails')
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    expect(hook.last().notice).toContain('500')
    await waitOut(2100)
    expect(server.puts).toHaveLength(1)
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await waitOut()
    expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"1"'])
    expect(ids(server.notes)).toEqual(['kept', 'A', 'B'])
    expect(hook.last().notice).toBeUndefined()
  })

  it('ends the turn of a write that throws where nothing foresaw it, and sends the next change', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const logged = vi
      .spyOn(console, 'error')
      .mockImplementation(() => undefined)
    onTestFinished(() => logged.mockRestore())
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    server.elsewhere([note('kept'), note('other')])
    server.goWrong('unreadable')
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    // The merge landed and answered no document, which its arm cannot read.
    expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"elsewhere-1"'])
    expect(logged).toHaveBeenCalledWith(expect.any(TypeError))
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await waitOut()
    expect(server.puts.map((p) => p.etag)).toEqual([
      '"1"',
      '"elsewhere-1"',
      '"1"',
      '"mine-2"',
    ])
    expect(ids(server.notes)).toEqual(['kept', 'other', 'A', 'B'])
  })

  it('refuses a change once a write came back with no tag, and holds no later read behind the refusal', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')], undefined, { b: [note('b0')] })
    const hook = probe('w')
    await land()
    server.goWrong('untagged')
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    await waitOut()
    expect(server.puts).toHaveLength(1)
    expect(hook.last().notice).toContain('not being saved')
    hook.reopenAt('b')
    await land()
    hook.reopenAt('w')
    await land()
    expect(server.gets('w')).toBe(2)
    expect(hook.last().ready).toBe(true)
    expect(ids(hook.last().notes)).toEqual(['kept', 'A'])
  })
})

/**
 * One work's notes for two accounts behind one session cookie, as a tab
 * reaches them: `/api/me` and the notes route answer as whoever is signed
 * in, a 401 when no one is, and the sign-in form signs `B` in. A PUT lands
 * only against that account's own tag; `hold` holds the next one's answer,
 * landed or refused, and `elsewhere` is another device's write.
 */
function twoAccounts() {
  let who: 'A' | 'B' | null = 'A'
  const stored = {
    A: { notes: [note('kept')], tag: '"a0"' },
    B: { notes: [note('b0')], tag: '"b0"' },
  }
  let minted = 0
  const held: ReturnType<typeof deferred<void>>[] = []
  const sent: string[] = []
  vi.stubGlobal(
    'fetch',
    vi.fn(async (url: string, init?: RequestInit) => {
      const method = init?.method ?? 'GET'
      if (url === '/api/session' && method === 'POST') {
        who = 'B'
        return new Response(null, { status: 204 })
      }
      if (url === '/api/demo') return Response.json({ open: false })
      if (who === null) return new Response('', { status: 401 })
      if (url === '/api/me') {
        return Response.json({
          user_id: who === 'A' ? 1 : 2,
          admin: false,
          can_download: false,
          can_stream: false,
          can_stamp: false,
        })
      }
      const mine = stored[who]
      const read = () =>
        Response.json(
          { work: 'w', notes: mine.notes },
          { headers: { etag: mine.tag } },
        )
      if (method !== 'PUT') {
        sent.push(`${who} GET`)
        return read()
      }
      const ifMatch = new Headers(init?.headers).get('if-match')
      sent.push(`${who} PUT ${ifMatch}`)
      const lands = ifMatch === mine.tag
      if (lands) {
        mine.notes = JSON.parse(String(init?.body)).notes
        mine.tag = `"${who.toLowerCase()}${++minted}"`
      }
      const answer = lands
        ? read()
        : new Response('these notes have changed since you read them', {
            status: 412,
          })
      await held.shift()?.promise
      return answer
    }),
  )
  return {
    /** Each request the notes route was sent, as the account it went under. */
    sent,
    notesOf: (account: 'A' | 'B') => ids(stored[account].notes),
    /** The session ends at the server: signed out, or expired. */
    end() {
      who = null
    },
    elsewhere(account: 'A' | 'B', notes: Note[]) {
      stored[account] = { notes, tag: `"${account.toLowerCase()}-else"` }
    },
    hold() {
      const gate = deferred<void>()
      held.push(gate)
      stillHeld.push(() => gate.resolve())
      return async () => {
        gate.resolve()
        await land()
        await land()
      }
    },
  }
}

/**
 * A book's notes under the sign-in gate, as the reader holds them. `close`
 * leaves the book for another screen, as Account is reached, while signed in.
 */
function gatedReader() {
  let last: BookNotes | undefined
  let gate: ReturnType<typeof useGate>
  function Reader() {
    last = useBookNotes('w')
    return null
  }
  function Shell({ open }: { open: boolean }) {
    gate = useGate()
    return open ? <Reader /> : null
  }
  const at = (open: boolean) => (
    <Gate>
      <Shell open={open} />
    </Gate>
  )
  const host = mount(at(true))
  return {
    host,
    last: () => last as BookNotes,
    signOut: () => gate?.signOut(),
    close: () => rerender(at(false)),
    open: () => rerender(at(true)),
  }
}

type GatedReader = ReturnType<typeof gatedReader>

/** Sign in again through the gate's form, which `twoAccounts` signs `B` in. */
async function signInAgain(reader: GatedReader) {
  const form = reader.host.querySelector('form')
  if (!form) throw new Error('no sign-in form once signed out')
  await act(async () => {
    form.dispatchEvent(new Event('submit', { bubbles: true, cancelable: true }))
    await Promise.resolve()
  })
  await land()
}

describe('useBookNotes, a write as its account signs out', () => {
  it.each([
    ['signs out in the book', false, (reader: GatedReader) => reader.signOut()],
    [
      'meets a 401 in the book',
      false,
      () => void getJson('/api/library/status').catch(() => undefined),
    ],
    [
      'signs out after leaving the book',
      true,
      (reader: GatedReader) => reader.signOut(),
    ],
  ])(
    'sends nothing for the account that %s under the next account’s session',
    async (_, leaves, end) => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      const server = twoAccounts()
      const reader = gatedReader()
      await land()
      await land()
      expect(ids(reader.last().notes)).toEqual(['kept'])
      const release = server.hold()
      act(() => reader.last().change([note('kept'), note('A1')]))
      await waitOut()
      act(() => reader.last().change([...reader.last().notes, note('A2')]))
      // Leaving first queues A2's write behind A1's while A is signed in.
      if (leaves) reader.close()
      server.end()
      await act(async () => {
        end(reader)
        await Promise.resolve()
      })
      await land()
      await signInAgain(reader)
      if (leaves) reader.open()
      await land()
      // B's read goes at once, waiting on nothing A left.
      const signedIn = {
        ready: reader.last().ready,
        notes: ids(reader.last().notes),
      }
      await release()
      await waitOut(750)
      expect(server.sent).toEqual(['A GET', 'A PUT "a0"', 'B GET'])
      expect(server.notesOf('B')).toEqual(['b0'])
      expect(server.notesOf('A')).toEqual(['kept', 'A1'])
      expect(signedIn).toEqual({ ready: true, notes: ['b0'] })
    },
  )

  it('sends no re-read or retry of a write still out under the next account’s session', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = twoAccounts()
    const reader = gatedReader()
    await land()
    await land()
    // Another device writes A's notes, so A's write meets a 412, whose
    // answer is held until B has signed in.
    server.elsewhere('A', [note('kept'), note('other')])
    const release = server.hold()
    act(() => reader.last().change([note('kept'), note('A1')]))
    await waitOut()
    server.end()
    await act(async () => {
      reader.signOut()
      await Promise.resolve()
    })
    await land()
    await signInAgain(reader)
    await land()
    await release()
    await waitOut(750)
    expect(server.sent).toEqual(['A GET', 'A PUT "a0"', 'B GET'])
    expect(server.notesOf('B')).toEqual(['b0'])
    expect(server.notesOf('A')).toEqual(['kept', 'other'])
  })
})

describe('useBookNotes, a write queued as Sign out is pressed', () => {
  it('sends Sign out’s request at once, and drops the write queued behind the one still out', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    const release = server.hold()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => hook.last().change([...hook.last().notes, note('B')]))
    rerender(null)
    // What the panel's `onSignedOut` reaches: `Gate.tsx`'s `signOut`.
    const signedOut = vi.fn(forgetNotesWrites)
    const panel = mount(
      <Account visible onClose={() => undefined} onSignedOut={signedOut} />,
    )
    await land()
    const button = [...panel.querySelectorAll('button')].find((b) =>
      b.textContent?.includes('Sign out'),
    )
    if (!button) throw new Error('no Sign out')
    act(() => button.click())
    expect(server.endedAfter).toBe(1)
    await land()
    expect(signedOut).toHaveBeenCalledOnce()
    await release()
    await waitOut(750)
    expect(server.puts).toHaveLength(1)
    expect(ids(server.notes)).toEqual(['kept', 'A'])
  })
})

/** What this browser holds of notes not saved. */
const keptHere = () =>
  Object.keys(localStorage).filter((k) => k.startsWith('taiyaku.unsaved-notes'))

/**
 * The tab gone, with no last event, as WebKit can close one. Nothing it
 * had yet to send is sent, and what its unmount here would keep is not kept.
 */
function tabGone() {
  const held = keptHere().map((k) => [k, localStorage.getItem(k)] as const)
  forgetNotesWrites()
  rerender(null)
  for (const k of keptHere()) localStorage.removeItem(k)
  for (const [k, v] of held) localStorage.setItem(k, v ?? '')
}

/** Channels between the tabs of one browser, each message delivered at once. */
function channels() {
  const open = new Set<{
    name: string
    onmessage?: (e: MessageEvent) => void
  }>()
  vi.stubGlobal(
    'BroadcastChannel',
    class {
      onmessage?: (e: MessageEvent) => void
      name: string
      constructor(name: string) {
        this.name = name
        open.add(this)
      }
      postMessage(data: unknown) {
        for (const other of [...open]) {
          if (other === this || other.name !== this.name) continue
          other.onmessage?.(new MessageEvent('message', { data }))
        }
      }
      close() {
        open.delete(this)
      }
    },
  )
}

/** `/api/me` answered by `answer`, and the rest as before. */
function whoAnswers(answer: () => Promise<Response>) {
  const others = globalThis.fetch
  vi.stubGlobal('fetch', (url: string, init?: RequestInit) =>
    url === '/api/me' ? answer() : others(url, init),
  )
}

/** The book opened where something may be kept, once the open tabs have had their time to answer. */
async function openedAgain(work = 'w', account = 1) {
  const hook = probe(work, account)
  await land()
  await waitOut(HELD_ANSWER_MS)
  return hook
}

describe('useBookNotes, what is not saved as the page is left (O1048)', () => {
  beforeEach(channels)

  it('lays a change made just before the page was left back when the book is next opened, and saves it', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept'])
    const again = await openedAgain()
    expect(ids(again.last().notes)).toEqual(['kept', 'A'])
    expect(ids(server.notes)).toEqual(['kept', 'A'])
    expect(again.last().notice).toBeUndefined()
    expect(keptHere()).toEqual([])
  })

  it('lays back words still in the note’s box', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    hook.last().typed('kept', 'typed', new Date().toISOString())
    tabGone()
    await openedAgain()
    expect(server.notes.map((n) => n.body)).toEqual(['typed'])
  })

  it('keeps nothing for words typed and taken out again, or held by a note since deleted', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    hook.last().typed('kept', 'typed', new Date().toISOString())
    expect(keptHere()).toHaveLength(1)
    hook.last().typed('kept', 'kept', new Date().toISOString())
    expect(keptHere()).toEqual([])
    hook.last().typed('kept', 'typed', new Date().toISOString())
    act(() => hook.last().change([]))
    tabGone()
    await openedAgain()
    expect(server.notes).toEqual([])
  })

  it('forgets the words in the box once they are the note’s, so an undo leaves none to lay back', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    hook.last().typed('kept', 'typed', new Date().toISOString())
    act(() => hook.last().change([{ ...note('kept'), body: 'typed' }]))
    expect(keptHere()).toHaveLength(1)
    act(() => hook.last().undo())
    expect(keptHere()).toEqual([])
  })

  it('forgets the words in the box as its note is deleted, so an undo brings back the note without them', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    hook.last().typed('kept', 'typed', new Date().toISOString())
    act(() => hook.last().change([]))
    act(() => hook.last().undo())
    expect(keptHere()).toEqual([])
  })

  it('dates the words in the box by when they were typed, not by what is done after', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'Date'] })
    vi.setSystemTime('2026-12-29T10:00:00Z')
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    hook.last().typed('kept', 'typed', new Date().toISOString())
    vi.setSystemTime('2026-12-29T12:00:00Z')
    act(() => hook.last().change([...hook.last().notes, note('A')]))
    tabGone()
    server.elsewhere([
      { ...note('kept'), body: 'theirs', updated: '2026-12-29T11:00:00Z' },
    ])
    await openedAgain()
    expect(server.notes.map((n) => n.body)).toEqual(['theirs', 'A'])
  })

  it('tells of no other device where the last write of the page left lands after the notes are read', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    // In once the notes are read, and ahead of this opening's own write.
    server.elsewhereOnPut([note('kept'), note('A')])
    const again = await openedAgain()
    expect(ids(server.notes)).toEqual(['kept', 'A'])
    expect(server.puts).toHaveLength(1)
    expect(again.last().notice).toBeUndefined()
    expect(keptHere()).toEqual([])
  })

  it('tells of no other device where an earlier write of the page left lands after the notes are read', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    server.goWrong('lost')
    const blank = { ...note('A'), body: '' }
    act(() => hook.last().change([note('kept'), blank]))
    await waitOut()
    hook.last().typed('A', 'typed', new Date().toISOString())
    tabGone()
    // In once the notes are read, and ahead of this opening's own write.
    server.elsewhereOnPut([note('kept'), blank])
    const again = await openedAgain()
    expect(server.notes.map((n) => n.body)).toEqual(['kept', 'typed'])
    expect(again.last().notice).toBeUndefined()
    expect(keptHere()).toEqual([])
    // Once a write has landed, the same words come only from another device.
    server.elsewhere([note('kept'), blank])
    act(() => again.last().change([...again.last().notes, note('B')]))
    await waitOut()
    expect(again.last().notice).toContain('another device')
  })

  it('tells of no other device where the words were typed before the write of the page left went', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    server.goWrong('lost')
    const blank = { ...note('A'), body: '' }
    act(() => hook.last().change([note('kept'), blank]))
    hook.last().typed('A', 'typed', new Date().toISOString())
    await waitOut()
    tabGone()
    server.elsewhereOnPut([note('kept'), blank])
    const again = await openedAgain()
    expect(server.notes.map((n) => n.body)).toEqual(['kept', 'typed'])
    expect(again.last().notice).toBeUndefined()
  })

  it.each([
    ['a deletion undone', [note('kept'), note('A')], ['kept'], ['kept', 'A']],
    ['a new note deleted', [note('kept')], ['kept', 'A'], ['kept']],
  ])(
    'holds to %s where the write of the page left lands only after the next opening',
    async (_, first, sent, wanted) => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      const server = conditional(first)
      const hook = probe('w', 1)
      await land()
      server.goWrong('lost')
      act(() => hook.last().change(sent.map((id) => note(id))))
      await waitOut()
      act(() => hook.last().undo())
      tabGone()
      const second = await openedAgain()
      expect(ids(second.last().notes)).toEqual(wanted)
      expect(server.puts).toHaveLength(1)
      tabGone()
      server.elsewhere(sent.map((id) => note(id)))
      const third = await openedAgain()
      expect(ids(third.last().notes)).toEqual(wanted)
      expect(ids(server.notes)).toEqual(wanted)
      expect(keptHere()).toEqual([])
    },
  )

  it('puts a note back, telling of nobody, where the late write without it lands while the next opening is open', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('A')])
    const hook = probe('w', 1)
    await land()
    server.goWrong('lost')
    act(() => hook.last().change([note('kept')]))
    await waitOut()
    act(() => hook.last().undo())
    tabGone()
    const again = await openedAgain()
    server.elsewhere([note('kept')])
    act(() => again.last().change([...again.last().notes, note('B')]))
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept', 'A', 'B'])
    expect(again.last().notice).toBeUndefined()
  })

  it('tells of another device that puts back what was changed here, once the write of the page left has landed', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('A')])
    const hook = probe('w', 1)
    await land()
    server.hold()
    act(() => hook.last().change([note('kept')]))
    await waitOut()
    tabGone()
    const again = await openedAgain()
    expect(server.puts).toHaveLength(1)
    expect(keptHere()).toEqual([])
    server.elsewhere([note('kept'), note('A')])
    act(() => again.last().change([...again.last().notes, note('B')]))
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept', 'A', 'B'])
    expect(again.last().notice).toContain('another device')
  })

  it.each([
    ['closed', () => {}, 'fails'],
    ['signed out of', forgetNotesWrites, undefined],
  ] as const)(
    'keeps nothing more for a book %s once its next opening has what it kept',
    async (_, leave, how) => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      const server = conditional([note('kept')])
      const hook = probe('w', 1)
      await land()
      const release = server.hold()
      act(() => hook.last().change([note('kept'), note('A')]))
      await waitOut()
      act(() =>
        hook.last().change([note('kept'), { ...note('A'), body: 'typed on' }]),
      )
      leave()
      rerender(null)
      const again = await openedAgain()
      // Behind the write held out, where there is one, and then the tabs' answers.
      await waitOut(OPENING_SAVE_WAIT_MS)
      await waitOut(HELD_ANSWER_MS)
      expect(again.last().notes.map((n) => n.body)).toEqual([
        'kept',
        'typed on',
      ])
      act(() => again.last().change([note('kept')]))
      // The closed book's own last write, which comes to its turn only now.
      if (how) server.goWrong(how)
      await release()
      await waitOut()
      expect(ids(server.notes)).toEqual(['kept'])
      expect(keptHere()).toEqual([])
    },
  )

  /** A book closed with a change waiting behind a save held out, and opened again. */
  async function closedWaiting(stored: Note[], sent: Note[], waiting: Note[]) {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional(stored)
    const hook = probe('w', 1)
    await land()
    const release = server.hold()
    act(() => hook.last().change(sent))
    await waitOut()
    act(() => hook.last().change(waiting))
    rerender(null)
    const again = await openedAgain()
    await waitOut(OPENING_SAVE_WAIT_MS)
    await waitOut(HELD_ANSWER_MS)
    expect(ids(again.last().notes)).toEqual(ids(waiting))
    return { server, release, again }
  }

  it('leaves a note deleted that the closed book sends after, and tells of no other device', async () => {
    const { server, release, again } = await closedWaiting(
      [note('kept')],
      [note('kept'), note('A')],
      [note('kept'), note('A'), note('B')],
    )
    act(() => again.last().change([note('kept'), note('A')]))
    await waitOut()
    await release()
    await waitOut()
    expect(server.puts.map((p) => ids(p.notes))).toContainEqual([
      'kept',
      'A',
      'B',
    ])
    expect(ids(server.notes)).toEqual(['kept', 'A'])
    expect(again.last().notice).toBeUndefined()
  })

  it('keeps a note whose deletion was undone before the closed book sent it', async () => {
    const { server, release, again } = await closedWaiting(
      [note('kept'), note('x')],
      [note('kept'), note('x'), note('A')],
      [note('kept'), note('A')],
    )
    act(() => again.last().undo())
    // Its answer held too, so that the page is left before the undo is sent.
    server.hold()
    await release()
    expect(ids(server.notes)).toEqual(['kept', 'A'])
    tabGone()
    const third = await openedAgain()
    expect(ids(third.last().notes)).toContain('x')
  })

  it('leaves alone a note another device added, where the page is left with its merge unanswered', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    server.elsewhere([note('kept'), note('theirs')])
    server.goWrong('lost')
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    expect(server.puts).toHaveLength(2)
    tabGone()
    await openedAgain()
    expect(ids(server.notes)).toEqual(['kept', 'theirs', 'A'])
  })

  it('tells of another device once the write of the page left can no longer land', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout', 'Date'] })
    const server = conditional([note('kept'), note('A')])
    const hook = probe('w', 1)
    await land()
    server.goWrong('lost')
    act(() => hook.last().change([note('kept')]))
    await waitOut()
    act(() => hook.last().undo())
    tabGone()
    const again = await openedAgain()
    vi.setSystemTime(Date.now() + LANDS_WITHIN_MS)
    server.elsewhere([note('kept')])
    act(() => again.last().change([...again.last().notes, note('B')]))
    await waitOut()
    expect(again.last().notice).toContain('another device')
  })

  it('keeps nothing where all is saved, and nothing once a write lands', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    expect(keptHere()).toEqual([])
    act(() => hook.last().change([note('kept'), note('A')]))
    expect(keptHere()).toHaveLength(1)
    await waitOut()
    expect(keptHere()).toEqual([])
  })

  it('keeps nothing once each of two writes has landed', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    for (const body of ['first', 'second']) {
      act(() => hook.last().change([{ ...note('kept'), body }]))
      await waitOut()
    }
    expect(keptHere()).toEqual([])
  })

  it('still keeps the words in the box as a write without them lands', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    hook.last().typed('A', 'typed', new Date().toISOString())
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept', 'A'])
    expect(localStorage.getItem(keptHere()[0])).toContain('typed')
  })

  it('leaves the words of one account to that account', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    const others = conditional([note('kept')], undefined, {}, 2)
    const other = await openedAgain('w', 2)
    expect(ids(other.last().notes)).toEqual(['kept'])
    expect([...server.puts, ...others.puts]).toHaveLength(0)
    expect(keptHere()).toHaveLength(1)
  })

  it('leaves the words of one work to that work, whatever the two are named', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    conditional([], undefined, { 'x.w': [note('kept')] })
    const hook = probe('x.w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    const other = await openedAgain()
    expect(other.last().notes).toEqual([])
    expect(keptHere()).toHaveLength(1)
  })

  it('keeps nothing where the account is not known', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    conditional([note('kept')])
    const hook = probe('w')
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    expect(keptHere()).toEqual([])
  })

  it('keeps one tab’s words as another tab on the book changes its own', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const typing = probe('w', 1)
    const other = probe('w', 1)
    await land()
    act(() => typing.last().change([note('kept'), note('A')]))
    act(() => other.last().change([note('kept'), note('B')]))
    expect(keptHere()).toHaveLength(2)
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept', 'A', 'B'])
    expect(keptHere()).toEqual([])
  })

  it('keeps what a refused write held, and tries it at the next opening', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    server.goWrong('fails')
    const second = await openedAgain()
    expect(second.last().notice).toContain('500')
    expect(ids(server.notes)).toEqual(['kept'])
    expect(keptHere()).toHaveLength(1)
    tabGone()
    await openedAgain()
    expect(ids(server.notes)).toEqual(['kept', 'A'])
    expect(keptHere()).toEqual([])
  })

  it('keeps a change as the book is closed, until its write lands', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')], undefined, { b: [] })
    const hook = probe('w', 1)
    await land()
    const release = server.hold()
    act(() => hook.last().change([note('kept'), note('A')]))
    hook.reopenAt('b')
    await land()
    expect(keptHere()).toHaveLength(1)
    await release()
    expect(keptHere()).toEqual([])
  })

  it('keeps a change for its own account as that account signs out', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    forgetNotesWrites()
    rerender(null)
    await waitOut()
    expect(server.puts).toHaveLength(0)
    await openedAgain()
    expect(ids(server.notes)).toEqual(['kept', 'A'])
  })

  it('takes the words laid back off again on an undo', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    const again = await openedAgain()
    expect(ids(server.notes)).toEqual(['kept', 'A'])
    act(() => again.last().undo())
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept'])
  })

  it('reads the notes as ever where the browser’s storage refuses, or holds what it cannot read', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    localStorage.setItem('taiyaku.unsaved-notes.1.t.w', '{"not":"a list"}')
    localStorage.setItem('taiyaku.unsaved-notes.1.u.w', 'not json')
    localStorage.setItem('taiyaku.unsaved-notes.1.v.w', '[null,{"now":{}},{}]')
    localStorage.setItem(
      'taiyaku.unsaved-notes.1.w.w',
      JSON.stringify([{ now: note('A'), out: 3 }]),
    )
    const server = conditional([note('kept')])
    const hook = await openedAgain()
    expect(ids(hook.last().notes)).toEqual(['kept'])
    const refuse = vi
      .spyOn(Storage.prototype, 'setItem')
      .mockImplementation(() => {
        throw new DOMException('full', 'QuotaExceededError')
      })
    onTestFinished(() => refuse.mockRestore())
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept', 'A'])
  })

  it('leaves the words it found where it cannot keep them itself', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    const refuse = vi
      .spyOn(Storage.prototype, 'setItem')
      .mockImplementation(() => {
        throw new DOMException('full', 'QuotaExceededError')
      })
    onTestFinished(() => refuse.mockRestore())
    server.goWrong('fails')
    await openedAgain()
    expect(keptHere()).toHaveLength(1)
  })

  it('leaves the words of a tab still open to that tab, which can take them out again', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('A')])
    const typing = probe('w', 1)
    await land()
    typing.last().typed('A', 'half a tho', new Date().toISOString())
    const other = await openedAgain()
    expect(other.last().notes.map((n) => n.body)).toEqual(['kept', 'A'])
    expect(server.puts).toHaveLength(0)
    expect(keptHere()).toHaveLength(1)
    act(() => typing.last().change([note('kept')]))
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept'])
    expect(typing.last().notice).toBeUndefined()
  })

  it('lays nothing back where the browser has since been signed in as another account', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    conditional([note('hers')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('hers'), note('private')]))
    tabGone()
    // Another tab signed in as account 2; this one still shows account 1.
    const theirs = conditional([note('theirs')], undefined, {}, 2)
    const again = await openedAgain()
    expect(again.last().ready).toBe(true)
    expect(ids(theirs.notes)).toEqual(['theirs'])
    expect(again.last().notice).toBeUndefined()
    expect(keptHere()).toHaveLength(1)
  })

  it.each([
    ['a new note deleted', [note('kept'), note('A')], ['kept']],
    [
      'an old note changed and then deleted',
      [{ ...note('kept'), body: 'new' }],
      [],
    ],
  ])(
    'keeps %s while the write that holds it is out',
    async (_, first, left) => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      const server = conditional([note('kept')])
      const hook = probe('w', 1)
      await land()
      server.hold()
      act(() => hook.last().change(first))
      await waitOut()
      expect(server.notes).toEqual(first)
      act(() => hook.last().change(left.map((id) => note(id))))
      tabGone()
      await openedAgain()
      expect(ids(server.notes)).toEqual(left)
    },
  )

  it('keeps an undo while the write it takes back is out', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    server.hold()
    act(() =>
      hook
        .last()
        .change([
          { ...note('kept'), body: 'new', updated: new Date().toISOString() },
        ]),
    )
    await waitOut()
    act(() => hook.last().undo())
    tabGone()
    await openedAgain()
    expect(server.notes).toEqual([note('kept')])
  })

  it('keeps a note whose deletion is undone while the write without it is out', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept'), note('A')])
    const hook = probe('w', 1)
    await land()
    server.hold()
    act(() => hook.last().change([note('kept')]))
    await waitOut()
    expect(ids(server.notes)).toEqual(['kept'])
    act(() => hook.last().undo())
    tabGone()
    await openedAgain()
    expect(ids(server.notes)).toEqual(['kept', 'A'])
  })

  it('goes back past every write sent since one last answered', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    const typed = (body: string, updated: string) =>
      act(() => hook.last().change([{ ...note('kept'), body, updated }]))
    server.hold()
    typed('first', '2026-12-29T10:00:00Z')
    await waitOut()
    await waitOut(NOTES_ANSWER_MS)
    server.goWrong('lost')
    typed('second', '2026-12-29T10:01:00Z')
    await waitOut()
    expect(server.notes.map((n) => n.body)).toEqual(['first'])
    act(() => hook.last().undo())
    act(() => hook.last().undo())
    tabGone()
    await openedAgain()
    expect(server.notes).toEqual([note('kept')])
  })

  it('says so where the later words were kept over ones sent and never saved', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    server.goWrong('lost')
    const mine = {
      ...note('kept'),
      body: 'mine',
      updated: '2026-12-29T10:00:00Z',
    }
    act(() => hook.last().change([mine]))
    await waitOut()
    act(() =>
      hook
        .last()
        .change([{ ...mine, color: 'rose', updated: '2026-12-29T10:00:01Z' }]),
    )
    tabGone()
    server.elsewhere([
      { ...note('kept'), body: 'theirs', updated: '2026-12-29T11:00:00Z' },
    ])
    const again = await openedAgain()
    expect(server.notes.map((n) => n.body)).toEqual(['theirs'])
    expect(again.last().notice).toContain('those words were kept')
  })

  it('keeps none of another account’s notes under this one', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    // Another tab signed in as account 2; this one still shows account 1.
    conditional([note('theirs')], undefined, {}, 2)
    const hook = probe('w', 1)
    await land()
    hook.last().typed('theirs', 'typed', new Date().toISOString())
    expect(keptHere()).toEqual([])
  })

  it('says that words were left unsaved where the account cannot be asked after', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    whoAnswers(async () => new Response('no', { status: 500 }))
    const again = await openedAgain()
    expect(ids(again.last().notes)).toEqual(['kept'])
    expect(server.puts).toHaveLength(0)
    expect(keptHere()).toHaveLength(1)
    expect(again.last().notice).toContain('not saved')
    act(() => again.last().change([note('kept'), note('B')]))
    expect(keptHere()).toHaveLength(2)
  })

  it('opens the notes without the kept words where the account goes unanswered', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    whoAnswers(() => new Promise(() => undefined))
    const again = await openedAgain()
    expect(again.last().ready).toBe(false)
    await waitOut(OPENING_SAVE_WAIT_MS)
    expect(ids(again.last().notes)).toEqual(['kept'])
    expect(again.last().notice).toContain('not saved')
  })

  it('says nothing of the words of a tab still open where the account cannot be asked after', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    conditional([note('kept')])
    const typing = probe('w', 1)
    await land()
    typing.last().typed('kept', 'typed', new Date().toISOString())
    whoAnswers(async () => new Response('no', { status: 500 }))
    const other = await openedAgain()
    expect(other.last().ready).toBe(true)
    expect(other.last().notice).toBeUndefined()
  })

  it('clears what it kept of another account’s notes once it learns whose they are', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    conditional([note('theirs')])
    const who = deferred<Response>()
    whoAnswers(() => who.promise)
    const hook = probe('w', 1)
    await land()
    hook.last().typed('theirs', 'typed', new Date().toISOString())
    expect(keptHere()).toHaveLength(1)
    await waitOut(OPENING_SAVE_WAIT_MS)
    hook.last().typed('theirs', 'typed on', new Date().toISOString())
    expect(keptHere()).toHaveLength(1)
    who.resolve(Response.json({ user_id: 2 }))
    await land()
    expect(keptHere()).toEqual([])
  })

  it('says so where another device’s later words were kept over these', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    hook.last().typed('kept', 'mine', '2026-12-29T10:00:00Z')
    act(() => hook.last().change([...hook.last().notes, note('A')]))
    tabGone()
    server.elsewhere([
      { ...note('kept'), body: 'theirs', updated: '2026-12-29T11:00:00Z' },
    ])
    const again = await openedAgain()
    expect(server.notes.map((n) => n.body)).toEqual(['theirs', 'A'])
    // The write of the other note does not take it down.
    expect(again.last().notice).toContain('those words were kept')
  })

  it('clears what it found, once saved, where the browser had no room to keep it anew', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    const refuse = vi
      .spyOn(Storage.prototype, 'setItem')
      .mockImplementation(() => {
        throw new DOMException('full', 'QuotaExceededError')
      })
    onTestFinished(() => refuse.mockRestore())
    await openedAgain()
    expect(ids(server.notes)).toEqual(['kept', 'A'])
    expect(keptHere()).toEqual([])
  })

  it('lays back once under StrictMode', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w', 1)
    await land()
    act(() => hook.last().change([note('kept'), note('A')]))
    tabGone()
    function Strict() {
      useBookNotes('w', 1)
      return null
    }
    mount(
      <StrictMode>
        <Strict />
      </StrictMode>,
    )
    await land()
    await waitOut(HELD_ANSWER_MS)
    expect(ids(server.notes)).toEqual(['kept', 'A'])
    expect(server.puts).toHaveLength(1)
    expect(keptHere()).toEqual([])
  })
})

describe('useBookNotes, a notes request that goes unanswered', () => {
  it.each([
    ['reached the server', 'held', ['"1"', '"1"', '"mine-1"']],
    ['never reached it', 'lost', ['"1"', '"1"']],
  ] as const)(
    'gives up a write that %s once NOTES_ANSWER_MS passes with no answer, and the change made since reaches the server, telling of no other device',
    async (_, how, etags) => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      const server = conditional([note('kept')])
      const hook = probe('w')
      await land()
      if (how === 'held') server.hold()
      else server.goWrong('lost')
      act(() => hook.last().change([note('kept'), note('A')]))
      await waitOut()
      act(() => hook.last().change([...hook.last().notes, note('B')]))
      await waitOut()
      // The write went at 700 ms, and 1400 ms have passed.
      act(() => vi.advanceTimersByTime(NOTES_ANSWER_MS - 701))
      await land()
      expect(server.puts).toHaveLength(1)
      act(() => vi.advanceTimersByTime(1))
      await land()
      await land()
      expect(server.puts.map((p) => p.etag)).toEqual(etags)
      expect(ids(server.notes)).toEqual(['kept', 'A', 'B'])
      expect(ids(hook.last().notes)).toEqual(['kept', 'A', 'B'])
      expect(hook.last().notice).toBeUndefined()
    },
  )

  it.each([
    [
      'reached the server',
      'held',
      ['"1"', '"1"', '"elsewhere-2"'],
      ['kept', 'A', 'other', 'B'],
    ],
    [
      'never reached it',
      'lost',
      ['"1"', '"1"', '"elsewhere-1"'],
      ['kept', 'other', 'A', 'B'],
    ],
  ] as const)(
    'keeps a note another device wrote while a write that %s was out, once that write is given up, and tells of it',
    async (_, how, etags, merged) => {
      vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
      const server = conditional([note('kept')])
      const hook = probe('w')
      await land()
      if (how === 'held') server.hold()
      else server.goWrong('lost')
      act(() => hook.last().change([note('kept'), note('A')]))
      await waitOut()
      server.elsewhere([...server.notes, note('other')])
      act(() => hook.last().change([...hook.last().notes, note('B')]))
      await waitOut()
      act(() => vi.advanceTimersByTime(NOTES_ANSWER_MS))
      await land()
      await land()
      expect(ids(server.notes)).toEqual(merged)
      expect(hook.last().notice).toContain('kept on top')
      expect(ids(hook.last().notes)).toEqual(merged)
      // The write after the given-up one goes against the tag from before
      // it, so the other device's write is met as a 412 and merged.
      expect(server.puts.map((p) => p.etag)).toEqual(etags)
    },
  )

  it('tells the reader of a write given up with nothing queued behind it', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')])
    const hook = probe('w')
    await land()
    server.goWrong('lost')
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    act(() => vi.advanceTimersByTime(NOTES_ANSWER_MS))
    await land()
    expect(hook.last().notice).toBe(
      `writing notes: no answer in ${NOTES_ANSWER_MS / 1000} s`,
    )
    expect(server.puts).toHaveLength(1)
  })

  it('says a book’s notes could not be read once the read goes NOTES_ANSWER_MS with no answer', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    vi.stubGlobal(
      'fetch',
      vi.fn((_: string, init?: RequestInit) => unanswered(init?.signal)),
    )
    const hook = probe('w')
    await land()
    act(() => vi.advanceTimersByTime(NOTES_ANSWER_MS - 1))
    await land()
    expect(hook.last().notice).toBeUndefined()
    act(() => vi.advanceTimersByTime(1))
    await land()
    expect(hook.last().notice).toBe(
      `These notes could not be read: Error: reading notes: no answer in ${NOTES_ANSWER_MS / 1000} s`,
    )
    expect(hook.last().ready).toBe(false)
  })

  it('reads a work opened again at OPENING_SAVE_WAIT_MS though the closed reader’s write is still out, and once only', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] })
    const server = conditional([note('kept')], undefined, { b: [note('b0')] })
    const hook = probe('w')
    await land()
    const release = server.hold()
    act(() => hook.last().change([note('kept'), note('A')]))
    await waitOut()
    hook.reopenAt('b')
    await land()
    hook.reopenAt('w')
    await land()
    act(() => vi.advanceTimersByTime(OPENING_SAVE_WAIT_MS - 1))
    await land()
    expect(server.gets('w')).toBe(1)
    expect(hook.last().ready).toBe(false)
    act(() => vi.advanceTimersByTime(1))
    await land()
    expect(server.gets('w')).toBe(2)
    expect(hook.last().ready).toBe(true)
    expect(ids(hook.last().notes)).toEqual(['kept', 'A'])
    await release()
    expect(server.gets('w')).toBe(2)
    act(() => hook.last().change([...hook.last().notes, note('C')]))
    await waitOut()
    expect(server.puts.map((p) => p.etag)).toEqual(['"1"', '"mine-1"'])
    expect(ids(server.notes)).toEqual(['kept', 'A', 'C'])
    expect(hook.last().notice).toBeUndefined()
  })
})
